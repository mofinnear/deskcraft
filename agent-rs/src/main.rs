mod protocol;

use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    response::Html,
    routing::get,
    Router,
};
use clap::Parser;
use enigo::{Axis, Button, Coordinate, Direction, Enigo, Key, Keyboard, Mouse, Settings};
use futures_util::{SinkExt, StreamExt};
use image::{codecs::jpeg::JpegEncoder, DynamicImage, imageops::FilterType};
use protocol::{encode_video_packet, ControlEnvelope, DisplayDescriptor, StreamQualityConfig, FRAME_TYPE_JPEG};
use rand::Rng;
use std::{
    net::{IpAddr, SocketAddr},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{broadcast, RwLock};
use xcap::Monitor;

const WEB_HTML: &str = include_str!("web_client.html");

#[derive(Parser, Debug)]
#[command(name = "deskcraft-agent", version = "1.0.0", about = "DeskCraft Cross-Platform Remote Desktop Host (Windows / Ubuntu / macOS)")]
struct Args {
    /// Port to listen on (HTTP Web Client + WebSocket stream)
    #[arg(short, long, default_value_t = 17900)]
    port: u16,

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
}

struct SharedState {
    pin: String,
    host_name: String,
    config: RwLock<StreamQualityConfig>,
    displays: RwLock<Vec<DisplayDescriptor>>,
    video_tx: broadcast::Sender<Arc<Vec<u8>>>,
    ctrl_tx: broadcast::Sender<String>,
    active_clients: AtomicUsize,
    last_clipboard: Mutex<String>,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn detect_ips() -> (Option<String>, Option<String>) {
    let mut lan = None;
    let mut tailscale = None;
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if let IpAddr::V4(v4) = iface.ip() {
                if v4.is_loopback() || v4.is_link_local() {
                    continue;
                }
                let oct = v4.octets();
                if oct[0] == 100 && (64..=127).contains(&oct[1]) {
                    tailscale = Some(v4.to_string());
                } else if lan.is_none() {
                    lan = Some(v4.to_string());
                }
            }
        }
    }
    (lan, tailscale)
}

fn list_displays() -> Vec<DisplayDescriptor> {
    Monitor::all()
        .unwrap_or_default()
        .into_iter()
        .enumerate()
        .map(|(i, m)| DisplayDescriptor {
            index: i,
            name: format!("显示器 {} ({})", i + 1, m.name().unwrap_or_default()),
            width: m.width().unwrap_or(1920),
            height: m.height().unwrap_or(1080),
        })
        .collect()
}

fn inject_input(env: &ControlEnvelope, display_index: usize) {
    let Ok(mut enigo) = Enigo::new(&Settings::default()) else {
        return;
    };
    match env.msg_type.as_str() {
        "input_mouse" => {
            let monitors = Monitor::all().unwrap_or_default();
            let mon = monitors.get(display_index).or_else(|| monitors.first());
            let (ox, oy, mw, mh) = mon
                .map(|m| (
                    m.x().unwrap_or(0),
                    m.y().unwrap_or(0),
                    m.width().unwrap_or(1920).max(1) as f64,
                    m.height().unwrap_or(1080).max(1) as f64,
                ))
                .unwrap_or((0, 0, 1920.0, 1080.0));
            let nx = env.x.unwrap_or(0.5).clamp(0.0, 1.0);
            let ny = env.y.unwrap_or(0.5).clamp(0.0, 1.0);
            let px = ox + (nx * mw) as i32;
            let py = oy + (ny * mh) as i32;
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            let btn = match env.button.unwrap_or(0) {
                1 | 2 => Button::Right,
                _ => Button::Left,
            };
            match env.action.as_deref().unwrap_or("move") {
                "down" => { let _ = enigo.button(btn, Direction::Press); }
                "up" => { let _ = enigo.button(btn, Direction::Release); }
                _ => {}
            }
        }
        "input_scroll" => {
            let dy = -(env.delta_y.unwrap_or(0.0) / 40.0).clamp(-10.0, 10.0) as i32;
            let dx = -(env.delta_x.unwrap_or(0.0) / 40.0).clamp(-10.0, 10.0) as i32;
            if dy != 0 { let _ = enigo.scroll(dy, Axis::Vertical); }
            if dx != 0 { let _ = enigo.scroll(dx, Axis::Horizontal); }
        }
        "input_key" => {
            let dir = if env.is_down.unwrap_or(true) { Direction::Press } else { Direction::Release };
            if let Some(k) = map_key(env.key.as_deref(), env.code.as_deref()) {
                let _ = enigo.key(k, dir);
            }
        }
        _ => {}
    }
}

fn map_key(key: Option<&str>, code: Option<&str>) -> Option<Key> {
    match code.unwrap_or("") {
        "Enter" => return Some(Key::Return),
        "Backspace" => return Some(Key::Backspace),
        "Tab" => return Some(Key::Tab),
        "Space" => return Some(Key::Space),
        "Escape" => return Some(Key::Escape),
        "Delete" => return Some(Key::Delete),
        "ArrowLeft" => return Some(Key::LeftArrow),
        "ArrowRight" => return Some(Key::RightArrow),
        "ArrowUp" => return Some(Key::UpArrow),
        "ArrowDown" => return Some(Key::DownArrow),
        "ShiftLeft" | "ShiftRight" => return Some(Key::Shift),
        "ControlLeft" | "ControlRight" => return Some(Key::Control),
        "AltLeft" | "AltRight" => return Some(Key::Alt),
        "MetaLeft" | "MetaRight" => return Some(Key::Meta),
        _ => {}
    }
    if let Some(k) = key {
        let mut chars = k.chars();
        if let (Some(c), None) = (chars.next(), chars.next()) {
            return Some(Key::Unicode(c));
        }
    }
    None
}

async fn index_handler() -> Html<&'static str> {
    Html(WEB_HTML)
}

async fn ws_handler(ws: WebSocketUpgrade, State(state): State<Arc<SharedState>>) -> axum::response::Response {
    ws.on_upgrade(move |socket| handle_socket(socket, state))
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
                                    let clip = state.last_clipboard.lock().unwrap().clone();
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
                                // Cross-platform agent streams adaptive JPEG frames for universal compatibility
                                cfg.codec = "jpeg".into();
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
                                if enabled && !text.is_empty() {
                                    *state.last_clipboard.lock().unwrap() = text.clone();
                                    if let Ok(mut cb) = arboard::Clipboard::new() {
                                        let _ = cb.set_text(text.clone());
                                    }
                                    let sync = ControlEnvelope {
                                        msg_type: "clipboard_sync".into(),
                                        text: Some(text),
                                        ..Default::default()
                                    };
                                    if let Ok(j) = serde_json::to_string(&sync) {
                                        let _ = state.ctrl_tx.send(j);
                                    }
                                }
                            }
                        }
                        "input_mouse" | "input_scroll" | "input_key" if authed => {
                            let disp_idx = state.config.read().await.display_index;
                            let env_clone = env.clone();
                            tokio::task::spawn_blocking(move || inject_input(&env_clone, disp_idx));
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
                        if sender.send(Message::Binary((*frame).clone())).await.is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
            ctrl = ctrl_rx.recv(), if authed => {
                if let Ok(txt) = ctrl {
                    if sender.send(Message::Text(txt)).await.is_err() {
                        break;
                    }
                }
            }
        }
    }

    if authed {
        state.active_clients.fetch_sub(1, Ordering::Relaxed);
    }
}

#[tokio::main]
async fn main() {
    let args = Args::parse();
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

    let state = Arc::new(SharedState {
        pin: pin.clone(),
        host_name: host_name.clone(),
        config: RwLock::new(init_cfg),
        displays: RwLock::new(list_displays()),
        video_tx,
        ctrl_tx,
        active_clients: AtomicUsize::new(0),
        last_clipboard: Mutex::new(String::new()),
    });

    // Spawn Bidirectional Clipboard Watcher (400ms, echo-loop safe)
    let clip_state = state.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_millis(400));
        loop {
            interval.tick().await;
            if clip_state.active_clients.load(Ordering::Relaxed) == 0 {
                continue;
            }
            if !clip_state.config.read().await.clipboard_sync {
                continue;
            }
            let st = clip_state.clone();
            let _ = tokio::task::spawn_blocking(move || {
                if let Ok(mut cb) = arboard::Clipboard::new() {
                    if let Ok(text) = cb.get_text() {
                        if !text.is_empty() {
                            let mut guard = st.last_clipboard.lock().unwrap();
                            if *guard != text {
                                *guard = text.clone();
                                drop(guard);
                                let msg = ControlEnvelope {
                                    msg_type: "clipboard_sync".into(),
                                    text: Some(text),
                                    ..Default::default()
                                };
                                if let Ok(j) = serde_json::to_string(&msg) {
                                    let _ = st.ctrl_tx.send(j);
                                }
                            }
                        }
                    }
                }
            }).await;
        }
    });

    // Spawn Adaptive Screen Capture Loop (only captures when >= 1 client is connected!)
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
                let rgb = if tw != dyn_img.width() || th != dyn_img.height() {
                    dyn_img.resize_exact(tw, th, FilterType::Triangle).to_rgb8()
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

    let app = Router::new()
        .route("/", get(index_handler))
        .route("/ws", get(ws_handler))
        .with_state(state.clone());

    let (lan_ip, ts_ip) = detect_ips();
    println!("====================================================");
    println!("  DeskCraft Cross-Platform Host Agent v1.0.0 ({})", std::env::consts::OS);
    println!("  主机名称 : {}", host_name);
    println!("  6 位 PIN : {}", pin);
    if let Some(ip) = &lan_ip {
        println!("  局域网直连: http://{}:{}", ip, args.port);
    }
    if let Some(ip) = &ts_ip {
        println!("  Tailscale: http://{}:{}", ip, args.port);
    }
    println!("  说明: 可用 Mac 版 DeskCraft.app 原生连接，或任意浏览器打开上述网址控制");
    println!("====================================================");

    let addr = SocketAddr::from(([0, 0, 0, 0], args.port));
    let listener = tokio::net::TcpListener::bind(addr).await.expect("Failed to bind port");
    axum::serve(listener, app).await.expect("Server error");
}
