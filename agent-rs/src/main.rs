#![cfg_attr(all(target_os = "windows", not(test)), windows_subsystem = "windows")]

mod autostart;
mod clash_fix;
mod h264_enc;
mod mcp;
mod protocol;
mod trust;
#[cfg(target_os = "windows")]
mod win_gui;

use h264_enc::{fast_frame_fingerprint, DirtyGridTracker, H264SoftwareEncoder};

use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        ConnectInfo, State,
    },
    http::{header, HeaderMap, StatusCode},
    response::{Html, IntoResponse},
    routing::{get, post},
    Json, Router,
};
use clap::Parser;
use enigo::{Axis, Button, Coordinate, Direction, Enigo, Key, Keyboard, Mouse, Settings};
use futures_util::{SinkExt, StreamExt};
use image::{codecs::jpeg::JpegEncoder, imageops::FilterType, DynamicImage};
use protocol::{
    encode_video_packet, ControlEnvelope, DisplayDescriptor, StreamQualityConfig, FRAME_TYPE_H264_KEY,
    FRAME_TYPE_JPEG,
};
use rand::Rng;
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    io::{Read, Write},
    net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream},
    process::Command,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        mpsc as std_mpsc, Arc, Mutex,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{broadcast, RwLock};
use trust::TrustStore;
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
    #[arg(long, default_value = "720p")]
    resolution: String,

    /// Default target FPS: 15, 30, 60
    #[arg(long, default_value_t = 30)]
    fps: u32,

    /// Default max bandwidth in Mbps (1.0 - 30.0)
    #[arg(long, default_value_t = 3.0)]
    max_mbps: f64,

    /// Automatically open http://127.0.0.1:<port>/ in default browser when ready (default: true)
    #[arg(long, default_value_t = false, conflicts_with = "no_open")]
    open: bool,

    /// Do not automatically open the default browser on startup
    #[arg(long, default_value_t = false)]
    no_open: bool,

    /// Only open the existing DeskCraft Web UI in default browser and exit
    #[arg(long, default_value_t = false, conflicts_with = "no_open")]
    open_only: bool,

    /// Run zero-dependency stdio JSON-RPC 2.0 MCP Server for AI Agents
    #[arg(long, default_value_t = false)]
    mcp: bool,

    /// Auto-configure Clash Verge Rev direct bypass rules (Merge.yaml) and exit
    #[arg(long, default_value_t = false)]
    fix_clash: bool,

    /// Register OS autostart (Windows schtasks / macOS LaunchAgent / Linux systemd user) and exit
    #[arg(long, default_value_t = false, conflicts_with = "uninstall_autostart")]
    install_autostart: bool,

    /// Remove OS autostart registration and exit
    #[arg(long, default_value_t = false)]
    uninstall_autostart: bool,

    /// Preview --fix-clash / --install-autostart / --uninstall-autostart changes without writing files
    #[arg(long, default_value_t = false)]
    dry_run: bool,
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
    has_tun_proxy: bool,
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

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct EndpointItem {
    interface: String,
    ip: String,
    url: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct LocalHostInfo {
    version: String,
    host_name: String,
    os: String,
    pin: String,
    port: u16,
    active_clients: usize,
    has_tun_proxy: bool,
    clash_installed: bool,
    clash_configured: bool,
    detected_proxy: String,
    lan_addresses: Vec<EndpointItem>,
    tailscale_addresses: Vec<EndpointItem>,
    config: StreamQualityConfig,
}

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct FixClashRequest {
    #[serde(default)]
    dry_run: bool,
}

#[derive(Debug, Clone, Serialize)]
struct PinRefreshResponse {
    pin: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RevokeTrustedRequest {
    device_id: String,
}

type FocusCallback = Arc<dyn Fn() -> bool + Send + Sync>;

type AuthGuardMap = Mutex<HashMap<IpAddr, (u32, Option<Instant>)>>;
const MAX_AUTH_GUARD_ENTRIES: usize = 1024;
const AUTH_MAX_FAILURES: u32 = 5;
const AUTH_LOCKOUT_DURATION: Duration = Duration::from_secs(30);

fn auth_lockout_remaining(guard: &AuthGuardMap, ip: IpAddr, now: Instant) -> Option<Duration> {
    let map = guard.lock().unwrap_or_else(|e| e.into_inner());
    map.get(&ip)
        .and_then(|(_, until)| until.and_then(|u| u.checked_duration_since(now)))
}

fn record_auth_success(guard: &AuthGuardMap, ip: IpAddr) {
    let mut map = guard.lock().unwrap_or_else(|e| e.into_inner());
    map.remove(&ip);
}

fn record_auth_failure(guard: &AuthGuardMap, ip: IpAddr, now: Instant) {
    let mut map = guard.lock().unwrap_or_else(|e| e.into_inner());
    if map.len() >= MAX_AUTH_GUARD_ENTRIES && !map.contains_key(&ip) {
        map.retain(|_, (_, until)| matches!(until, Some(u) if *u > now));
        if map.len() >= MAX_AUTH_GUARD_ENTRIES {
            map.clear();
        }
    }
    let entry = map.entry(ip).or_insert((0, None));
    if matches!(entry.1, Some(u) if u <= now) {
        *entry = (0, None);
    }
    entry.0 += 1;
    if entry.0 >= AUTH_MAX_FAILURES {
        entry.1 = Some(now + AUTH_LOCKOUT_DURATION);
        entry.0 = 0;
    }
}

struct SharedState {
    pin: RwLock<String>,
    port: u16,
    host_name: String,
    config: RwLock<StreamQualityConfig>,
    displays: RwLock<Vec<DisplayDescriptor>>,
    monitor_rects: RwLock<Vec<CachedMonitorRect>>,
    video_tx: broadcast::Sender<Arc<Vec<u8>>>,
    ctrl_tx: broadcast::Sender<String>,
    revoke_tx: broadcast::Sender<String>,
    input_tx: std_mpsc::Sender<InputCommand>,
    clip_tx: std_mpsc::SyncSender<ClipboardCommand>,
    active_clients: AtomicUsize,
    force_keyframe: AtomicBool,
    last_keyframe: RwLock<Option<Arc<Vec<u8>>>>,
    clipboard_sync_enabled: AtomicBool,
    auth_guard: AuthGuardMap,
    last_clipboard_norm: Mutex<String>,
    focus_callback: Mutex<Option<FocusCallback>>,
    trust_store: TrustStore,
}

impl SharedState {
    #[cfg(target_os = "windows")]
    fn set_focus_callback(&self, cb: FocusCallback) {
        *self.focus_callback.lock().unwrap_or_else(|e| e.into_inner()) = Some(cb);
    }

    fn trigger_focus(&self) -> bool {
        let cb = self
            .focus_callback
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        match cb {
            Some(f) => f(),
            None => false,
        }
    }
}

#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
fn should_attach_parent_console<'a, I>(args: I) -> bool
where
    I: IntoIterator<Item = &'a str>,
{
    let mut has_mcp = false;
    let mut has_cli_action = false;
    for arg in args {
        match arg {
            "--mcp" => has_mcp = true,
            "--fix-clash"
            | "--install-autostart"
            | "--uninstall-autostart"
            | "--open-only"
            | "--version"
            | "-V"
            | "--help"
            | "-h" => has_cli_action = true,
            _ => {}
        }
    }
    has_cli_action && !has_mcp
}

#[cfg(target_os = "windows")]
fn attach_parent_console_if_cli() {
    let raw_args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|s| s.to_string_lossy().into_owned())
        .collect();
    if should_attach_parent_console(raw_args.iter().map(|s| s.as_str())) {
        const ATTACH_PARENT_PROCESS: u32 = 0xFFFF_FFFF;
        #[link(name = "kernel32")]
        extern "system" {
            fn AttachConsole(dw_process_id: u32) -> i32;
        }
        unsafe {
            let _ = AttachConsole(ATTACH_PARENT_PROCESS);
        }
    }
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
    // 192.168.56.0/24 (VirtualBox Host-Only)
    (oct[0] == 198 && (oct[1] == 18 || oct[1] == 19))
        || (oct[0] == 192 && oct[1] == 168 && oct[2] == 56)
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
        "wsl", "hyper-v", "vethernet", "vmware", "vmnet", "virtualbox", "vbox", "virtual",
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
    let mut has_tun_proxy = false;

    for (name, ip) in entries {
        let oct = ip.octets();
        let lower = name.to_ascii_lowercase();
        if (oct[0] == 198 && (oct[1] == 18 || oct[1] == 19))
            || lower.contains("meta")
            || lower.contains("clash")
            || lower.contains("mihomo")
        {
            has_tun_proxy = true;
        }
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
    DetectedAddresses { lan, tailscale, has_tun_proxy }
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

fn constant_time_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.is_empty() || ab.len() != bb.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn format_host_url(ip: IpAddr, port: u16) -> String {
    match ip {
        IpAddr::V4(v4) => format!("http://{v4}:{port}/"),
        IpAddr::V6(v6) => format!("http://[{v6}]:{port}/"),
    }
}

/// Probes http://<probe_ip>:<port>/health with a bounded 16 KiB read to check if DeskCraft is already running.
fn probe_existing_deskcraft(probe_ip: IpAddr, port: u16) -> Option<HealthResponse> {
    let addr = SocketAddr::new(probe_ip, port);
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(500)).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(600)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(600)));
    let host_hdr = match probe_ip {
        IpAddr::V4(v4) => format!("{v4}:{port}"),
        IpAddr::V6(v6) => format!("[{v6}]:{port}"),
    };
    let req = format!("GET /health HTTP/1.1\r\nHost: {host_hdr}\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut raw = Vec::with_capacity(1024);
    let _ = stream.take(16 * 1024).read_to_end(&mut raw);
    let text = String::from_utf8_lossy(&raw);
    let (hdr, body) = text.split_once("\r\n\r\n")?;
    if !hdr.starts_with("HTTP/1.1 200") && !hdr.starts_with("HTTP/1.0 200") {
        return None;
    }
    let parsed: HealthResponse = serde_json::from_str(body.trim()).ok()?;
    if parsed.app == "deskcraft-agent" {
        Some(parsed)
    } else {
        None
    }
}

fn post_local_focus(probe_ip: IpAddr, port: u16) -> Option<bool> {
    let addr = SocketAddr::new(probe_ip, port);
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(500)).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(600)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(600)));
    let host_hdr = match probe_ip {
        IpAddr::V4(v4) => format!("{v4}:{port}"),
        IpAddr::V6(v6) => format!("[{v6}]:{port}"),
    };
    let req = format!(
        "POST /api/local-focus HTTP/1.1\r\nHost: {host_hdr}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).ok()?;
    let mut raw = Vec::with_capacity(1024);
    let _ = stream.take(8 * 1024).read_to_end(&mut raw);
    let text = String::from_utf8_lossy(&raw);
    let (hdr, body) = text.split_once("\r\n\r\n")?;
    if !hdr.starts_with("HTTP/1.1 200") && !hdr.starts_with("HTTP/1.0 200") {
        return None;
    }
    let val: serde_json::Value = serde_json::from_str(body.trim()).ok()?;
    Some(val.get("focused").and_then(|v| v.as_bool()).unwrap_or(false))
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
/// Uses an unbounded channel so release/keyUp/disconnect events are NEVER dropped.
fn spawn_input_worker() -> std_mpsc::Sender<InputCommand> {
    let (tx, rx) = std_mpsc::channel::<InputCommand>();
    std::thread::Builder::new()
        .name("deskcraft-input".into())
        .spawn(move || {
            let mut enigo = Enigo::new(&Settings::default()).ok();
            let mut held_buttons: [bool; 3] = [false; 3];
            let mut held_mods: [bool; 4] = [false; 4]; // [shift, ctrl, alt, meta]
            let mod_keys = [Key::Shift, Key::Control, Key::Alt, Key::Meta];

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
                        for idx in 0..4 {
                            if held_mods[idx] {
                                let _ = e.key(mod_keys[idx], Direction::Release);
                                held_mods[idx] = false;
                            }
                        }
                    }
                    InputCommand::Event { env, bounds } => match env.msg_type.as_str() {
                        "input_mouse" => {
                            let nx = env.x.unwrap_or(0.5).clamp(0.0, 1.0);
                            let ny = env.y.unwrap_or(0.5).clamp(0.0, 1.0);
                            let max_x = bounds.x + (bounds.width.saturating_sub(1) as i32);
                            let max_y = bounds.y + (bounds.height.saturating_sub(1) as i32);
                            let px = (bounds.x + (nx * bounds.width as f64) as i32).clamp(bounds.x, max_x);
                            let py = (bounds.y + (ny * bounds.height as f64) as i32).clamp(bounds.y, max_y);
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
                            let is_down = env.is_down.unwrap_or(true);
                            let dir = if is_down { Direction::Press } else { Direction::Release };
                            let shift = env.shift.unwrap_or(false);
                            let ctrl = env.ctrl.unwrap_or(false);
                            let alt = env.alt.unwrap_or(false);
                            let meta = env.meta.unwrap_or(false);

                            let is_standalone_mod = matches!(
                                env.code.as_deref(),
                                Some("ShiftLeft" | "ShiftRight" | "ControlLeft" | "ControlRight" | "AltLeft" | "AltRight" | "MetaLeft" | "MetaRight")
                            );
                            if !is_standalone_mod {
                                let desired = [shift, ctrl, alt, meta];
                                for idx in 0..4 {
                                    if desired[idx] != held_mods[idx] {
                                        let _ = e.key(mod_keys[idx], if desired[idx] { Direction::Press } else { Direction::Release });
                                        held_mods[idx] = desired[idx];
                                    }
                                }
                            } else {
                                match env.code.as_deref() {
                                    Some("ShiftLeft" | "ShiftRight") => held_mods[0] = is_down,
                                    Some("ControlLeft" | "ControlRight") => held_mods[1] = is_down,
                                    Some("AltLeft" | "AltRight") => held_mods[2] = is_down,
                                    Some("MetaLeft" | "MetaRight") => held_mods[3] = is_down,
                                    _ => {}
                                }
                            }

                            let has_combo_mod = ctrl || alt || meta;
                            if let Some(k) = map_key(env.key.as_deref(), env.code.as_deref(), env.key_code, shift, has_combo_mod) {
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

fn map_key(key: Option<&str>, code: Option<&str>, mac_vk: Option<i32>, shift: bool, has_combo_mod: bool) -> Option<Key> {
    if let Some(c) = code {
        if let Some(k) = map_w3c_code(c, shift, has_combo_mod) {
            return Some(k);
        }
    }
    if let Some(vk) = mac_vk {
        if let Some(k) = map_macos_vk(vk, shift, has_combo_mod) {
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

fn map_w3c_code(code: &str, shift: bool, has_combo_mod: bool) -> Option<Key> {
    if let Some(rest) = code.strip_prefix("Key") {
        if let Some(ch) = rest.chars().next() {
            #[cfg(target_os = "windows")]
            if has_combo_mod {
                let upper = ch.to_ascii_uppercase() as u32;
                if (0x41..=0x5A).contains(&upper) {
                    return Some(Key::Other(upper));
                }
            }
            let _ = has_combo_mod;
            let out = if shift { ch.to_ascii_uppercase() } else { ch.to_ascii_lowercase() };
            return Some(Key::Unicode(out));
        }
    }
    if let Some(rest) = code.strip_prefix("Digit") {
        if let Some(ch) = rest.chars().next() {
            #[cfg(target_os = "windows")]
            if has_combo_mod {
                let vk = ch as u32;
                if (0x30..=0x39).contains(&vk) {
                    return Some(Key::Other(vk));
                }
            }
            let shifted = match ch {
                '1' => '!', '2' => '@', '3' => '#', '4' => '$', '5' => '%',
                '6' => '^', '7' => '&', '8' => '*', '9' => '(', '0' => ')',
                _ => ch,
            };
            return Some(Key::Unicode(if shift { shifted } else { ch }));
        }
    }
    if let Some(rest) = code.strip_prefix("Numpad") {
        if rest.len() == 1 {
            if let Some(ch) = rest.chars().next() {
                if ch.is_ascii_digit() {
                    return Some(Key::Unicode(ch));
                }
            }
        }
        match rest {
            "Enter" => return Some(Key::Return),
            "Add" => return Some(Key::Unicode('+')),
            "Subtract" => return Some(Key::Unicode('-')),
            "Multiply" => return Some(Key::Unicode('*')),
            "Divide" => return Some(Key::Unicode('/')),
            "Decimal" => return Some(Key::Unicode('.')),
            _ => {}
        }
    }
    match code {
        "Enter" => Some(Key::Return),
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
        "Minus" => Some(Key::Unicode(if shift { '_' } else { '-' })),
        "Equal" => Some(Key::Unicode(if shift { '+' } else { '=' })),
        "BracketLeft" => Some(Key::Unicode(if shift { '{' } else { '[' })),
        "BracketRight" => Some(Key::Unicode(if shift { '}' } else { ']' })),
        "Backslash" => Some(Key::Unicode(if shift { '|' } else { '\\' })),
        "Semicolon" => Some(Key::Unicode(if shift { ':' } else { ';' })),
        "Quote" => Some(Key::Unicode(if shift { '"' } else { '\'' })),
        "Comma" => Some(Key::Unicode(if shift { '<' } else { ',' })),
        "Period" => Some(Key::Unicode(if shift { '>' } else { '.' })),
        "Slash" => Some(Key::Unicode(if shift { '?' } else { '/' })),
        "Backquote" => Some(Key::Unicode(if shift { '~' } else { '`' })),
        _ => None,
    }
}

fn map_macos_vk(vk: i32, shift: bool, has_combo_mod: bool) -> Option<Key> {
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
    map_w3c_code(code, shift, has_combo_mod)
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

fn is_safe_local_request(addr: SocketAddr, headers: &HeaderMap, expected_port: u16) -> bool {
    if !addr.ip().is_loopback() {
        return false;
    }
    let Some(origin_val) = headers.get(header::ORIGIN) else {
        return true;
    };
    let Ok(origin) = origin_val.to_str() else {
        return false;
    };
    let origin = origin.trim();
    let (rest, default_port) = if let Some(r) = origin.strip_prefix("http://") {
        (r, 80u16)
    } else if let Some(r) = origin.strip_prefix("https://") {
        (r, 443u16)
    } else {
        return false;
    };
    let rest = rest.trim_end_matches('/');
    if rest.is_empty()
        || rest.contains('/')
        || rest.contains('?')
        || rest.contains('#')
        || rest.contains('@')
    {
        return false;
    }
    let (host, port_opt) = if rest.starts_with('[') {
        let Some(end_bracket) = rest.find(']') else {
            return false;
        };
        let after = &rest[end_bracket + 1..];
        let port_opt = if !after.is_empty() {
            let Some(port_str) = after.strip_prefix(':') else {
                return false;
            };
            if port_str.is_empty() || !port_str.bytes().all(|b| b.is_ascii_digit()) {
                return false;
            }
            let Ok(parsed) = port_str.parse::<u16>() else {
                return false;
            };
            Some(parsed)
        } else {
            None
        };
        (&rest[..=end_bracket], port_opt)
    } else {
        match rest.split_once(':') {
            Some((h, port_str)) => {
                if port_str.is_empty() || !port_str.bytes().all(|b| b.is_ascii_digit()) {
                    return false;
                }
                let Ok(parsed) = port_str.parse::<u16>() else {
                    return false;
                };
                (h, Some(parsed))
            }
            None => (rest, None),
        }
    };
    let is_local_host =
        host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1" || host == "[::1]";
    is_local_host && port_opt.unwrap_or(default_port) == expected_port
}

async fn local_info_handler(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    State(state): State<Arc<SharedState>>,
) -> impl IntoResponse {
    if !is_safe_local_request(addr, &headers, state.port) {
        return (StatusCode::FORBIDDEN, "Localhost only").into_response();
    }
    let detected = detect_addresses();
    let lan_addresses = detected
        .lan
        .into_iter()
        .map(|c| EndpointItem {
            interface: c.interface,
            ip: c.ip.to_string(),
            url: format!("http://{}:{}/", c.ip, state.port),
        })
        .collect();
    let tailscale_addresses = detected
        .tailscale
        .into_iter()
        .map(|c| EndpointItem {
            interface: c.interface,
            ip: c.ip.to_string(),
            url: format!("http://{}:{}/", c.ip, state.port),
        })
        .collect();
    let clash_diag = clash_fix::diagnose_clash();
    let info = LocalHostInfo {
        version: AGENT_VERSION.into(),
        host_name: state.host_name.clone(),
        os: std::env::consts::OS.into(),
        pin: state.pin.read().await.clone(),
        port: state.port,
        active_clients: state.active_clients.load(Ordering::Relaxed),
        has_tun_proxy: detected.has_tun_proxy,
        clash_installed: clash_diag.installed,
        clash_configured: clash_diag.already_configured,
        detected_proxy: clash_diag.detected_proxy,
        lan_addresses,
        tailscale_addresses,
        config: state.config.read().await.clone(),
    };
    Json(info).into_response()
}

async fn local_fix_clash_handler(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    State(state): State<Arc<SharedState>>,
    body: axum::body::Bytes,
) -> impl IntoResponse {
    if !is_safe_local_request(addr, &headers, state.port) {
        return (StatusCode::FORBIDDEN, "Localhost only").into_response();
    }
    let dry_run = if body.is_empty() {
        false
    } else {
        serde_json::from_slice::<FixClashRequest>(&body)
            .map(|r| r.dry_run)
            .unwrap_or(false)
    };
    match clash_fix::apply_clash_bypass(None, dry_run) {
        Ok(res) => Json(res).into_response(),
        Err(err) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(serde_json::json!({ "ok": false, "message": err })),
        )
            .into_response(),
    }
}

async fn local_focus_handler(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    State(state): State<Arc<SharedState>>,
) -> impl IntoResponse {
    if !is_safe_local_request(addr, &headers, state.port) {
        return (StatusCode::FORBIDDEN, "Localhost only").into_response();
    }
    let focused = state.trigger_focus();
    Json(serde_json::json!({ "ok": focused, "focused": focused })).into_response()
}

async fn local_pin_refresh_handler(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    State(state): State<Arc<SharedState>>,
) -> impl IntoResponse {
    if !is_safe_local_request(addr, &headers, state.port) {
        return (StatusCode::FORBIDDEN, "Localhost only").into_response();
    }
    let new_pin = format!("{:06}", rand::thread_rng().gen_range(100_000..=999_999));
    *state.pin.write().await = new_pin.clone();
    Json(PinRefreshResponse { pin: new_pin }).into_response()
}

async fn local_trusted_handler(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    State(state): State<Arc<SharedState>>,
) -> impl IntoResponse {
    if !is_safe_local_request(addr, &headers, state.port) {
        return (StatusCode::FORBIDDEN, "Localhost only").into_response();
    }
    Json(state.trust_store.list()).into_response()
}

async fn local_trusted_revoke_handler(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    State(state): State<Arc<SharedState>>,
    Json(req): Json<RevokeTrustedRequest>,
) -> impl IntoResponse {
    if !is_safe_local_request(addr, &headers, state.port) {
        return (StatusCode::FORBIDDEN, "Localhost only").into_response();
    }
    let revoked = state.trust_store.revoke(&req.device_id);
    if revoked {
        let _ = state.revoke_tx.send(req.device_id.trim().to_string());
    }
    Json(serde_json::json!({
        "ok": true,
        "revoked": revoked,
        "deviceId": req.device_id,
    }))
    .into_response()
}

async fn local_config_handler(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    State(state): State<Arc<SharedState>>,
    Json(mut cfg): Json<StreamQualityConfig>,
) -> impl IntoResponse {
    if !is_safe_local_request(addr, &headers, state.port) {
        return (StatusCode::FORBIDDEN, "Localhost only").into_response();
    }
    if cfg.codec != "jpeg" {
        cfg.codec = "h264".into();
    }
    cfg.fps = cfg.fps.clamp(5, 60);
    cfg.max_bitrate_mbps = cfg.max_bitrate_mbps.clamp(0.5, 30.0);
    let disp_count = state.monitor_rects.read().await.len().max(1);
    cfg.display_index = cfg.display_index.min(disp_count - 1);
    state.clipboard_sync_enabled.store(cfg.clipboard_sync, Ordering::Relaxed);
    state.force_keyframe.store(true, Ordering::Relaxed);
    *state.config.write().await = cfg.clone();
    let sync = ControlEnvelope {
        msg_type: "stream_config".into(),
        config: Some(cfg.clone()),
        ..Default::default()
    };
    if let Ok(j) = serde_json::to_string(&sync) {
        let _ = state.ctrl_tx.send(j);
    }
    Json(cfg).into_response()
}

async fn ws_handler(
    ws: WebSocketUpgrade,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<Arc<SharedState>>,
) -> axum::response::Response {
    ws.max_message_size(2 * 1024 * 1024)
        .max_frame_size(2 * 1024 * 1024)
        .on_upgrade(move |socket| handle_socket(socket, state, addr.ip()))
}

async fn handle_socket(socket: WebSocket, state: Arc<SharedState>, client_ip: IpAddr) {
    let (mut sender, mut receiver) = socket.split();
    let mut authed = false;
    let mut paired_device_id: Option<String> = None;
    let mut video_rx = state.video_tx.subscribe();
    let mut ctrl_rx = state.ctrl_tx.subscribe();
    let mut revoke_rx = state.revoke_tx.subscribe();

    loop {
        tokio::select! {
            biased;
            incoming = receiver.next() => {
                let Some(Ok(msg)) = incoming else { break; };
                if let Message::Text(txt) = msg {
                    let Ok(env) = serde_json::from_str::<ControlEnvelope>(&txt) else { continue; };
                    match env.msg_type.as_str() {
                        "auth" => {
                            if authed {
                                continue;
                            }
                            let device_id = env.device_id.as_deref().map(str::trim).unwrap_or("").to_string();
                            let supplied_token = env.trust_token.as_deref().map(str::trim).unwrap_or("").to_string();
                            let client_name = env
                                .client_name
                                .as_deref()
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .unwrap_or("Client")
                                .to_string();

                            // 1) Priority trusted-device passwordless verification (skips PIN & failure counter)
                            if !device_id.is_empty()
                                && !supplied_token.is_empty()
                                && state.trust_store.verify(&device_id, &supplied_token)
                            {
                                authed = true;
                                paired_device_id = Some(device_id.clone());
                                state.active_clients.fetch_add(1, Ordering::Relaxed);
                                let cfg = state.config.read().await.clone();
                                let displays = state.displays.read().await.clone();
                                let reply = ControlEnvelope {
                                    msg_type: "auth_ok".into(),
                                    host_name: Some(state.host_name.clone()),
                                    ok: Some(true),
                                    trusted_paired: Some(true),
                                    config: Some(cfg.clone()),
                                    displays: Some(displays),
                                    ..Default::default()
                                };
                                if let Ok(j) = serde_json::to_string(&reply) {
                                    if !matches!(
                                        tokio::time::timeout(Duration::from_secs(10), sender.send(Message::Text(j))).await,
                                        Ok(Ok(()))
                                    ) {
                                        break;
                                    }
                                }
                                state.force_keyframe.store(true, Ordering::Relaxed);
                                if let Some(cached_kf) = state.last_keyframe.read().await.clone() {
                                    if !matches!(
                                        tokio::time::timeout(
                                            Duration::from_secs(10),
                                            sender.send(Message::Binary((*cached_kf).clone())),
                                        )
                                        .await,
                                        Ok(Ok(()))
                                    ) {
                                        break;
                                    }
                                }
                                continue;
                            }

                            if let Some(rem) = auth_lockout_remaining(&state.auth_guard, client_ip, Instant::now()) {
                                let reply = ControlEnvelope {
                                    msg_type: "auth_fail".into(),
                                    ok: Some(false),
                                    message: Some(format!("失败次数过多，请 {} 秒后再试", rem.as_secs().max(1))),
                                    ..Default::default()
                                };
                                if let Ok(j) = serde_json::to_string(&reply) {
                                    let _ = sender.send(Message::Text(j)).await;
                                }
                                break;
                            }
                            let pin = env.pin.unwrap_or_default();
                            let pin_trimmed = pin.trim();
                            let expected_pin = state.pin.read().await.clone();
                            if constant_time_eq(pin_trimmed, &expected_pin) {
                                record_auth_success(&state.auth_guard, client_ip);
                                authed = true;
                                if !device_id.is_empty() {
                                    paired_device_id = Some(device_id.clone());
                                }
                                state.active_clients.fetch_add(1, Ordering::Relaxed);
                                let mut issued_token: Option<String> = None;
                                let mut trusted_paired: Option<bool> = None;
                                if env.trust_device.unwrap_or(true) && !device_id.is_empty() {
                                    if let Ok(tok) = state.trust_store.pair(&device_id, &client_name) {
                                        issued_token = Some(tok);
                                        trusted_paired = Some(true);
                                    }
                                }
                                let cfg = state.config.read().await.clone();
                                let displays = state.displays.read().await.clone();
                                let reply = ControlEnvelope {
                                    msg_type: "auth_ok".into(),
                                    host_name: Some(state.host_name.clone()),
                                    ok: Some(true),
                                    trust_token: issued_token,
                                    trusted_paired,
                                    config: Some(cfg.clone()),
                                    displays: Some(displays),
                                    ..Default::default()
                                };
                                if let Ok(j) = serde_json::to_string(&reply) {
                                    if !matches!(
                                        tokio::time::timeout(Duration::from_secs(10), sender.send(Message::Text(j))).await,
                                        Ok(Ok(()))
                                    ) {
                                        break;
                                    }
                                }
                                state.force_keyframe.store(true, Ordering::Relaxed);
                                if let Some(cached_kf) = state.last_keyframe.read().await.clone() {
                                    if !matches!(
                                        tokio::time::timeout(
                                            Duration::from_secs(10),
                                            sender.send(Message::Binary((*cached_kf).clone())),
                                        )
                                        .await,
                                        Ok(Ok(()))
                                    ) {
                                        break;
                                    }
                                }
                            } else {
                                record_auth_failure(&state.auth_guard, client_ip, Instant::now());
                                let fail_msg = if !supplied_token.is_empty() && pin_trimmed.is_empty() {
                                    "对方已取消信任，请重新粘贴连接口令"
                                } else {
                                    "访问码不正确，请核对主机 PIN"
                                };
                                let reply = ControlEnvelope {
                                    msg_type: "auth_fail".into(),
                                    ok: Some(false),
                                    message: Some(fail_msg.into()),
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
                                if cfg.codec != "jpeg" {
                                    cfg.codec = "h264".into();
                                }
                                cfg.fps = cfg.fps.clamp(5, 60);
                                cfg.max_bitrate_mbps = cfg.max_bitrate_mbps.clamp(0.5, 30.0);
                                let disp_count = state.monitor_rects.read().await.len().max(1);
                                cfg.display_index = cfg.display_index.min(disp_count - 1);
                                state.clipboard_sync_enabled.store(cfg.clipboard_sync, Ordering::Relaxed);
                                state.force_keyframe.store(true, Ordering::Relaxed);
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
                                let enabled = state.clipboard_sync_enabled.load(Ordering::Relaxed);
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
                            let _ = state.input_tx.send(InputCommand::Event { env, bounds });
                        }
                        "request_keyframe" if authed => {
                            state.force_keyframe.store(true, Ordering::Relaxed);
                        }
                        "ping" if authed => {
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
                        match tokio::time::timeout(Duration::from_secs(10), sender.send(Message::Binary((*frame).clone()))).await {
                            Ok(Ok(())) => {}
                            _ => break,
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        state.force_keyframe.store(true, Ordering::Relaxed);
                        continue;
                    }
                    Err(_) => break,
                }
            }
            ctrl = ctrl_rx.recv(), if authed => {
                if let Ok(txt) = ctrl {
                    if tokio::time::timeout(Duration::from_secs(10), sender.send(Message::Text(txt))).await.is_err() {
                        break;
                    }
                }
            }
            revoked_id = revoke_rx.recv(), if authed => {
                match revoked_id {
                    Ok(did) if paired_device_id.as_deref() == Some(did.as_str()) => {
                        let reply = ControlEnvelope {
                            msg_type: "auth_fail".into(),
                            ok: Some(false),
                            message: Some("该设备已被主机取消信任".into()),
                            ..Default::default()
                        };
                        if let Ok(j) = serde_json::to_string(&reply) {
                            let _ = tokio::time::timeout(
                                Duration::from_secs(2),
                                sender.send(Message::Text(j)),
                            )
                            .await;
                        }
                        let _ = tokio::time::timeout(
                            Duration::from_millis(500),
                            sender.send(Message::Close(None)),
                        )
                        .await;
                        break;
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                    _ => {}
                }
            }
        }
    }

    if authed {
        let _ = state.input_tx.send(InputCommand::ReleaseAllButtons);
        state.active_clients.fetch_sub(1, Ordering::Relaxed);
    }
}

fn main() {
    #[cfg(target_os = "windows")]
    attach_parent_console_if_cli();

    let args = Args::parse();

    if args.mcp {
        mcp::run_mcp_stdio();
        return;
    }

    if args.fix_clash {
        match clash_fix::apply_clash_bypass(None, args.dry_run) {
            Ok(res) => {
                println!("[DeskCraft ClashFix] {}", res.message);
                return;
            }
            Err(err) => {
                eprintln!("[DeskCraft ClashFix ERROR] {err}");
                std::process::exit(1);
            }
        }
    }

    if args.install_autostart {
        match autostart::install_autostart(args.port, args.pin.as_deref(), args.dry_run) {
            Ok(res) => {
                println!("[DeskCraft Autostart] {}", res.message);
                if args.dry_run && !res.command_or_content.is_empty() {
                    println!("{}", res.command_or_content);
                }
                return;
            }
            Err(err) => {
                eprintln!("[DeskCraft Autostart ERROR] {err}");
                std::process::exit(1);
            }
        }
    }

    if args.uninstall_autostart {
        match autostart::uninstall_autostart(args.dry_run) {
            Ok(res) => {
                println!("[DeskCraft Autostart] {}", res.message);
                return;
            }
            Err(err) => {
                eprintln!("[DeskCraft Autostart ERROR] {err}");
                std::process::exit(1);
            }
        }
    }

    let bind_ip = match resolve_bind_ip(&args.bind, args.interface.as_deref()) {
        Ok(ip) => ip,
        Err(msg) => {
            eprintln!("[DeskCraft ERROR] {msg}");
            std::process::exit(2);
        }
    };
    let probe_ip = if bind_ip.is_unspecified() {
        IpAddr::V4(Ipv4Addr::LOCALHOST)
    } else {
        bind_ip
    };
    let local_url = format_host_url(probe_ip, args.port);

    // Skip auto-open on headless Linux (no DISPLAY & no WAYLAND_DISPLAY) unless --open was explicitly passed
    let is_headless_linux = cfg!(all(unix, not(target_os = "macos")))
        && std::env::var("DISPLAY").unwrap_or_default().is_empty()
        && std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty();
    let should_open_browser = !args.no_open && (!is_headless_linux || args.open);

    // --open-only: verify existing DeskCraft instance and focus window / open browser
    if args.open_only {
        if let Some(existing) = probe_existing_deskcraft(probe_ip, args.port) {
            if post_local_focus(probe_ip, args.port) == Some(true) {
                println!(
                    "[DeskCraft] 已唤醒已有 DeskCraft v{} 桌面窗口 (PID {})。",
                    existing.version, existing.pid
                );
            } else {
                println!(
                    "[DeskCraft] 正在打开已有 DeskCraft v{} 控制页 (PID {}): {}",
                    existing.version, existing.pid, local_url
                );
                let _ = open_in_browser(&local_url);
            }
            return;
        }
        eprintln!("[DeskCraft ERROR] 未检测到运行中的 DeskCraft 实例 ({local_url})");
        std::process::exit(1);
    }

    let pin = match args.pin {
        Some(p) => {
            let trimmed = p.trim().to_string();
            if trimmed.is_empty() {
                eprintln!("[DeskCraft ERROR] --pin 不能为空");
                std::process::exit(2);
            }
            trimmed
        }
        None => format!("{:06}", rand::thread_rng().gen_range(100_000..=999_999)),
    };

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("create tokio runtime");

    let bind_addr = SocketAddr::new(bind_ip, args.port);

    // Step 1: Bind port FIRST before printing Ready banner or spawning workers!
    let listener = match rt.block_on(tokio::net::TcpListener::bind(bind_addr)) {
        Ok(l) => l,
        Err(err) => {
            if err.kind() == std::io::ErrorKind::AddrInUse {
                if let Some(existing) = probe_existing_deskcraft(probe_ip, args.port) {
                    println!(
                        "[DeskCraft] 检测到已有 DeskCraft v{} 实例正在监听端口 {} (PID {}, 主机: {})。",
                        existing.version, existing.port, existing.pid, existing.host_name
                    );
                    if should_open_browser {
                        if post_local_focus(probe_ip, args.port) == Some(true) {
                            println!("[DeskCraft] 已将运行中的 DeskCraft 窗口唤回前台。");
                        } else {
                            println!("[DeskCraft] 已直接为您打开控制页: {local_url}");
                            let _ = open_in_browser(&local_url);
                        }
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

    let host_name = std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| format!("DeskCraft-{}", std::env::consts::OS));

    let init_cfg = StreamQualityConfig {
        resolution: args.resolution,
        fps: args.fps.clamp(5, 60),
        max_bitrate_mbps: args.max_mbps.clamp(0.5, 30.0),
        codec: "h264".into(),
        jpeg_quality: 0.72,
        clipboard_sync: true,
        display_index: 0,
    };

    let (video_tx, _) = broadcast::channel::<Arc<Vec<u8>>>(4);
    let (ctrl_tx, _) = broadcast::channel::<String>(32);
    let (revoke_tx, _) = broadcast::channel::<String>(32);
    let input_tx = spawn_input_worker();
    let (clip_tx, clip_rx) = std_mpsc::sync_channel::<ClipboardCommand>(32);

    let state = Arc::new(SharedState {
        pin: RwLock::new(pin.clone()),
        port: args.port,
        host_name: host_name.clone(),
        config: RwLock::new(init_cfg),
        displays: RwLock::new(Vec::new()),
        monitor_rects: RwLock::new(vec![CachedMonitorRect { x: 0, y: 0, width: 1920, height: 1080 }]),
        video_tx,
        ctrl_tx,
        revoke_tx,
        input_tx,
        clip_tx,
        active_clients: AtomicUsize::new(0),
        force_keyframe: AtomicBool::new(true),
        last_keyframe: RwLock::new(None),
        clipboard_sync_enabled: AtomicBool::new(true),
        auth_guard: Mutex::new(HashMap::new()),
        last_clipboard_norm: Mutex::new(String::new()),
        focus_callback: Mutex::new(None),
        trust_store: TrustStore::load_default(),
    });

    // Spawn HTTP + WebSocket server immediately on the already-bound listener!
    let app = Router::new()
        .route("/", get(index_handler))
        .route("/health", get(health_handler))
        .route("/api/local-info", get(local_info_handler))
        .route("/api/local-focus", post(local_focus_handler))
        .route("/api/local-pin/refresh", post(local_pin_refresh_handler))
        .route("/api/local-config", post(local_config_handler))
        .route("/api/local-fix-clash", post(local_fix_clash_handler))
        .route("/api/local-trusted", get(local_trusted_handler))
        .route("/api/local-trusted/revoke", post(local_trusted_revoke_handler))
        .route("/ws", get(ws_handler))
        .with_state(state.clone());

    let server_handle = rt.spawn(async move {
        if let Err(e) = axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>()).await {
            eprintln!("[DeskCraft ERROR] 服务异常退出: {e}");
        }
    });

    // Probe displays asynchronously in background so startup/readiness is instant (0ms block!)
    let init_disp_state = state.clone();
    rt.spawn(async move {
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
                if clip_state.active_clients.load(Ordering::Relaxed) > 0
                    && clip_state.clipboard_sync_enabled.load(Ordering::Relaxed)
                {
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
    rt.spawn(async move {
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

    // Dedicated Adaptive Capture + OpenH264 Inter-Frame Encoder Thread
    // Features: Cached Monitor handle + 8x6 DirtyGridTracker + Static-Screen Zero-Traffic Skip + H.264 ScreenContentRealTime
    let cap_state = state.clone();
    std::thread::Builder::new()
        .name("deskcraft-capture".into())
        .spawn(move || {
            let mut h264 = H264SoftwareEncoder::new();
            let mut dirty_grid = DirtyGridTracker::new();
            let mut cached_mon: Option<(usize, Monitor)> = None;
            let mut last_hash: u64 = 0;
            let mut last_sent_at = Instant::now() - Duration::from_secs(10);
            let mut cur_jpeg_quality: u8 = 70;
            let mut last_bytes: usize = 0;

            loop {
                if cap_state.active_clients.load(Ordering::Relaxed) == 0 {
                    cached_mon = None;
                    last_hash = 0;
                    dirty_grid.reset();
                    std::thread::sleep(Duration::from_millis(200));
                    continue;
                }

                let cfg = cap_state.config.blocking_read().clone();
                let frame_interval = Duration::from_millis((1000 / cfg.fps.clamp(5, 60)) as u64);
                let started = Instant::now();
                let want_key = cap_state.force_keyframe.load(Ordering::Relaxed);

                // Reuse cached Monitor handle (only re-enumerate on display switch or error!)
                let need_refresh = match &cached_mon {
                    Some((idx, _)) => *idx != cfg.display_index,
                    None => true,
                };
                if need_refresh {
                    if let Ok(mons) = Monitor::all() {
                        if let Some(m) = mons.into_iter().nth(cfg.display_index).or_else(|| Monitor::all().ok()?.into_iter().next()) {
                            cached_mon = Some((cfg.display_index, m));
                            dirty_grid.reset();
                        }
                    }
                }

                let rgba_opt = cached_mon.as_ref().and_then(|(_, m)| m.capture_image().ok());
                let Some(rgba) = rgba_opt else {
                    cached_mon = None;
                    std::thread::sleep(Duration::from_millis(120));
                    continue;
                };

                // Static-Screen Zero-Traffic Skip: fast pre-filter before resize!
                let fp = fast_frame_fingerprint(rgba.as_raw());
                let is_static_raw = !want_key && fp == last_hash && last_sent_at.elapsed() < Duration::from_millis(1500);
                if is_static_raw {
                    let elapsed = started.elapsed();
                    if elapsed < frame_interval {
                        std::thread::sleep(frame_interval - elapsed);
                    }
                    continue;
                }
                last_hash = fp;

                let (tw, th) = cfg.target_size(rgba.width(), rgba.height());
                let dyn_img = DynamicImage::ImageRgba8(rgba);
                let filter = if cfg.fps >= 30 { FilterType::Nearest } else { FilterType::Triangle };
                let mut rgb = if tw != dyn_img.width() || th != dyn_img.height() {
                    dyn_img.resize_exact(tw, th, filter).to_rgb8()
                } else {
                    dyn_img.to_rgb8()
                };

                // 8x6 Dirty-Tile Detection + Static-Region Temporal Denoise
                let (dirty_tiles, _) = dirty_grid.process(rgb.as_mut(), tw, th);
                if dirty_tiles == 0 && !want_key && last_sent_at.elapsed() < Duration::from_millis(1500) {
                    let elapsed = started.elapsed();
                    if elapsed < frame_interval {
                        std::thread::sleep(frame_interval - elapsed);
                    }
                    continue;
                }

                let pkt_opt: Option<Vec<u8>> = if cfg.codec != "jpeg"
                    && h264.ensure_configured(tw, th, cfg.fps, cfg.max_bitrate_mbps)
                {
                    if want_key {
                        h264.force_intra();
                    }
                    h264.encode_rgb(rgb.as_raw(), tw, th, now_ms())
                } else {
                    cur_jpeg_quality = cfg.effective_jpeg_quality(cur_jpeg_quality, last_bytes);
                    let mut jpeg_buf = Vec::with_capacity(48 * 1024);
                    let mut enc = JpegEncoder::new_with_quality(&mut jpeg_buf, cur_jpeg_quality);
                    if enc.encode_image(&rgb).is_ok() {
                        Some(encode_video_packet(FRAME_TYPE_JPEG, tw, th, now_ms(), &jpeg_buf))
                    } else {
                        None
                    }
                };

                if let Some(pkt) = pkt_opt {
                    last_bytes = pkt.len();
                    last_sent_at = Instant::now();
                    let arc_pkt = Arc::new(pkt);
                    if matches!(arc_pkt.get(1).copied(), Some(FRAME_TYPE_H264_KEY) | Some(FRAME_TYPE_JPEG)) {
                        *cap_state.last_keyframe.blocking_write() = Some(arc_pkt.clone());
                    }
                    let _ = cap_state.video_tx.send(arc_pkt);
                    if want_key {
                        cap_state.force_keyframe.store(false, Ordering::Relaxed);
                    }
                }

                let elapsed = started.elapsed();
                if elapsed < frame_interval {
                    std::thread::sleep(frame_interval - elapsed);
                }
            }
        })
        .expect("spawn capture worker");

    // Wait briefly until server task is actively serving /health before printing Ready banner!
    rt.block_on(async {
        for _ in 0..20 {
            if probe_existing_deskcraft(probe_ip, args.port).is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    });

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

    #[cfg(target_os = "windows")]
    {
        let _keep_rt = rt;
        let _ = server_handle;
        win_gui::run_windows_gui(local_url, state, args.no_open);
    }

    #[cfg(not(target_os = "windows"))]
    {
        if should_open_browser {
            let _ = open_in_browser(&local_url);
        }
        let _ = rt.block_on(server_handle);
    }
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
    fn test_filters_virtualbox_host_only_subnet() {
        let sample = vec![
            ("Ethernet 2".to_string(), Ipv4Addr::new(192, 168, 56, 1)),
            ("VirtualBox Host-Only Network".to_string(), Ipv4Addr::new(192, 168, 99, 1)),
            ("WLAN".to_string(), Ipv4Addr::new(192, 168, 1, 162)),
        ];
        let detected = classify_interfaces(&sample);
        assert_eq!(detected.lan.len(), 1);
        assert_eq!(detected.lan[0].interface, "WLAN");
        assert_eq!(detected.lan[0].ip, Ipv4Addr::new(192, 168, 1, 162));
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

    #[test]
    fn test_cli_console_attachment_rules() {
        assert!(!should_attach_parent_console([]));
        assert!(!should_attach_parent_console(["--port", "17900"]));
        assert!(!should_attach_parent_console(["--port", "17900", "--no-open"]));
        assert!(!should_attach_parent_console(["--mcp"]));
        assert!(!should_attach_parent_console(["--mcp", "--version"]));
        assert!(should_attach_parent_console(["--fix-clash"]));
        assert!(should_attach_parent_console(["--install-autostart", "--port", "17900"]));
        assert!(should_attach_parent_console(["--uninstall-autostart"]));
        assert!(should_attach_parent_console(["--version"]));
        assert!(should_attach_parent_console(["-V"]));
        assert!(should_attach_parent_console(["--help"]));
        assert!(should_attach_parent_console(["-h"]));
    }

    #[tokio::test]
    async fn test_local_focus_handler_loopback_and_remote_rejection() {
        let (video_tx, _) = broadcast::channel::<Arc<Vec<u8>>>(1);
        let (ctrl_tx, _) = broadcast::channel::<String>(1);
        let (revoke_tx, _) = broadcast::channel::<String>(8);
        let (input_tx, _input_rx) = std_mpsc::channel::<InputCommand>();
        let (clip_tx, _clip_rx) = std_mpsc::sync_channel::<ClipboardCommand>(1);

        let triggered = Arc::new(AtomicBool::new(false));
        let triggered_clone = triggered.clone();

        let state = Arc::new(SharedState {
            pin: RwLock::new("123456".into()),
            port: 17900,
            host_name: "test-host".into(),
            config: RwLock::new(StreamQualityConfig::default()),
            displays: RwLock::new(Vec::new()),
            monitor_rects: RwLock::new(Vec::new()),
            video_tx,
            ctrl_tx,
            revoke_tx,
            input_tx,
            clip_tx,
            active_clients: AtomicUsize::new(0),
            force_keyframe: AtomicBool::new(false),
            last_keyframe: RwLock::new(None),
            clipboard_sync_enabled: AtomicBool::new(true),
            auth_guard: Mutex::new(HashMap::new()),
            last_clipboard_norm: Mutex::new(String::new()),
            focus_callback: Mutex::new(Some(Arc::new(move || {
                triggered_clone.store(true, Ordering::SeqCst);
                true
            }))),
            trust_store: TrustStore::load_at(None),
        });

        let remote_addr: SocketAddr = "192.168.1.50:55555".parse().unwrap();
        let remote_resp = local_focus_handler(ConnectInfo(remote_addr), HeaderMap::new(), State(state.clone()))
            .await
            .into_response();
        assert_eq!(remote_resp.status(), StatusCode::FORBIDDEN);
        assert!(!triggered.load(Ordering::SeqCst));

        let local_addr: SocketAddr = "127.0.0.1:55555".parse().unwrap();
        let local_resp = local_focus_handler(ConnectInfo(local_addr), HeaderMap::new(), State(state.clone()))
            .await
            .into_response();
        assert_eq!(local_resp.status(), StatusCode::OK);
        assert!(triggered.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn test_local_trusted_handlers_loopback_and_revoke() {
        let (video_tx, _) = broadcast::channel::<Arc<Vec<u8>>>(1);
        let (ctrl_tx, _) = broadcast::channel::<String>(1);
        let (revoke_tx, mut revoke_rx) = broadcast::channel::<String>(8);
        let (input_tx, _input_rx) = std_mpsc::channel::<InputCommand>();
        let (clip_tx, _clip_rx) = std_mpsc::sync_channel::<ClipboardCommand>(1);

        let store = TrustStore::load_at(None);
        let tok = store.pair("dev-01", "Studio Mac").unwrap();
        assert!(store.verify("dev-01", &tok));

        let state = Arc::new(SharedState {
            pin: RwLock::new("123456".into()),
            port: 17900,
            host_name: "test-host".into(),
            config: RwLock::new(StreamQualityConfig::default()),
            displays: RwLock::new(Vec::new()),
            monitor_rects: RwLock::new(Vec::new()),
            video_tx,
            ctrl_tx,
            revoke_tx,
            input_tx,
            clip_tx,
            active_clients: AtomicUsize::new(0),
            force_keyframe: AtomicBool::new(false),
            last_keyframe: RwLock::new(None),
            clipboard_sync_enabled: AtomicBool::new(true),
            auth_guard: Mutex::new(HashMap::new()),
            last_clipboard_norm: Mutex::new(String::new()),
            focus_callback: Mutex::new(None),
            trust_store: store,
        });

        let remote_addr: SocketAddr = "10.0.0.5:44444".parse().unwrap();
        let remote_list = local_trusted_handler(ConnectInfo(remote_addr), HeaderMap::new(), State(state.clone()))
            .await
            .into_response();
        assert_eq!(remote_list.status(), StatusCode::FORBIDDEN);

        let local_addr: SocketAddr = "127.0.0.1:44444".parse().unwrap();
        let local_list = local_trusted_handler(ConnectInfo(local_addr), HeaderMap::new(), State(state.clone()))
            .await
            .into_response();
        assert_eq!(local_list.status(), StatusCode::OK);

        let revoke_resp = local_trusted_revoke_handler(
            ConnectInfo(local_addr),
            HeaderMap::new(),
            State(state.clone()),
            Json(RevokeTrustedRequest { device_id: "dev-01".into() }),
        )
        .await
        .into_response();
        assert_eq!(revoke_resp.status(), StatusCode::OK);
        assert!(!state.trust_store.verify("dev-01", &tok));
        assert_eq!(revoke_rx.try_recv().ok().as_deref(), Some("dev-01"));
    }

    #[tokio::test]
    async fn test_local_api_rejects_cross_origin_csrf() {
        let (video_tx, _) = broadcast::channel::<Arc<Vec<u8>>>(1);
        let (ctrl_tx, _) = broadcast::channel::<String>(1);
        let (revoke_tx, _) = broadcast::channel::<String>(8);
        let (input_tx, _input_rx) = std_mpsc::channel::<InputCommand>();
        let (clip_tx, _clip_rx) = std_mpsc::sync_channel::<ClipboardCommand>(1);

        let store = TrustStore::load_at(None);
        let tok = store.pair("dev-csrf", "Client").unwrap();

        let state = Arc::new(SharedState {
            pin: RwLock::new("123456".into()),
            port: 17900,
            host_name: "test-host".into(),
            config: RwLock::new(StreamQualityConfig::default()),
            displays: RwLock::new(Vec::new()),
            monitor_rects: RwLock::new(Vec::new()),
            video_tx,
            ctrl_tx,
            revoke_tx,
            input_tx,
            clip_tx,
            active_clients: AtomicUsize::new(0),
            force_keyframe: AtomicBool::new(false),
            last_keyframe: RwLock::new(None),
            clipboard_sync_enabled: AtomicBool::new(true),
            auth_guard: Mutex::new(HashMap::new()),
            last_clipboard_norm: Mutex::new(String::new()),
            focus_callback: Mutex::new(None),
            trust_store: store,
        });

        let local_addr: SocketAddr = "127.0.0.1:51234".parse().unwrap();
        let ipv6_local: SocketAddr = "[::1]:51234".parse().unwrap();

        // Cross-origin & same-host different-port CSRF attempts must be rejected on loopback
        for bad_origin in [
            "https://evil.com",
            "http://evil.com:17900",
            "http://127.0.0.1.evil.com:17900",
            "http://localhost.attacker.tld",
            "http://evil.com@127.0.0.1:17900",
            "http://127.0.0.1:3000",
            "http://localhost:8080",
            "http://[::1]:8080",
            "http://localhost",
            "https://127.0.0.1",
            "http://[::1]",
            "null",
        ] {
            let mut bad_headers = HeaderMap::new();
            bad_headers.insert(header::ORIGIN, bad_origin.parse().unwrap());
            assert!(
                !is_safe_local_request(local_addr, &bad_headers, state.port),
                "should reject origin {bad_origin}"
            );
            assert_eq!(
                local_info_handler(ConnectInfo(local_addr), bad_headers.clone(), State(state.clone()))
                    .await
                    .into_response()
                    .status(),
                StatusCode::FORBIDDEN
            );
            assert_eq!(
                local_pin_refresh_handler(ConnectInfo(local_addr), bad_headers.clone(), State(state.clone()))
                    .await
                    .into_response()
                    .status(),
                StatusCode::FORBIDDEN
            );
            assert_eq!(
                local_config_handler(
                    ConnectInfo(local_addr),
                    bad_headers.clone(),
                    State(state.clone()),
                    Json(StreamQualityConfig::default()),
                )
                .await
                .into_response()
                .status(),
                StatusCode::FORBIDDEN
            );
            assert_eq!(
                local_fix_clash_handler(
                    ConnectInfo(local_addr),
                    bad_headers.clone(),
                    State(state.clone()),
                    axum::body::Bytes::from_static(b"{\"dryRun\":true}"),
                )
                .await
                .into_response()
                .status(),
                StatusCode::FORBIDDEN
            );
            assert_eq!(
                local_focus_handler(ConnectInfo(local_addr), bad_headers.clone(), State(state.clone()))
                    .await
                    .into_response()
                    .status(),
                StatusCode::FORBIDDEN
            );
            assert_eq!(
                local_trusted_handler(ConnectInfo(local_addr), bad_headers.clone(), State(state.clone()))
                    .await
                    .into_response()
                    .status(),
                StatusCode::FORBIDDEN
            );
            assert_eq!(
                local_trusted_revoke_handler(
                    ConnectInfo(local_addr),
                    bad_headers,
                    State(state.clone()),
                    Json(RevokeTrustedRequest { device_id: "dev-csrf".into() }),
                )
                .await
                .into_response()
                .status(),
                StatusCode::FORBIDDEN
            );
        }
        // Trust must remain intact after rejected CSRF revoke attempts
        assert!(state.trust_store.verify("dev-csrf", &tok));

        // Same-origin (host + exact port) loopback Origins and absent Origin (curl/native) must be allowed
        for good_origin in [
            "http://127.0.0.1:17900",
            "http://localhost:17900",
            "http://[::1]:17900",
        ] {
            let mut ok_headers = HeaderMap::new();
            ok_headers.insert(header::ORIGIN, good_origin.parse().unwrap());
            assert!(
                is_safe_local_request(local_addr, &ok_headers, state.port),
                "should allow origin {good_origin}"
            );
            assert!(
                is_safe_local_request(ipv6_local, &ok_headers, state.port),
                "should allow origin {good_origin} on [::1]"
            );
        }
        assert!(is_safe_local_request(local_addr, &HeaderMap::new(), state.port));
        assert_eq!(
            local_pin_refresh_handler(ConnectInfo(local_addr), HeaderMap::new(), State(state.clone()))
                .await
                .into_response()
                .status(),
            StatusCode::OK
        );
    }

    #[test]
    fn test_auth_lockout_is_scoped_per_ip() {
        let guard: AuthGuardMap = Mutex::new(HashMap::new());
        let attacker: IpAddr = "192.168.1.99".parse().unwrap();
        let legit: IpAddr = "192.168.1.10".parse().unwrap();
        let t0 = Instant::now();

        for _ in 0..4 {
            record_auth_failure(&guard, attacker, t0);
            assert!(auth_lockout_remaining(&guard, attacker, t0).is_none());
        }
        record_auth_failure(&guard, attacker, t0);
        assert!(auth_lockout_remaining(&guard, attacker, t0).is_some());

        // Legitimate client IP must not be locked out by attacker's failures
        assert!(auth_lockout_remaining(&guard, legit, t0).is_none());
        record_auth_failure(&guard, legit, t0);
        assert!(auth_lockout_remaining(&guard, legit, t0).is_none());
        record_auth_success(&guard, legit);
        assert!(!guard.lock().unwrap().contains_key(&legit));

        // Lockout expires after AUTH_LOCKOUT_DURATION and resets clean on next attempt
        let t_after = t0 + AUTH_LOCKOUT_DURATION + Duration::from_secs(1);
        assert!(auth_lockout_remaining(&guard, attacker, t_after).is_none());
        record_auth_failure(&guard, attacker, t_after);
        assert!(auth_lockout_remaining(&guard, attacker, t_after).is_none());

        // Map stays bounded when exceeding MAX_AUTH_GUARD_ENTRIES
        for i in 0..(MAX_AUTH_GUARD_ENTRIES + 50) {
            let ip = IpAddr::V4(Ipv4Addr::new(10, 0, ((i >> 8) & 0xff) as u8, (i & 0xff) as u8));
            record_auth_failure(&guard, ip, t_after);
        }
        assert!(guard.lock().unwrap().len() <= MAX_AUTH_GUARD_ENTRIES);
    }
}
