mod protocol;

use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    response::Html,
    routing::get,
    Json, Router,
};
use clap::Parser;
use enigo::{Axis, Button, Coordinate, Direction, Enigo, Key, Keyboard, Mouse, Settings};
use futures_util::{SinkExt, StreamExt};
use image::{codecs::jpeg::JpegEncoder, imageops::FilterType, DynamicImage};
use protocol::{encode_video_packet, ControlEnvelope, DisplayDescriptor, StreamQualityConfig, FRAME_TYPE_JPEG};
use rand::Rng;
use serde::{Deserialize, Serialize};
use std::{
    io::{Read, Write},
    net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream},
    process::Command,
    sync::{
        atomic::{AtomicUsize, Ordering},
        mpsc as std_mpsc, Arc, Mutex,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{broadcast, RwLock};
use xcap::Monitor;

const AGENT_VERSION: &str = env!("CARGO_PKG_VERSION");
const WEB_HTML: &str = include_str!("web_client.html");
const MAX_CLIPBOARD_BYTES: usize = 1024 * 1024; // 1 MiB cap

#[derive(Parser, Debug)]
#[command(
    name = "deskcraft-agent",
    version = AGENT_VERSION,
    about = "DeskCraft Cross-Platform Remote Desktop Host (Windows / Ubuntu / macOS)"
)]
struct Args {
    /// Port to listen on (HTTP Web Client + WebSocket stream)
    #[arg(short, long, default_value_t = 17900)]
    port: u16,

    /// Bind IP address (default: 0.0.0.0)
    #[arg(long, default_value = "0.0.0.0")]
    bind: String,

    /// Optional network interface name to bind to (overrides --bind)
    #[arg(long)]
    interface: Option<String>,

    /// Optional custom 6-digit PIN (random if omitted)
    #[arg(long)]
    pin: Option<String>,

    /// Default resolution: original, 1080p, 720p, 540p
    #[arg(long, default_value = "1080p")]
    resolution: String,

    /// Default target FPS: 15, 30, 60
    #[arg(long, default_value_t = 30)]
    fps: u32,

    /// Default max bandwidth in Mbps (1.0 - 30.0)
    #[arg(long, default_value_t = 8.0)]
    max_mbps: f64,

    /// Automatically open http://127.0.0.1:<port>/ in default browser when ready (default: true)
    #[arg(long, default_value_t = false, conflicts_with = "no_open")]
    open: bool,

    /// Do not automatically open the default browser on startup
    #[arg(long, default_value_t = false)]
    no_open: bool,

    /// Only open the existing DeskCraft Web UI in default browser and exit
    #[arg(long, default_value_t = false)]
    open_only: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct HealthResponse {
    app: String,
    version: String,
    port: u16,
    pid: u32,
    host_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct LanCandidate {
    interface: String,
    ip: Ipv4Addr,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct DetectedAddresses {
    lan: Vec<LanCandidate>,
    tailscale: Vec<LanCandidate>,
}

#[derive(Clone, Copy, Debug)]
struct CachedMonitorRect {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
}

enum InputCommand {
    Event { env: ControlEnvelope, bounds: CachedMonitorRect },
    ReleaseAllButtons,
}

enum ClipboardCommand {
    SetRemoteText(String),
}

struct SharedState {
    pin: String,
    port: u16,
    host_name: String,
    config: RwLock<StreamQualityConfig>,
    displays: RwLock<Vec<DisplayDescriptor>>,
    monitor_rects: RwLock<Vec<CachedMonitorRect>>,
    video_tx: broadcast::Sender<Arc<Vec<u8>>>,
    ctrl_tx: broadcast::Sender<String>,
    input_tx: std_mpsc::SyncSender<InputCommand>,
    clip_tx: std_mpsc::SyncSender<ClipboardCommand>,
    active_clients: AtomicUsize,
    last_clipboard_norm: Mutex<String>,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn normalize_newlines(s: &str) -> String {
    s.replace("\r\n", "\n")
}

fn is_rfc1918_private(ip: Ipv4Addr) -> bool {
    let oct = ip.octets();
    (oct[0] == 10)
        || (oct[0] == 172 && (16..=31).contains(&oct[1]))
        || (oct[0] == 192 && oct[1] == 168)
}

fn is_tailscale_cgnat(ip: Ipv4Addr) -> bool {
    let oct = ip.octets();
    oct[0] == 100 && (64..=127).contains(&oct[1])
}

fn is_benchmark_or_special(ip: Ipv4Addr) -> bool {
    let oct = ip.octets();
    // 198.18.0.0/15 (Meta/Clash TUN), 169.254.0.0/16 (link-local), 127.0.0.0/8 (loopback)
    (oct[0] == 198 && (oct[1] == 18 || oct[1] == 19))
        || ip.is_loopback()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.is_multicast()
}

fn is_virtual_interface_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    let blocked = [
        "meta", "clash", "mihomo", "sing-box", "singbox", "v2ray", "xray",
        "tun", "tap", "utun", "tailscale", "wireguard", "wg", "wintun",
        "wsl", "hyper-v", "vethernet", "vmware", "vmnet", "vbox", "virtual",
        "docker", "podman", "br-", "veth", "cni", "flannel", "calico",
        "zerotier", "zt", "hamachi", "radmin", "npcap", "loopback", "lo",
        "anpi", "awdl", "llw", "bridge", "ap1",
    ];
    blocked.iter().any(|kw| {
        if *kw == "lo" || *kw == "wg" || *kw == "zt" {
            lower == *kw || lower.starts_with(&format!("{kw}0")) || lower.starts_with(&format!("{kw}1"))
        } else {
            lower.contains(kw)
        }
    })
}

fn lan_interface_priority(name: &str, ip: Ipv4Addr) -> (u8, u8) {
    let lower = name.to_ascii_lowercase();
    let iface_rank = if lower.contains("wlan") || lower.contains("wi-fi") || lower.contains("wifi") || lower == "en0" {
        0
    } else if lower.contains("ethernet") || lower.contains("以太网") || lower.starts_with("eth") || lower.starts_with("enp") || lower.starts_with("en") {
        1
    } else {
        2
    };
    let oct = ip.octets();
    let subnet_rank = if oct[0] == 192 && oct[1] == 168 {
        0
    } else if oct[0] == 10 {
        1
    } else {
        2
    };
    (iface_rank, subnet_rank)
}

fn classify_interfaces(entries: &[(String, Ipv4Addr)]) -> DetectedAddresses {
    let mut lan = Vec::new();
    let mut tailscale = Vec::new();

    for (name, ip) in entries {
        if is_tailscale_cgnat(*ip) {
            if !tailscale.iter().any(|c: &LanCandidate| c.ip == *ip) {
                tailscale.push(LanCandidate { interface: name.clone(), ip: *ip });
            }
            continue;
        }
        if is_benchmark_or_special(*ip) {
            continue;
        }
        if !is_rfc1918_private(*ip) {
            continue;
        }
        if is_virtual_interface_name(name) {
            continue;
        }
        if !lan.iter().any(|c: &LanCandidate| c.ip == *ip) {
            lan.push(LanCandidate { interface: name.clone(), ip: *ip });
        }
    }

    lan.sort_by_key(|c| lan_interface_priority(&c.interface, c.ip));
    DetectedAddresses { lan, tailscale }
}

fn detect_addresses() -> DetectedAddresses {
    let mut raw = Vec::new();
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if let IpAddr::V4(v4) = iface.ip() {
                raw.push((iface.name, v4));
            }
        }
    }
    classify_interfaces(&raw)
}

fn resolve_bind_ip(bind: &str, interface_opt: Option<&str>) -> Result<IpAddr, String> {
    if let Some(iface_name) = interface_opt {
        let target_lower = iface_name.trim().to_ascii_lowercase();
        let ifaces = if_addrs::get_if_addrs().map_err(|e| format!("无法枚举本机网卡: {e}"))?;
        for iface in ifaces {
            if let IpAddr::V4(v4) = iface.ip() {
                if iface.name.to_ascii_lowercase() == target_lower {
                    return Ok(IpAddr::V4(v4));
                }
            }
        }
        return Err(format!("未找到名为 \"{iface_name}\" 的 IPv4 网卡"));
    }
    bind.trim()
        .parse::<IpAddr>()
        .map_err(|_| format!("无效的 --bind 地址: \"{bind}\"（例如 0.0.0.0 或 192.168.1.162）"))
}

fn open_in_browser(url: &str) -> bool {
    #[cfg(target_os = "windows")]
    {
        Command::new("cmd").args(["/C", "start", "", url]).spawn().is_ok()
    }
    #[cfg(target_os = "macos")]
    {
        Command::new("open").arg(url).spawn().is_ok()
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        Command::new("xdg-open").arg(url).spawn().is_ok()
    }
}

/// Probes http://127.0.0.1:<port>/health to check if an existing DeskCraft instance is already running.
fn probe_existing_deskcraft(port: u16) -> Option<HealthResponse> {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(500)).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(600)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(600)));
    let req = format!("GET /health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut buf = String::new();
    let _ = stream.read_to_string(&mut buf);
    let (_, body) = buf.split_once("\r\n\r\n")?;
    let parsed: HealthResponse = serde_json::from_str(body.trim()).ok()?;
    if parsed.app == "deskcraft-agent" {
        Some(parsed)
    } else {
        None
    }
}

/// Best-effort lookup of the process currently occupying a TCP port (for clear error messages).
fn describe_port_owner(port: u16) -> Option<String> {
    #[cfg(target_os = "windows")]
    {
        let out = Command::new("netstat").args(["-ano", "-p", "TCP"]).output().ok()?;
        let txt = String::from_utf8_lossy(&out.stdout);
        let needle = format!(":{port} ");
        for line in txt.lines() {
            if line.contains(&needle) && line.contains("LISTENING") {
                if let Some(pid) = line.split_whitespace().last() {
                    let pname = Command::new("tasklist")
                        .args(["/FI", &format!("PID eq {pid}"), "/FO", "CSV", "/NH"])
                        .output()
                        .ok()
                        .and_then(|o| {
                            let s = String::from_utf8_lossy(&o.stdout);
                            s.split(',').next().map(|v| v.trim_matches('"').to_string())
                        })
                        .unwrap_or_else(|| "unknown".into());
                    return Some(format!("PID {pid} ({pname})"));
                }
            }
        }
        None
    }
    #[cfg(not(target_os = "windows"))]
    {
        let out = Command::new("lsof")
            .args(["-nP", &format!("-iTCP:{port}"), "-sTCP:LISTEN", "-F", "pc"])
            .output()
            .ok()?;
        let txt = String::from_utf8_lossy(&out.stdout);
        let mut pid = None;
        let mut cmd = None;
        for line in txt.lines() {
            if let Some(v) = line.strip_prefix('p') {
                pid = Some(v.to_string());
            } else if let Some(v) = line.strip_prefix('c') {
                cmd = Some(v.to_string());
            }
        }
        pid.map(|p| format!("PID {p} ({})", cmd.unwrap_or_else(|| "unknown".into())))
    }
}

fn probe_displays() -> (Vec<DisplayDescriptor>, Vec<CachedMonitorRect>) {
    let mons = Monitor::all().unwrap_or_default();
    let mut descs = Vec::with_capacity(mons.len());
    let mut rects = Vec::with_capacity(mons.len());
    for (i, m) in mons.into_iter().enumerate() {
        let w = m.width().unwrap_or(1920).max(1);
        let h = m.height().unwrap_or(1080).max(1);
        let x = m.x().unwrap_or(0);
        let y = m.y().unwrap_or(0);
        let name = m.name().unwrap_or_default();
        descs.push(DisplayDescriptor {
            index: i,
            name: format!("显示器 {} ({})", i + 1, name),
            width: w,
            height: h,
        });
        rects.push(CachedMonitorRect { x, y, width: w, height: h });
    }
    if rects.is_empty() {
        rects.push(CachedMonitorRect { x: 0, y: 0, width: 1920, height: 1080 });
    }
    (descs, rects)
}

/// Dedicated single-thread FIFO OS input worker owning ONE persistent Enigo instance.
fn spawn_input_worker() -> std_mpsc::SyncSender<InputCommand> {
    let (tx, rx) = std_mpsc::sync_channel::<InputCommand>(256);
    std::thread::Builder::new()
        .name("deskcraft-input".into())
        .spawn(move || {
            let mut enigo = Enigo::new(&Settings::default()).ok();
            let mut held_buttons: [bool; 3] = [false; 3];
            while let Ok(cmd) = rx.recv() {
                if enigo.is_none() {
                    enigo = Enigo::new(&Settings::default()).ok();
                }
                let Some(e) = enigo.as_mut() else { continue };
                match cmd {
                    InputCommand::ReleaseAllButtons => {
                        for (idx, b) in [Button::Left, Button::Middle, Button::Right].iter().enumerate() {
                            if held_buttons[idx] {
                                let _ = e.button(*b, Direction::Release);
                                held_buttons[idx] = false;
                            }
                        }
                    }
                    InputCommand::Event { env, bounds } => match env.msg_type.as_str() {
                        "input_mouse" => {
                            let nx = env.x.unwrap_or(0.5).clamp(0.0, 1.0);
                            let ny = env.y.unwrap_or(0.5).clamp(0.0, 1.0);
                            let px = bounds.x + (nx * bounds.width as f64) as i32;
                            let py = bounds.y + (ny * bounds.height as f64) as i32;
                            let _ = e.move_mouse(px, py, Coordinate::Abs);
                            let (btn_idx, btn) = match env.button.unwrap_or(0) {
                                1 => (1, Button::Middle),
                                2 => (2, Button::Right),
                                _ => (0, Button::Left),
                            };
                            match env.action.as_deref().unwrap_or("move") {
                                "down" => {
                                    let _ = e.button(btn, Direction::Press);
                                    held_buttons[btn_idx] = true;
                                }
                                "up" => {
                                    let _ = e.button(btn, Direction::Release);
                                    held_buttons[btn_idx] = false;
                                }
                                _ => {}
                            }
                        }
                        "input_scroll" => {
                            let dy = -(env.delta_y.unwrap_or(0.0) / 30.0).clamp(-12.0, 12.0) as i32;
                            let dx = -(env.delta_x.unwrap_or(0.0) / 30.0).clamp(-12.0, 12.0) as i32;
                            if dy != 0 {
                                let _ = e.scroll(dy, Axis::Vertical);
                            }
                            if dx != 0 {
                                let _ = e.scroll(dx, Axis::Horizontal);
                            }
                        }
                        "input_key" => {
                            let dir = if env.is_down.unwrap_or(true) {
                                Direction::Press
                            } else {
                                Direction::Release
                            };
                            if let Some(k) = map_key(env.key.as_deref(), env.code.as_deref(), env.key_code) {
                                let _ = e.key(k, dir);
                            }
                        }
                        _ => {}
                    },
                }
            }
        })
        .expect("spawn input worker");
    tx
}

fn map_key(key: Option<&str>, code: Option<&str>, mac_vk: Option<i32>) -> Option<Key> {
    if let Some(c) = code {
        if let Some(k) = map_w3c_code(c) {
            return Some(k);
        }
    }
    if let Some(vk) = mac_vk {
        if let Some(k) = map_macos_vk(vk) {
            return Some(k);
        }
    }
    if let Some(k) = key {
        let mut chars = k.chars();
        if let (Some(c), None) = (chars.next(), chars.next()) {
            return Some(Key::Unicode(c));
        }
    }
    None
}

fn map_w3c_code(code: &str) -> Option<Key> {
    if let Some(rest) = code.strip_prefix("Key") {
        if let Some(ch) = rest.chars().next() {
            return Some(Key::Unicode(ch.to_ascii_lowercase()));
        }
    }
    if let Some(rest) = code.strip_prefix("Digit") {
        if let Some(ch) = rest.chars().next() {
            return Some(Key::Unicode(ch));
        }
    }
    match code {
        "Enter" | "NumpadEnter" => Some(Key::Return),
        "Backspace" => Some(Key::Backspace),
        "Tab" => Some(Key::Tab),
        "Space" => Some(Key::Space),
        "Escape" => Some(Key::Escape),
        "Delete" => Some(Key::Delete),
        "Home" => Some(Key::Home),
        "End" => Some(Key::End),
        "PageUp" => Some(Key::PageUp),
        "PageDown" => Some(Key::PageDown),
        "CapsLock" => Some(Key::CapsLock),
        "ArrowLeft" => Some(Key::LeftArrow),
        "ArrowRight" => Some(Key::RightArrow),
        "ArrowUp" => Some(Key::UpArrow),
        "ArrowDown" => Some(Key::DownArrow),
        "ShiftLeft" | "ShiftRight" => Some(Key::Shift),
        "ControlLeft" | "ControlRight" => Some(Key::Control),
        "AltLeft" | "AltRight" => Some(Key::Alt),
        "MetaLeft" | "MetaRight" => Some(Key::Meta),
        "F1" => Some(Key::F1), "F2" => Some(Key::F2), "F3" => Some(Key::F3),
        "F4" => Some(Key::F4), "F5" => Some(Key::F5), "F6" => Some(Key::F6),
        "F7" => Some(Key::F7), "F8" => Some(Key::F8), "F9" => Some(Key::F9),
        "F10" => Some(Key::F10), "F11" => Some(Key::F11), "F12" => Some(Key::F12),
        "Minus" => Some(Key::Unicode('-')),
        "Equal" => Some(Key::Unicode('=')),
        "BracketLeft" => Some(Key::Unicode('[')),
        "BracketRight" => Some(Key::Unicode(']')),
        "Backslash" => Some(Key::Unicode('\\')),
        "Semicolon" => Some(Key::Unicode(';')),
        "Quote" => Some(Key::Unicode('\'')),
        "Comma" => Some(Key::Unicode(',')),
        "Period" => Some(Key::Unicode('.')),
        "Slash" => Some(Key::Unicode('/')),
        "Backquote" => Some(Key::Unicode('`')),
        _ => None,
    }
}

fn map_macos_vk(vk: i32) -> Option<Key> {
    let code = match vk {
        0 => "KeyA", 1 => "KeyS", 2 => "KeyD", 3 => "KeyF", 4 => "KeyH", 5 => "KeyG",
        6 => "KeyZ", 7 => "KeyX", 8 => "KeyC", 9 => "KeyV", 11 => "KeyB", 12 => "KeyQ",
        13 => "KeyW", 14 => "KeyE", 15 => "KeyR", 16 => "KeyY", 17 => "KeyT",
        18 => "Digit1", 19 => "Digit2", 20 => "Digit3", 21 => "Digit4", 22 => "Digit6",
        23 => "Digit5", 24 => "Equal", 25 => "Digit9", 26 => "Digit7", 27 => "Minus",
        28 => "Digit8", 29 => "Digit0", 30 => "BracketRight", 31 => "KeyO", 32 => "KeyU",
        33 => "BracketLeft", 34 => "KeyI", 35 => "KeyP", 36 => "Enter", 37 => "KeyL",
        38 => "KeyJ", 39 => "Quote", 40 => "KeyK", 41 => "Semicolon", 42 => "Backslash",
        43 => "Comma", 44 => "Slash", 45 => "KeyN", 46 => "KeyM", 47 => "Period",
        48 => "Tab", 49 => "Space", 50 => "Backquote", 51 => "Backspace", 53 => "Escape",
        55 | 54 => "MetaLeft", 56 | 60 => "ShiftLeft", 57 => "CapsLock",
        58 | 61 => "AltLeft", 59 | 62 => "ControlLeft",
        115 => "Home", 116 => "PageUp", 117 => "Delete", 119 => "End", 121 => "PageDown",
        123 => "ArrowLeft", 124 => "ArrowRight", 125 => "ArrowDown", 126 => "ArrowUp",
        _ => return None,
    };
    map_w3c_code(code)
}

async fn index_handler() -> Html<&'static str> {
    Html(WEB_HTML)
}

async fn health_handler(State(state): State<Arc<SharedState>>) -> Json<HealthResponse> {
    Json(HealthResponse {
        app: "deskcraft-agent".into(),
        version: AGENT_VERSION.into(),
        port: state.port,
        pid: std::process::id(),
        host_name: state.host_name.clone(),
    })
}

async fn ws_handler(ws: WebSocketUpgrade, State(state): State<Arc<SharedState>>) -> axum::response::Response {
    ws.max_message_size(2 * 1024 * 1024)
        .max_frame_size(2 * 1024 * 1024)
        .on_upgrade(move |socket| handle_socket(socket, state))
}

async fn handle_socket(socket: WebSocket, state: Arc<SharedState>) {
    let (mut sender, mut receiver) = socket.split();
    let mut authed = false;
    let mut video_rx = state.video_tx.subscribe();
    let mut ctrl_rx = state.ctrl_tx.subscribe();

    loop {
        tokio::select! {
            biased;
            incoming = receiver.next() => {
                let Some(Ok(msg)) = incoming else { break; };
                if let Message::Text(txt) = msg {
                    let Ok(env) = serde_json::from_str::<ControlEnvelope>(&txt) else { continue; };
                    match env.msg_type.as_str() {
                        "auth" => {
                            let pin = env.pin.unwrap_or_default();
                            if pin.trim() == state.pin {
                                if !authed {
                                    authed = true;
                                    state.active_clients.fetch_add(1, Ordering::Relaxed);
                                }
                                let cfg = state.config.read().await.clone();
                                let displays = state.displays.read().await.clone();
                                let reply = ControlEnvelope {
                                    msg_type: "auth_ok".into(),
                                    host_name: Some(state.host_name.clone()),
                                    ok: Some(true),
                                    config: Some(cfg.clone()),
                                    displays: Some(displays),
                                    ..Default::default()
                                };
                                if let Ok(j) = serde_json::to_string(&reply) {
                                    let _ = sender.send(Message::Text(j)).await;
                                }
                                if cfg.clipboard_sync {
                                    let clip = state.last_clipboard_norm.lock().unwrap_or_else(|e| e.into_inner()).clone();
                                    if !clip.is_empty() {
                                        let cmsg = ControlEnvelope {
                                            msg_type: "clipboard_sync".into(),
                                            text: Some(clip),
                                            ..Default::default()
                                        };
                                        if let Ok(j) = serde_json::to_string(&cmsg) {
                                            let _ = sender.send(Message::Text(j)).await;
                                        }
                                    }
                                }
                            } else {
                                let reply = ControlEnvelope {
                                    msg_type: "auth_fail".into(),
                                    ok: Some(false),
                                    message: Some("访问码不正确，请核对主机 PIN".into()),
                                    ..Default::default()
                                };
                                if let Ok(j) = serde_json::to_string(&reply) {
                                    let _ = sender.send(Message::Text(j)).await;
                                }
                                break;
                            }
                        }
                        "stream_config" if authed => {
                            if let Some(mut cfg) = env.config {
                                cfg.codec = "jpeg".into();
                                cfg.fps = cfg.fps.clamp(5, 60);
                                cfg.max_bitrate_mbps = cfg.max_bitrate_mbps.clamp(1.0, 30.0);
                                let disp_count = state.monitor_rects.read().await.len().max(1);
                                cfg.display_index = cfg.display_index.min(disp_count - 1);
                                *state.config.write().await = cfg.clone();
                                let sync = ControlEnvelope {
                                    msg_type: "stream_config".into(),
                                    config: Some(cfg),
                                    ..Default::default()
                                };
                                if let Ok(j) = serde_json::to_string(&sync) {
                                    let _ = state.ctrl_tx.send(j);
                                }
                            }
                        }
                        "clipboard_sync" if authed => {
                            if let Some(text) = env.text {
                                let enabled = state.config.read().await.clipboard_sync;
                                if enabled && !text.is_empty() && text.len() <= MAX_CLIPBOARD_BYTES {
                                    let norm = normalize_newlines(&text);
                                    *state.last_clipboard_norm.lock().unwrap_or_else(|e| e.into_inner()) = norm;
                                    let _ = state.clip_tx.try_send(ClipboardCommand::SetRemoteText(text));
                                }
                            }
                        }
                        "input_mouse" | "input_scroll" | "input_key" if authed => {
                            let disp_idx = state.config.read().await.display_index;
                            let rects = state.monitor_rects.read().await;
                            let bounds = rects.get(disp_idx).or_else(|| rects.first()).copied().unwrap_or(CachedMonitorRect {
                                x: 0, y: 0, width: 1920, height: 1080,
                            });
                            let _ = state.input_tx.try_send(InputCommand::Event { env, bounds });
                        }
                        "ping" => {
                            let pong = ControlEnvelope {
                                msg_type: "pong".into(),
                                ts: env.ts,
                                ..Default::default()
                            };
                            if let Ok(j) = serde_json::to_string(&pong) {
                                let _ = sender.send(Message::Text(j)).await;
                            }
                        }
                        _ => {}
                    }
                }
            }
            vid = video_rx.recv(), if authed => {
                match vid {
                    Ok(frame) => {
                        match tokio::time::timeout(Duration::from_secs(2), sender.send(Message::Binary((*frame).clone()))).await {
                            Ok(Ok(())) => {}
                            _ => break,
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
            ctrl = ctrl_rx.recv(), if authed => {
                if let Ok(txt) = ctrl {
                    if tokio::time::timeout(Duration::from_secs(2), sender.send(Message::Text(txt))).await.is_err() {
                        break;
                    }
                }
            }
        }
    }

    if authed {
        let _ = state.input_tx.try_send(InputCommand::ReleaseAllButtons);
        state.active_clients.fetch_sub(1, Ordering::Relaxed);
    }
}

#[tokio::main]
async fn main() {
    let args = Args::parse();
    let local_url = format!("http://127.0.0.1:{}/", args.port);
    let should_open_browser = !args.no_open;

    // --open-only: just open the control page and exit
    if args.open_only {
        println!("[DeskCraft] 正在打开本机控制页: {local_url}");
        let _ = open_in_browser(&local_url);
        return;
    }

    let bind_ip = match resolve_bind_ip(&args.bind, args.interface.as_deref()) {
        Ok(ip) => ip,
        Err(msg) => {
            eprintln!("[DeskCraft ERROR] {msg}");
            std::process::exit(2);
        }
    };
    let bind_addr = SocketAddr::new(bind_ip, args.port);

    // Step 1: Bind port FIRST before printing Ready banner or spawning workers!
    let listener = match tokio::net::TcpListener::bind(bind_addr).await {
        Ok(l) => l,
        Err(err) => {
            if err.kind() == std::io::ErrorKind::AddrInUse {
                if let Some(existing) = probe_existing_deskcraft(args.port) {
                    println!(
                        "[DeskCraft] 检测到已有 DeskCraft v{} 实例正在监听端口 {} (PID {}, 主机: {})。",
                        existing.version, existing.port, existing.pid, existing.host_name
                    );
                    if should_open_browser {
                        println!("[DeskCraft] 已直接为您打开控制页: {local_url}");
                        let _ = open_in_browser(&local_url);
                    } else {
                        println!("[DeskCraft] 请在浏览器打开: {local_url}");
                    }
                    let _ = std::io::stdout().flush();
                    return;
                }
                let owner = describe_port_owner(args.port).unwrap_or_else(|| "未知进程".into());
                eprintln!("[DeskCraft ERROR] 端口 {} 已被其他程序占用（{}），无法启动。", args.port, owner);
                eprintln!("  建议命令: deskcraft-agent --port {}", args.port.saturating_add(1));
                let _ = std::io::stderr().flush();
                std::process::exit(1);
            }
            eprintln!("[DeskCraft ERROR] 绑定 {} 失败: {}", bind_addr, err);
            let _ = std::io::stderr().flush();
            std::process::exit(1);
        }
    };

    let pin = args.pin.unwrap_or_else(|| format!("{:06}", rand::thread_rng().gen_range(100_000..=999_999)));
    let host_name = std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| format!("DeskCraft-{}", std::env::consts::OS));

    let init_cfg = StreamQualityConfig {
        resolution: args.resolution,
        fps: args.fps.clamp(5, 60),
        max_bitrate_mbps: args.max_mbps.clamp(1.0, 30.0),
        codec: "jpeg".into(),
        jpeg_quality: 0.72,
        clipboard_sync: true,
        display_index: 0,
    };

    let (video_tx, _) = broadcast::channel::<Arc<Vec<u8>>>(4);
    let (ctrl_tx, _) = broadcast::channel::<String>(32);
    let input_tx = spawn_input_worker();
    let (clip_tx, clip_rx) = std_mpsc::sync_channel::<ClipboardCommand>(32);

    let state = Arc::new(SharedState {
        pin: pin.clone(),
        port: args.port,
        host_name: host_name.clone(),
        config: RwLock::new(init_cfg),
        displays: RwLock::new(Vec::new()),
        monitor_rects: RwLock::new(vec![CachedMonitorRect { x: 0, y: 0, width: 1920, height: 1080 }]),
        video_tx,
        ctrl_tx,
        input_tx,
        clip_tx,
        active_clients: AtomicUsize::new(0),
        last_clipboard_norm: Mutex::new(String::new()),
    });

    // Spawn HTTP + WebSocket server immediately on the already-bound listener!
    let app = Router::new()
        .route("/", get(index_handler))
        .route("/health", get(health_handler))
        .route("/ws", get(ws_handler))
        .with_state(state.clone());

    let server_handle = tokio::spawn(async move {
        if let Err(e) = axum::serve(listener, app).await {
            eprintln!("[DeskCraft ERROR] 服务异常退出: {e}");
        }
    });

    // Probe displays asynchronously in background so startup/readiness is instant (0ms block!)
    let init_disp_state = state.clone();
    tokio::spawn(async move {
        if let Ok((d, r)) = tokio::task::spawn_blocking(probe_displays).await {
            *init_disp_state.displays.write().await = d;
            *init_disp_state.monitor_rects.write().await = r;
        }
    });

    // Dedicated Persistent Clipboard Thread
    let clip_state = state.clone();
    std::thread::Builder::new()
        .name("deskcraft-clipboard".into())
        .spawn(move || {
            let mut cb = arboard::Clipboard::new().ok();
            loop {
                while let Ok(ClipboardCommand::SetRemoteText(txt)) = clip_rx.try_recv() {
                    if cb.is_none() {
                        cb = arboard::Clipboard::new().ok();
                    }
                    if let Some(c) = cb.as_mut() {
                        if c.set_text(txt).is_err() {
                            cb = arboard::Clipboard::new().ok();
                        }
                    }
                }
                if clip_state.active_clients.load(Ordering::Relaxed) > 0 {
                    if cb.is_none() {
                        cb = arboard::Clipboard::new().ok();
                    }
                    if let Some(c) = cb.as_mut() {
                        if let Ok(text) = c.get_text() {
                            if !text.is_empty() && text.len() <= MAX_CLIPBOARD_BYTES {
                                let norm = normalize_newlines(&text);
                                let mut guard = clip_state.last_clipboard_norm.lock().unwrap_or_else(|e| e.into_inner());
                                if *guard != norm {
                                    *guard = norm;
                                    drop(guard);
                                    let msg = ControlEnvelope {
                                        msg_type: "clipboard_sync".into(),
                                        text: Some(text),
                                        ..Default::default()
                                    };
                                    if let Ok(j) = serde_json::to_string(&msg) {
                                        let _ = clip_state.ctrl_tx.send(j);
                                    }
                                }
                            }
                        }
                    }
                }
                std::thread::sleep(Duration::from_millis(350));
            }
        })
        .expect("spawn clipboard worker");

    // Periodic display refresh while clients connected
    let disp_state = state.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(4));
        loop {
            interval.tick().await;
            if disp_state.active_clients.load(Ordering::Relaxed) == 0 {
                continue;
            }
            if let Ok((d, r)) = tokio::task::spawn_blocking(probe_displays).await {
                *disp_state.displays.write().await = d;
                *disp_state.monitor_rects.write().await = r;
            }
        }
    });

    // Adaptive Screen Capture Loop
    let cap_state = state.clone();
    tokio::spawn(async move {
        let mut cur_quality: u8 = 72;
        let mut last_bytes: usize = 0;
        loop {
            if cap_state.active_clients.load(Ordering::Relaxed) == 0 {
                tokio::time::sleep(Duration::from_millis(200)).await;
                continue;
            }
            let cfg = cap_state.config.read().await.clone();
            let frame_interval = Duration::from_millis((1000 / cfg.fps.clamp(5, 60)) as u64);
            let started = tokio::time::Instant::now();
            cur_quality = cfg.effective_jpeg_quality(cur_quality, last_bytes);
            let q = cur_quality;
            let cfg_clone = cfg.clone();

            let encoded = tokio::task::spawn_blocking(move || -> Option<Vec<u8>> {
                let monitors = Monitor::all().ok()?;
                let mon = monitors.get(cfg_clone.display_index).or_else(|| monitors.first())?;
                let rgba = mon.capture_image().ok()?;
                let (tw, th) = cfg_clone.target_size(rgba.width(), rgba.height());
                let dyn_img = DynamicImage::ImageRgba8(rgba);
                let filter = if cfg_clone.fps >= 30 { FilterType::Nearest } else { FilterType::Triangle };
                let rgb = if tw != dyn_img.width() || th != dyn_img.height() {
                    dyn_img.resize_exact(tw, th, filter).to_rgb8()
                } else {
                    dyn_img.to_rgb8()
                };
                let mut jpeg_buf = Vec::with_capacity(64 * 1024);
                let mut enc = JpegEncoder::new_with_quality(&mut jpeg_buf, q);
                enc.encode_image(&rgb).ok()?;
                Some(encode_video_packet(FRAME_TYPE_JPEG, tw, th, now_ms(), &jpeg_buf))
            })
            .await
            .ok()
            .flatten();

            if let Some(pkt) = encoded {
                last_bytes = pkt.len();
                let _ = cap_state.video_tx.send(Arc::new(pkt));
            }
            let elapsed = started.elapsed();
            if elapsed < frame_interval {
                tokio::time::sleep(frame_interval - elapsed).await;
            }
        }
    });

    // Wait briefly until server task is actively serving /health before printing Ready banner!
    for _ in 0..20 {
        if probe_existing_deskcraft(args.port).is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }

    let addrs = detect_addresses();
    println!("====================================================");
    println!("  [已就绪] DeskCraft Host Agent v{} ({})", AGENT_VERSION, std::env::consts::OS);
    println!("  主机名称  : {}", host_name);
    println!("  监听地址  : {}", bind_addr);
    println!("  6 位 PIN  : {}", pin);
    println!("  本机控制页: {}", local_url);
    if addrs.lan.is_empty() {
        println!("  局域网直连: (未检测到真实私网网卡)");
    } else {
        for c in &addrs.lan {
            println!("  局域网直连 [{}]: http://{}:{}", c.interface, c.ip, args.port);
        }
    }
    for c in &addrs.tailscale {
        println!("  Tailscale [{}]: http://{}:{}", c.interface, c.ip, args.port);
    }
    println!("  说明: 可用 Mac 版 DeskCraft.app 原生连接，或浏览器打开上方地址控制");
    println!("====================================================");
    let _ = std::io::stdout().flush();

    if should_open_browser {
        let _ = open_in_browser(&local_url);
    }

    let _ = server_handle.await;
}

#[cfg(test)]
mod addr_tests {
    use super::*;

    #[test]
    fn test_filters_meta_tun_and_virtual_nics() {
        let sample = vec![
            ("Meta".to_string(), Ipv4Addr::new(198, 18, 0, 1)),
            ("Tailscale".to_string(), Ipv4Addr::new(100, 79, 14, 34)),
            ("vEthernet (WSL)".to_string(), Ipv4Addr::new(172, 24, 16, 1)),
            ("VMware Network Adapter VMnet8".to_string(), Ipv4Addr::new(192, 168, 159, 1)),
            ("WLAN".to_string(), Ipv4Addr::new(192, 168, 1, 162)),
            ("Loopback Pseudo-Interface 1".to_string(), Ipv4Addr::new(127, 0, 0, 1)),
        ];
        let detected = classify_interfaces(&sample);
        assert_eq!(detected.lan.len(), 1);
        assert_eq!(detected.lan[0].interface, "WLAN");
        assert_eq!(detected.lan[0].ip, Ipv4Addr::new(192, 168, 1, 162));
        assert_eq!(detected.tailscale.len(), 1);
        assert_eq!(detected.tailscale[0].ip, Ipv4Addr::new(100, 79, 14, 34));
    }

    #[test]
    fn test_multiple_real_lan_nics_sorted_and_listed() {
        let sample = vec![
            ("Ethernet".to_string(), Ipv4Addr::new(10, 0, 0, 5)),
            ("WLAN".to_string(), Ipv4Addr::new(192, 168, 1, 162)),
        ];
        let detected = classify_interfaces(&sample);
        assert_eq!(detected.lan.len(), 2);
        assert_eq!(detected.lan[0].interface, "WLAN");
        assert_eq!(detected.lan[1].interface, "Ethernet");
    }
}
