use serde::Serialize;
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
};

pub const MACOS_AGENT_LABEL: &str = "io.github.mofinnear.deskcraft-agent";
pub const WINDOWS_TASK_NAME: &str = "DeskCraftAgent";
pub const LINUX_SERVICE_NAME: &str = "deskcraft-agent.service";

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AutostartStatus {
    pub os: String,
    pub enabled: bool,
    pub method: String,
    pub target: String,
    pub exec_path: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AutostartActionResult {
    pub ok: bool,
    pub status: String,
    pub os: String,
    pub method: String,
    pub target: String,
    pub dry_run: bool,
    pub enabled: bool,
    pub command_or_content: String,
    pub message: String,
}

pub fn current_exe_path() -> PathBuf {
    std::env::current_exe().unwrap_or_else(|_| PathBuf::from("deskcraft-agent"))
}

pub fn build_agent_args(port: u16, pin: Option<&str>) -> Vec<String> {
    let mut args = vec!["--port".to_string(), port.to_string(), "--no-open".to_string()];
    if let Some(raw_pin) = pin {
        let trimmed = raw_pin.trim();
        if !trimmed.is_empty() {
            args.push("--pin".to_string());
            args.push(trimmed.to_string());
        }
    }
    args
}

fn xml_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

#[allow(dead_code)]
pub fn default_macos_plist_path() -> Option<PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(
        PathBuf::from(home)
            .join("Library")
            .join("LaunchAgents")
            .join(format!("{MACOS_AGENT_LABEL}.plist")),
    )
}

#[allow(dead_code)]
pub fn default_linux_service_path() -> Option<PathBuf> {
    let base = if let Some(xdg) = std::env::var_os("XDG_CONFIG_HOME") {
        if !xdg.is_empty() {
            PathBuf::from(xdg)
        } else {
            PathBuf::from(std::env::var_os("HOME")?).join(".config")
        }
    } else {
        PathBuf::from(std::env::var_os("HOME")?).join(".config")
    };
    Some(base.join("systemd").join("user").join(LINUX_SERVICE_NAME))
}

#[allow(dead_code)]
pub fn build_launchd_plist(exec_path: &Path, port: u16, pin: Option<&str>) -> String {
    let mut args = vec![exec_path.to_string_lossy().into_owned()];
    args.extend(build_agent_args(port, pin));

    let mut prog_args = String::new();
    for a in args {
        prog_args.push_str("    <string>");
        prog_args.push_str(&xml_escape(&a));
        prog_args.push_str("</string>\n");
    }

    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>{label}</string>
  <key>ProgramArguments</key>
  <array>
{prog_args}  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>Crashed</key>
    <true/>
  </dict>
</dict>
</plist>
"#,
        label = MACOS_AGENT_LABEL
    )
}

#[allow(dead_code)]
pub fn build_systemd_unit(exec_path: &Path, port: u16, pin: Option<&str>) -> String {
    let args = build_agent_args(port, pin);
    let quoted_args: Vec<String> = args
        .into_iter()
        .map(|a| {
            if a.contains(' ') || a.contains('"') {
                format!("\"{}\"", a.replace('"', "\\\""))
            } else {
                a
            }
        })
        .collect();
    let exec_line = format!("\"{}\" {}", exec_path.display(), quoted_args.join(" "));

    format!(
        r#"[Unit]
Description=DeskCraft Cross-Platform Remote Desktop Host Agent
After=network-online.target graphical-session.target
Wants=network-online.target

[Service]
Type=simple
ExecStart={exec_line}
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
"#
    )
}

#[allow(dead_code)]
pub fn build_windows_schtasks_args(
    exec_path: &Path,
    port: u16,
    pin: Option<&str>,
    system_level: bool,
) -> Vec<String> {
    let args = build_agent_args(port, pin);
    let tr = format!("\"{}\" {}", exec_path.display(), args.join(" "));
    let schedule = if system_level { "ONSTART" } else { "ONLOGON" };
    vec![
        "/Create".into(),
        "/TN".into(),
        WINDOWS_TASK_NAME.into(),
        "/SC".into(),
        schedule.into(),
        "/RL".into(),
        "HIGHEST".into(),
        "/TR".into(),
        tr,
        "/F".into(),
    ]
}

#[allow(dead_code)]
pub fn build_windows_schtasks_command(
    exec_path: &Path,
    port: u16,
    pin: Option<&str>,
    system_level: bool,
) -> String {
    let args = build_windows_schtasks_args(exec_path, port, pin, system_level);
    let formatted: Vec<String> = args
        .into_iter()
        .map(|a| {
            if a.contains(' ') || a.contains('"') {
                format!("\"{}\"", a.replace('"', "\\\""))
            } else {
                a
            }
        })
        .collect();
    format!("schtasks {}", formatted.join(" "))
}

#[allow(dead_code)]
pub fn build_windows_task_xml(
    exec_path: &Path,
    port: u16,
    pin: Option<&str>,
    system_level: bool,
    highest_privilege: bool,
) -> String {
    let trigger = if system_level {
        "    <BootTrigger>\n      <Enabled>true</Enabled>\n    </BootTrigger>"
    } else {
        "    <LogonTrigger>\n      <Enabled>true</Enabled>\n    </LogonTrigger>"
    };
    let run_level = if highest_privilege {
        "HighestAvailable"
    } else {
        "LeastPrivilege"
    };
    let args = build_agent_args(port, pin).join(" ");
    let cmd_escaped = xml_escape(&exec_path.to_string_lossy());
    let args_escaped = xml_escape(&args);

    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Triggers>
{trigger}
  </Triggers>
  <Principals>
    <Principal id="Author">
      <RunLevel>{run_level}</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Enabled>true</Enabled>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>999</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>{cmd_escaped}</Command>
      <Arguments>{args_escaped}</Arguments>
    </Exec>
  </Actions>
</Task>
"#
    )
}

pub fn install_autostart(
    port: u16,
    pin: Option<&str>,
    dry_run: bool,
) -> Result<AutostartActionResult, String> {
    install_autostart_with_options(port, pin, false, dry_run, None, None)
}

pub fn install_autostart_with_options(
    port: u16,
    pin: Option<&str>,
    system_level: bool,
    dry_run: bool,
    target_override: Option<&Path>,
    exec_override: Option<&Path>,
) -> Result<AutostartActionResult, String> {
    let exec_path = exec_override
        .map(Path::to_path_buf)
        .unwrap_or_else(current_exe_path);

    #[cfg(target_os = "windows")]
    {
        let _ = target_override;
        let cmd_str = build_windows_schtasks_command(&exec_path, port, pin, system_level);
        if dry_run {
            return Ok(AutostartActionResult {
                ok: true,
                status: "dry_run".into(),
                os: "windows".into(),
                method: "schtasks".into(),
                target: WINDOWS_TASK_NAME.into(),
                dry_run: true,
                enabled: false,
                command_or_content: cmd_str,
                message: format!("[Dry-Run] 将注册 Windows 计划任务 {WINDOWS_TASK_NAME}"),
            });
        }
        return install_windows_schtasks(&exec_path, port, pin, system_level, &cmd_str);
    }

    #[cfg(target_os = "macos")]
    {
        let _ = system_level;
        return install_macos_plist(&exec_path, port, pin, dry_run, target_override);
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let _ = system_level;
        return install_linux_systemd(&exec_path, port, pin, dry_run, target_override);
    }
}

pub fn uninstall_autostart(dry_run: bool) -> Result<AutostartActionResult, String> {
    uninstall_autostart_at(dry_run, None)
}

pub fn uninstall_autostart_at(
    dry_run: bool,
    target_override: Option<&Path>,
) -> Result<AutostartActionResult, String> {
    #[cfg(target_os = "windows")]
    {
        let _ = target_override;
        let cmd_str = format!("schtasks /Delete /TN {WINDOWS_TASK_NAME} /F");
        if dry_run {
            return Ok(AutostartActionResult {
                ok: true,
                status: "dry_run".into(),
                os: "windows".into(),
                method: "schtasks".into(),
                target: WINDOWS_TASK_NAME.into(),
                dry_run: true,
                enabled: autostart_status().enabled,
                command_or_content: cmd_str,
                message: format!("[Dry-Run] 将移除 Windows 计划任务 {WINDOWS_TASK_NAME}"),
            });
        }
        let out = Command::new("schtasks")
            .args(["/Delete", "/TN", WINDOWS_TASK_NAME, "/F"])
            .output()
            .map_err(|e| format!("执行 schtasks 失败: {e}"))?;
        if out.status.success() {
            return Ok(AutostartActionResult {
                ok: true,
                status: "uninstalled".into(),
                os: "windows".into(),
                method: "schtasks".into(),
                target: WINDOWS_TASK_NAME.into(),
                dry_run: false,
                enabled: false,
                command_or_content: cmd_str,
                message: format!("已移除 Windows 计划任务 {WINDOWS_TASK_NAME}"),
            });
        }
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Ok(AutostartActionResult {
            ok: true,
            status: "not_installed".into(),
            os: "windows".into(),
            method: "schtasks".into(),
            target: WINDOWS_TASK_NAME.into(),
            dry_run: false,
            enabled: false,
            command_or_content: cmd_str,
            message: format!("计划任务未安装或已移除 ({stderr})"),
        });
    }

    #[cfg(target_os = "macos")]
    {
        let plist_path = match target_override {
            Some(p) => p.to_path_buf(),
            None => default_macos_plist_path()
                .ok_or_else(|| "无法定位 HOME 目录以卸载 LaunchAgent".to_string())?,
        };
        let target_str = plist_path.to_string_lossy().into_owned();
        if dry_run {
            return Ok(AutostartActionResult {
                ok: true,
                status: "dry_run".into(),
                os: "macos".into(),
                method: "launchd".into(),
                target: target_str.clone(),
                dry_run: true,
                enabled: plist_path.is_file(),
                command_or_content: format!("rm {target_str}"),
                message: format!("[Dry-Run] 将移除 LaunchAgent: {target_str}"),
            });
        }
        if target_override.is_none() {
            run_macos_launchctl_unload(&plist_path);
        }
        if plist_path.is_file() {
            fs::remove_file(&plist_path)
                .map_err(|e| format!("移除 {} 失败: {e}", plist_path.display()))?;
            return Ok(AutostartActionResult {
                ok: true,
                status: "uninstalled".into(),
                os: "macos".into(),
                method: "launchd".into(),
                target: target_str.clone(),
                dry_run: false,
                enabled: false,
                command_or_content: target_str,
                message: format!("已停用并删除开机自启配置: {}", plist_path.display()),
            });
        }
        return Ok(AutostartActionResult {
            ok: true,
            status: "not_installed".into(),
            os: "macos".into(),
            method: "launchd".into(),
            target: target_str,
            dry_run: false,
            enabled: false,
            command_or_content: String::new(),
            message: "未检测到 macOS LaunchAgent 自启配置，无需清理".into(),
        });
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let service_path = match target_override {
            Some(p) => p.to_path_buf(),
            None => default_linux_service_path()
                .ok_or_else(|| "无法定位 ~/.config 目录以卸载 systemd user unit".to_string())?,
        };
        let target_str = service_path.to_string_lossy().into_owned();
        if dry_run {
            return Ok(AutostartActionResult {
                ok: true,
                status: "dry_run".into(),
                os: "linux".into(),
                method: "systemd_user".into(),
                target: target_str.clone(),
                dry_run: true,
                enabled: service_path.is_file(),
                command_or_content: format!("systemctl --user disable --now {LINUX_SERVICE_NAME}"),
                message: format!("[Dry-Run] 将停用并删除 systemd 服务: {target_str}"),
            });
        }
        if target_override.is_none() {
            let _ = Command::new("systemctl")
                .args(["--user", "disable", "--now", LINUX_SERVICE_NAME])
                .output();
        }
        if service_path.is_file() {
            fs::remove_file(&service_path)
                .map_err(|e| format!("移除 {} 失败: {e}", service_path.display()))?;
            if target_override.is_none() {
                let _ = Command::new("systemctl")
                    .args(["--user", "daemon-reload"])
                    .output();
            }
            return Ok(AutostartActionResult {
                ok: true,
                status: "uninstalled".into(),
                os: "linux".into(),
                method: "systemd_user".into(),
                target: target_str.clone(),
                dry_run: false,
                enabled: false,
                command_or_content: target_str,
                message: format!("已停用并删除开机自启服务: {}", service_path.display()),
            });
        }
        return Ok(AutostartActionResult {
            ok: true,
            status: "not_installed".into(),
            os: "linux".into(),
            method: "systemd_user".into(),
            target: target_str,
            dry_run: false,
            enabled: false,
            command_or_content: String::new(),
            message: "未检测到 systemd 用户自启服务，无需清理".into(),
        });
    }
}

pub fn autostart_status() -> AutostartStatus {
    autostart_status_at(None)
}

pub fn autostart_status_at(target_override: Option<&Path>) -> AutostartStatus {
    let exec_path = current_exe_path().to_string_lossy().into_owned();

    #[cfg(target_os = "windows")]
    {
        let _ = target_override;
        let enabled = Command::new("schtasks")
            .args(["/Query", "/TN", WINDOWS_TASK_NAME])
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false);
        return AutostartStatus {
            os: "windows".into(),
            enabled,
            method: "schtasks".into(),
            target: WINDOWS_TASK_NAME.into(),
            exec_path,
            message: if enabled {
                format!("已启用 Windows 计划任务 {WINDOWS_TASK_NAME}")
            } else {
                format!("未注册 Windows 计划任务 {WINDOWS_TASK_NAME}")
            },
        };
    }

    #[cfg(target_os = "macos")]
    {
        let plist_path = target_override
            .map(Path::to_path_buf)
            .or_else(default_macos_plist_path);
        let (target, enabled) = match plist_path {
            Some(p) => (p.to_string_lossy().into_owned(), p.is_file()),
            None => (String::new(), false),
        };
        return AutostartStatus {
            os: "macos".into(),
            enabled,
            method: "launchd".into(),
            target: target.clone(),
            exec_path,
            message: if enabled {
                format!("已配置 macOS LaunchAgent: {target}")
            } else {
                "未配置 macOS LaunchAgent 开机自启".into()
            },
        };
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let service_path = target_override
            .map(Path::to_path_buf)
            .or_else(default_linux_service_path);
        let (target, enabled) = match service_path {
            Some(p) => (p.to_string_lossy().into_owned(), p.is_file()),
            None => (String::new(), false),
        };
        return AutostartStatus {
            os: "linux".into(),
            enabled,
            method: "systemd_user".into(),
            target: target.clone(),
            exec_path,
            message: if enabled {
                format!("已配置 Linux systemd 用户自启: {target}")
            } else {
                "未配置 Linux systemd 用户自启".into()
            },
        };
    }
}

#[cfg(target_os = "macos")]
fn install_macos_plist(
    exec_path: &Path,
    port: u16,
    pin: Option<&str>,
    dry_run: bool,
    target_override: Option<&Path>,
) -> Result<AutostartActionResult, String> {
    let plist_path = match target_override {
        Some(p) => p.to_path_buf(),
        None => default_macos_plist_path()
            .ok_or_else(|| "无法定位 HOME 目录以写入 LaunchAgent".to_string())?,
    };
    let plist_xml = build_launchd_plist(exec_path, port, pin);
    let target_str = plist_path.to_string_lossy().into_owned();

    if dry_run {
        return Ok(AutostartActionResult {
            ok: true,
            status: "dry_run".into(),
            os: "macos".into(),
            method: "launchd".into(),
            target: target_str.clone(),
            dry_run: true,
            enabled: plist_path.is_file(),
            command_or_content: plist_xml,
            message: format!("[Dry-Run] 将写入 macOS LaunchAgent: {target_str}"),
        });
    }

    if let Some(parent) = plist_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("创建目录 {} 失败: {e}", parent.display()))?;
    }
    fs::write(&plist_path, plist_xml.as_bytes())
        .map_err(|e| format!("写入 {} 失败: {e}", plist_path.display()))?;

    let mut launchctl_note = String::new();
    if target_override.is_none() {
        launchctl_note = run_macos_launchctl_load(&plist_path);
    }

    Ok(AutostartActionResult {
        ok: true,
        status: "installed".into(),
        os: "macos".into(),
        method: "launchd".into(),
        target: target_str.clone(),
        dry_run: false,
        enabled: true,
        command_or_content: plist_xml,
        message: if launchctl_note.is_empty() {
            format!("已写入 macOS LaunchAgent 开机自启: {target_str}")
        } else {
            format!("已写入 macOS LaunchAgent ({target_str})，{launchctl_note}")
        },
    })
}

#[cfg(target_os = "macos")]
fn current_uid() -> Option<String> {
    Command::new("id")
        .arg("-u")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
}

#[cfg(target_os = "macos")]
fn run_macos_launchctl_unload(plist_path: &Path) {
    let p_str = plist_path.to_string_lossy();
    if let Some(uid) = current_uid() {
        let domain = format!("gui/{uid}");
        let _ = Command::new("launchctl")
            .args(["bootout", &domain, &*p_str])
            .output();
    }
    let _ = Command::new("launchctl")
        .args(["unload", "-w", &*p_str])
        .output();
}

#[cfg(target_os = "macos")]
fn run_macos_launchctl_load(plist_path: &Path) -> String {
    let p_str = plist_path.to_string_lossy();
    if let Some(uid) = current_uid() {
        let domain = format!("gui/{uid}");
        let _ = Command::new("launchctl")
            .args(["bootout", &domain, &*p_str])
            .output();
        if let Ok(out) = Command::new("launchctl")
            .args(["bootstrap", &domain, &*p_str])
            .output()
        {
            if out.status.success() {
                return "launchctl bootstrap 已激活".into();
            }
        }
    }
    if let Ok(out) = Command::new("launchctl")
        .args(["load", "-w", &*p_str])
        .output()
    {
        if out.status.success() {
            return "launchctl load 已激活".into();
        }
    }
    "将在下次登录时由 launchd 自动拉起".into()
}

#[cfg(all(unix, not(target_os = "macos")))]
fn install_linux_systemd(
    exec_path: &Path,
    port: u16,
    pin: Option<&str>,
    dry_run: bool,
    target_override: Option<&Path>,
) -> Result<AutostartActionResult, String> {
    let service_path = match target_override {
        Some(p) => p.to_path_buf(),
        None => default_linux_service_path()
            .ok_or_else(|| "无法定位 ~/.config 目录以写入 systemd user unit".to_string())?,
    };
    let unit = build_systemd_unit(exec_path, port, pin);
    let target_str = service_path.to_string_lossy().into_owned();

    if dry_run {
        return Ok(AutostartActionResult {
            ok: true,
            status: "dry_run".into(),
            os: "linux".into(),
            method: "systemd_user".into(),
            target: target_str.clone(),
            dry_run: true,
            enabled: service_path.is_file(),
            command_or_content: unit,
            message: format!("[Dry-Run] 将写入 systemd 用户服务: {target_str}"),
        });
    }

    if let Some(parent) = service_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("创建目录 {} 失败: {e}", parent.display()))?;
    }
    fs::write(&service_path, unit.as_bytes())
        .map_err(|e| format!("写入 {} 失败: {e}", service_path.display()))?;

    let mut systemd_note = String::new();
    if target_override.is_none() {
        let _ = Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .output();
        match Command::new("systemctl")
            .args(["--user", "enable", "--now", LINUX_SERVICE_NAME])
            .output()
        {
            Ok(out) if out.status.success() => {
                systemd_note = "systemctl --user enable --now 已激活".into();
            }
            Ok(out) => {
                let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
                systemd_note = format!("文件已写入（systemctl 未能立即激活: {err}）");
            }
            Err(e) => {
                systemd_note = format!("文件已写入（无法调用 systemctl: {e}）");
            }
        }
    }

    Ok(AutostartActionResult {
        ok: true,
        status: "installed".into(),
        os: "linux".into(),
        method: "systemd_user".into(),
        target: target_str.clone(),
        dry_run: false,
        enabled: true,
        command_or_content: unit,
        message: if systemd_note.is_empty() {
            format!("已写入 systemd 用户自启服务: {target_str}")
        } else {
            format!("已写入 systemd 用户自启服务 ({target_str})，{systemd_note}")
        },
    })
}

#[cfg(target_os = "windows")]
fn install_windows_schtasks(
    exec_path: &Path,
    port: u16,
    pin: Option<&str>,
    system_level: bool,
    cmd_str: &str,
) -> Result<AutostartActionResult, String> {
    let xml_high = build_windows_task_xml(exec_path, port, pin, system_level, true);
    let tmp_xml = std::env::temp_dir().join(format!("deskcraft_task_{}.xml", std::process::id()));
    fs::write(&tmp_xml, xml_high.as_bytes())
        .map_err(|e| format!("写入临时任务 XML 失败: {e}"))?;

    let tmp_str = tmp_xml.to_string_lossy().into_owned();
    let res_high = Command::new("schtasks")
        .args(["/Create", "/TN", WINDOWS_TASK_NAME, "/XML", &tmp_str, "/F"])
        .output();

    if let Ok(out) = &res_high {
        if out.status.success() {
            let _ = fs::remove_file(&tmp_xml);
            return Ok(AutostartActionResult {
                ok: true,
                status: "installed".into(),
                os: "windows".into(),
                method: "schtasks".into(),
                target: WINDOWS_TASK_NAME.into(),
                dry_run: false,
                enabled: true,
                command_or_content: cmd_str.to_string(),
                message: format!(
                    "已注册 Windows 计划任务 {WINDOWS_TASK_NAME}（最高权限 + 崩溃自动重启）"
                ),
            });
        }
    }

    // Fallback to standard user logon privilege if elevation is unavailable
    let xml_low = build_windows_task_xml(exec_path, port, pin, false, false);
    let _ = fs::write(&tmp_xml, xml_low.as_bytes());
    let res_low = Command::new("schtasks")
        .args(["/Create", "/TN", WINDOWS_TASK_NAME, "/XML", &tmp_str, "/F"])
        .output();
    let _ = fs::remove_file(&tmp_xml);

    if let Ok(out) = res_low {
        if out.status.success() {
            return Ok(AutostartActionResult {
                ok: true,
                status: "installed".into(),
                os: "windows".into(),
                method: "schtasks".into(),
                target: WINDOWS_TASK_NAME.into(),
                dry_run: false,
                enabled: true,
                command_or_content: cmd_str.to_string(),
                message: format!(
                    "已注册 Windows 计划任务 {WINDOWS_TASK_NAME}（当前用户登录自启 + 崩溃自动重启）"
                ),
            });
        }
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
        return Err(format!("schtasks 注册失败: {stderr} {stdout}").trim().to_string());
    }

    Err("无法执行 schtasks 注册计划任务".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn test_autostart_plan_and_plist_generation() {
        let exe = Path::new("/opt/deskcraft/deskcraft-agent");

        // 1. Windows schtasks command & XML plan (ONLOGON + ONSTART + RestartOnFailure)
        let win_exe = Path::new(r"C:\Users\Alice\AppData\Local\DeskCraft\deskcraft-agent.exe");
        let win_cmd = build_windows_schtasks_command(win_exe, 17900, Some("654321"), false);
        assert!(win_cmd.contains("schtasks"));
        assert!(win_cmd.contains("DeskCraftAgent"));
        assert!(win_cmd.contains("ONLOGON"));
        assert!(win_cmd.contains("HIGHEST"));
        assert!(win_cmd.contains("--port 17900 --no-open --pin 654321"));

        let win_sys_cmd = build_windows_schtasks_command(win_exe, 17905, None, true);
        assert!(win_sys_cmd.contains("ONSTART"));
        assert!(win_sys_cmd.contains("--port 17905 --no-open"));
        assert!(!win_sys_cmd.contains("--pin"));

        let win_xml = build_windows_task_xml(win_exe, 17900, Some("654321"), false, true);
        assert!(win_xml.contains("<LogonTrigger>"));
        assert!(win_xml.contains("<RunLevel>HighestAvailable</RunLevel>"));
        assert!(win_xml.contains("<RestartOnFailure>"));
        assert!(win_xml.contains("<Arguments>--port 17900 --no-open --pin 654321</Arguments>"));

        let win_boot_xml = build_windows_task_xml(win_exe, 17900, None, true, true);
        assert!(win_boot_xml.contains("<BootTrigger>"));

        // 2. macOS LaunchAgent plist generation & isolated temp-dir lifecycle (never touches real ~/Library/LaunchAgents)
        let plist = build_launchd_plist(exe, 17900, Some("889900"));
        assert!(plist.contains("<string>io.github.mofinnear.deskcraft-agent</string>"));
        assert!(plist.contains("<string>/opt/deskcraft/deskcraft-agent</string>"));
        assert!(plist.contains("<string>--port</string>"));
        assert!(plist.contains("<string>17900</string>"));
        assert!(plist.contains("<string>--no-open</string>"));
        assert!(plist.contains("<string>--pin</string>"));
        assert!(plist.contains("<string>889900</string>"));
        assert!(plist.contains("<key>RunAtLoad</key>\n  <true/>"));
        assert!(plist.contains("<key>KeepAlive</key>\n  <dict>\n    <key>Crashed</key>\n    <true/>\n  </dict>"));

        // 3. Linux systemd unit generation
        let unit = build_systemd_unit(exe, 17900, Some("112233"));
        assert!(unit.contains("ExecStart=\"/opt/deskcraft/deskcraft-agent\" --port 17900 --no-open --pin 112233"));
        assert!(unit.contains("Restart=always"));
        assert!(unit.contains("RestartSec=5"));

        // 4. Isolated temp-dir install -> status -> uninstall check
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let temp_dir = std::env::temp_dir().join(format!("deskcraft_autostart_test_{unique}"));
        fs::create_dir_all(&temp_dir).unwrap();
        let target_file = temp_dir.join("io.github.mofinnear.deskcraft-agent.plist");

        let dry = install_autostart_with_options(17900, None, false, true, Some(&target_file), Some(exe)).unwrap();
        assert!(dry.ok);
        assert!(dry.dry_run);
        assert!(!target_file.exists());

        #[cfg(not(target_os = "windows"))]
        {
            let installed = install_autostart_with_options(17900, Some("777888"), false, false, Some(&target_file), Some(exe)).unwrap();
            assert!(installed.ok);
            assert!(installed.enabled);
            assert!(target_file.is_file());
            let written = fs::read_to_string(&target_file).unwrap();
            assert!(written.contains("777888"));

            let st = autostart_status_at(Some(&target_file));
            assert!(st.enabled);

            let uninstalled = uninstall_autostart_at(false, Some(&target_file)).unwrap();
            assert!(uninstalled.ok);
            assert!(!uninstalled.enabled);
            assert!(!target_file.exists());
        }

        let _ = fs::remove_dir_all(&temp_dir);
    }
}
