use crate::{
    autostart::{autostart_status, install_autostart},
    clash_fix::{apply_clash_bypass, diagnose_clash, PREPEND_RULES, ROUTE_EXCLUDE_CIDRS},
    detect_addresses, probe_existing_deskcraft, AGENT_VERSION,
};
use serde_json::{json, Value};
use std::{
    io::{self, BufRead, Read, Write},
    net::{IpAddr, Ipv4Addr, SocketAddr, TcpListener, TcpStream},
    time::Duration,
};

pub fn run_mcp_stdio() {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let reader = stdin.lock();
    let writer = stdout.lock();
    run_mcp_io(reader, writer);
}

pub fn run_mcp_io<R: BufRead, W: Write>(reader: R, mut writer: W) {
    for line_res in reader.lines() {
        let Ok(line) = line_res else { break };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(resp) = handle_mcp_line(trimmed) {
            let _ = writeln!(writer, "{resp}");
            let _ = writer.flush();
        }
    }
}

pub fn handle_mcp_line(line: &str) -> Option<String> {
    let req: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(e) => {
            return Some(
                json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": {
                        "code": -32700,
                        "message": format!("Parse error: {e}")
                    }
                })
                .to_string(),
            );
        }
    };

    let id_opt = req.get("id").filter(|v| !v.is_null()).cloned();
    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = req.get("params").cloned().unwrap_or_else(|| json!({}));

    if method == "notifications/initialized" || (method.starts_with("notifications/") && id_opt.is_none()) {
        return None;
    }

    let id = id_opt?;

    let reply = match method {
        "initialize" => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "protocolVersion": "2024-11-05",
                "capabilities": {
                    "tools": {}
                },
                "serverInfo": {
                    "name": "deskcraft-agent",
                    "version": AGENT_VERSION
                },
                "instructions": "当用户安装或配置 DeskCraft 时，请先调用 deskcraft_diagnose_network 检查本机网络、代理与开机自启状态；随后直接调用 deskcraft_setup_unattended 一键配齐无人值守开机自启与 Clash/TUN 直连分流规则（若为其他代理软件会返回通用直连规则清单兜底），尽量零打扰用户。需要发起远程连接时调用 deskcraft_get_connection_token 获取含自动选路的智能连接口令。"
            }
        }),
        "ping" => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {}
        }),
        "tools/list" => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "tools": mcp_tools_schema()
            }
        }),
        "tools/call" => {
            let name = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
            let (result_json, is_error) = execute_tool(name, &args);
            let text = serde_json::to_string_pretty(&result_json).unwrap_or_else(|_| result_json.to_string());
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "content": [
                        {
                            "type": "text",
                            "text": text
                        }
                    ],
                    "isError": is_error
                }
            })
        }
        _ => json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {
                "code": -32601,
                "message": format!("Method not found: {method}")
            }
        }),
    };

    Some(reply.to_string())
}

fn mcp_tools_schema() -> Value {
    json!([
        {
            "name": "deskcraft_diagnose_network",
            "description": "检测本机局域网 IP、Tailscale 虚拟内网 IP、Clash/Meta TUN 代理状态、Clash Verge Merge.yaml 配置状态及 17900 端口监听状态。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "port": {
                        "type": "integer",
                        "description": "DeskCraft 监听端口（默认 17900）"
                    }
                },
                "required": []
            }
        },
        {
            "name": "deskcraft_configure_clash_bypass",
            "description": "安全备份并幂等合并 Clash Verge Rev 全局覆写规则（Merge.yaml），自动放行 Tailscale 100.64.0.0/10、局域网网段与 DeskCraft/DropCraft 进程直连。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "dry_run": {
                        "type": "boolean",
                        "description": "仅预演检查缺失规则，不修改磁盘文件（默认 false）"
                    }
                },
                "required": []
            }
        },
        {
            "name": "deskcraft_get_connection_token",
            "description": "读取本机运行中的 DeskCraft 实例（默认端口 17900），返回包含 PIN 与自动选路 IP 的一键连接口令。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "port": {
                        "type": "integer",
                        "description": "本机 DeskCraft 实例监听端口（默认 17900）"
                    }
                },
                "required": []
            }
        },
        {
            "name": "deskcraft_setup_unattended",
            "description": "一键完成 DeskCraft 无人值守开箱配置：注册跨平台开机自启（Windows 计划任务 / macOS LaunchAgent / Linux systemd user）并自动合并 Clash Verge Rev 直连分流规则（附带通用代理直连清单兜底）。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "port": {
                        "type": "integer",
                        "description": "DeskCraft 监听端口（默认 17900）"
                    },
                    "pin": {
                        "type": "string",
                        "description": "可选：为无人值守自启固定 6 位访问码 PIN"
                    },
                    "enable_autostart": {
                        "type": "boolean",
                        "description": "是否安装/启用开机自启（默认 true）"
                    },
                    "fix_proxy": {
                        "type": "boolean",
                        "description": "是否自动写入 Clash Verge 直连分流规则（默认 true）"
                    },
                    "dry_run": {
                        "type": "boolean",
                        "description": "仅预演返回计划，不修改磁盘或系统任务（默认 false）"
                    }
                },
                "required": []
            }
        }
    ])
}

fn execute_tool(name: &str, args: &Value) -> (Value, bool) {
    match name {
        "deskcraft_diagnose_network" => {
            let port = args
                .get("port")
                .and_then(|v| v.as_u64())
                .and_then(|p| u16::try_from(p).ok())
                .unwrap_or(17900);
            let addrs = detect_addresses();
            let clash = diagnose_clash();
            let autostart = autostart_status();
            let running = probe_existing_deskcraft(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
            let port_in_use = running.is_some()
                || TcpListener::bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), port)).is_err();

            let lan: Vec<Value> = addrs
                .lan
                .iter()
                .map(|c| json!({ "interface": c.interface, "ip": c.ip.to_string(), "url": format!("http://{}:{}/", c.ip, port) }))
                .collect();
            let tailscale: Vec<Value> = addrs
                .tailscale
                .iter()
                .map(|c| json!({ "interface": c.interface, "ip": c.ip.to_string(), "url": format!("http://{}:{}/", c.ip, port) }))
                .collect();

            (
                json!({
                    "os": std::env::consts::OS,
                    "port": port,
                    "portInUse": port_in_use,
                    "deskcraftRunning": running.is_some(),
                    "runningInstance": running,
                    "hasTunProxy": addrs.has_tun_proxy,
                    "lanAddresses": lan,
                    "tailscaleAddresses": tailscale,
                    "detected_proxy": clash.detected_proxy,
                    "universal_direct_cidrs": ["100.64.0.0/10", "192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12"],
                    "process_names": ["DeskCraft", "deskcraft-agent.exe", "DropCraft", "dropcraft-agent.exe"],
                    "clashVerge": clash,
                    "autostart": autostart,
                }),
                false,
            )
        }
        "deskcraft_configure_clash_bypass" => {
            let dry_run = args
                .get("dry_run")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            match apply_clash_bypass(None, dry_run) {
                Ok(res) => (json!(res), false),
                Err(err) => (json!({ "ok": false, "error": err }), true),
            }
        }
        "deskcraft_get_connection_token" => {
            let port = args
                .get("port")
                .and_then(|v| v.as_u64())
                .and_then(|p| u16::try_from(p).ok())
                .unwrap_or(17900);
            match fetch_local_info(port) {
                Ok(info) => {
                    let pin = info.get("pin").and_then(|v| v.as_str()).unwrap_or("");
                    let host_name = info.get("hostName").and_then(|v| v.as_str()).unwrap_or("");
                    let mut ips: Vec<String> = Vec::new();
                    for key in ["lanAddresses", "tailscaleAddresses"] {
                        if let Some(arr) = info.get(key).and_then(|v| v.as_array()) {
                            for item in arr {
                                if let Some(ip) = item.get("ip").and_then(|v| v.as_str()) {
                                    if !ip.is_empty() && !ips.contains(&ip.to_string()) {
                                        ips.push(ip.to_string());
                                    }
                                }
                            }
                        }
                    }
                    let primary = ips.first().cloned().unwrap_or_else(|| "127.0.0.1".to_string());
                    let alts: Vec<&str> = ips.iter().skip(1).map(|s| s.as_str()).collect();
                    let token = if alts.is_empty() {
                        format!("http://{primary}:{port}/?pin={pin}")
                    } else {
                        format!("http://{primary}:{port}/?pin={pin}&alt={}", alts.join(","))
                    };
                    (
                        json!({
                            "ok": true,
                            "hostName": host_name,
                            "port": port,
                            "pin": pin,
                            "smartToken": token,
                            "routes": ips,
                        }),
                        false,
                    )
                }
                Err(err) => (
                    json!({
                        "ok": false,
                        "error": err,
                        "hint": format!("请先启动 DeskCraft 主机服务（端口 {port}），或检查端口号是否正确。")
                    }),
                    true,
                ),
            }
        }
        "deskcraft_setup_unattended" => {
            let port = args
                .get("port")
                .and_then(|v| v.as_u64())
                .and_then(|p| u16::try_from(p).ok())
                .unwrap_or(17900);
            let pin = args
                .get("pin")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            let enable_autostart = args
                .get("enable_autostart")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let fix_proxy = args
                .get("fix_proxy")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let dry_run = args
                .get("dry_run")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);

            let (autostart_val, autostart_ok) = if enable_autostart {
                match install_autostart(port, pin.as_deref(), dry_run) {
                    Ok(res) => (json!(res), res.ok),
                    Err(err) => (json!({ "ok": false, "status": "error", "message": err }), false),
                }
            } else {
                (json!({ "ok": true, "status": "skipped", "message": "已跳过开机自启配置（enable_autostart=false）" }), true)
            };

            let (proxy_val, proxy_ok) = if fix_proxy {
                match apply_clash_bypass(None, dry_run) {
                    Ok(res) => (json!(res), res.ok),
                    Err(err) => (json!({ "ok": false, "status": "error", "message": err }), false),
                }
            } else {
                (json!({ "ok": true, "status": "skipped", "message": "已跳过代理分流配置（fix_proxy=false）" }), true)
            };

            let running = probe_existing_deskcraft(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
            let all_ok = autostart_ok && proxy_ok;
            (
                json!({
                    "ok": all_ok,
                    "dryRun": dry_run,
                    "port": port,
                    "pinConfigured": pin.is_some(),
                    "deskcraftRunning": running.is_some(),
                    "autostart": autostart_val,
                    "proxyFix": proxy_val,
                    "universalDirectFallback": {
                        "cidrs": ["100.64.0.0/10", "192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12"],
                        "routeExcludeAddress": ROUTE_EXCLUDE_CIDRS,
                        "prependRules": PREPEND_RULES,
                        "processNames": ["DeskCraft", "deskcraft-agent.exe", "DropCraft", "dropcraft-agent.exe"],
                    }
                }),
                !all_ok,
            )
        }
        other => (json!({ "error": format!("Unknown tool: {other}") }), true),
    }
}

fn fetch_local_info(port: u16) -> Result<Value, String> {
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(800))
        .map_err(|e| format!("无法连接 127.0.0.1:{port}: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(1200)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(800)));
    let req = format!(
        "GET /api/local-info HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
    );
    stream
        .write_all(req.as_bytes())
        .map_err(|e| format!("发送请求失败: {e}"))?;
    let mut raw = Vec::with_capacity(4096);
    let _ = stream.take(256 * 1024).read_to_end(&mut raw);
    let text = String::from_utf8_lossy(&raw);
    let (hdr, body) = text
        .split_once("\r\n\r\n")
        .ok_or_else(|| "无效 HTTP 响应".to_string())?;
    if !hdr.starts_with("HTTP/1.1 200") && !hdr.starts_with("HTTP/1.0 200") {
        return Err(format!("DeskCraft 返回非 200 状态: {}", hdr.lines().next().unwrap_or("")));
    }
    serde_json::from_str::<Value>(body.trim()).map_err(|e| format!("解析 JSON 失败: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_mcp_initialize_and_tools_list() {
        let input = concat!(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}\n",
        );
        let mut out = Vec::new();
        run_mcp_io(input.as_bytes(), &mut out);
        let output = String::from_utf8(out).unwrap();
        let lines: Vec<&str> = output.lines().collect();
        assert_eq!(lines.len(), 2, "notification must not produce a response");

        let init_resp: Value = serde_json::from_str(lines[0]).unwrap();
        assert_eq!(init_resp["jsonrpc"], "2.0");
        assert_eq!(init_resp["id"], 1);
        assert_eq!(init_resp["result"]["serverInfo"]["name"], "deskcraft-agent");
        assert_eq!(init_resp["result"]["serverInfo"]["version"], AGENT_VERSION);
        assert!(init_resp["result"]["capabilities"]["tools"].is_object());
        let instructions = init_resp["result"]["instructions"].as_str().unwrap_or("");
        assert!(instructions.contains("deskcraft_diagnose_network"));
        assert!(instructions.contains("deskcraft_setup_unattended"));

        let tools_resp: Value = serde_json::from_str(lines[1]).unwrap();
        assert_eq!(tools_resp["jsonrpc"], "2.0");
        assert_eq!(tools_resp["id"], 2);
        let tools = tools_resp["result"]["tools"].as_array().unwrap();
        assert_eq!(tools.len(), 4);
        let names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert!(names.contains(&"deskcraft_diagnose_network"));
        assert!(names.contains(&"deskcraft_configure_clash_bypass"));
        assert!(names.contains(&"deskcraft_get_connection_token"));
        assert!(names.contains(&"deskcraft_setup_unattended"));
    }

    #[test]
    fn test_mcp_setup_unattended_dry_run() {
        let req = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"deskcraft_setup_unattended\",\"arguments\":{\"port\":17900,\"pin\":\"123456\",\"dry_run\":true}}}";
        let resp_line = handle_mcp_line(req).unwrap();
        let resp: Value = serde_json::from_str(&resp_line).unwrap();
        assert_eq!(resp["id"], 9);
        assert_eq!(resp["result"]["isError"], false);
        let text = resp["result"]["content"][0]["text"].as_str().unwrap();
        let payload: Value = serde_json::from_str(text).unwrap();
        assert_eq!(payload["ok"], true);
        assert_eq!(payload["dryRun"], true);
        assert_eq!(payload["pinConfigured"], true);
        assert_eq!(payload["autostart"]["dryRun"], true);
        assert!(payload["universalDirectFallback"]["prependRules"].is_array());
    }
}
