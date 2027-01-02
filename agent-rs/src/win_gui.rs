use crate::{InputCommand, SharedState};
use std::{path::PathBuf, process::Command, sync::Arc};
use tao::{
    dpi::LogicalSize,
    event::{Event, WindowEvent},
    event_loop::{ControlFlow, EventLoopBuilder},
    platform::windows::EventLoopBuilderExtWindows,
    window::{Icon as WindowIcon, Theme as TaoTheme, Window, WindowBuilder},
};
use tray_icon::{
    menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem},
    Icon as TrayIconImage, MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent,
};
use wry::{NewWindowResponse, Theme as WryTheme, WebContext, WebView, WebViewBuilder, WebViewBuilderExtWindows};

const ICON_PNG: &[u8] = include_bytes!("../../assets/deskcraft-512.png");
const DESKCRAFT_TRAY_GUID: u128 = 0xD35C_AA7F_1400_4B8A_9E21_0017_9001_7900;

#[derive(Debug)]
enum GuiEvent {
    FocusWindow,
    Tray(TrayIconEvent),
    Menu(MenuEvent),
}

fn load_icons() -> (Option<WindowIcon>, Option<TrayIconImage>) {
    let Ok(img) = image::load_from_memory(ICON_PNG) else {
        return (None, TrayIconImage::from_resource(1, Some((32, 32))).ok());
    };
    let win_rgba = img
        .resize_exact(64, 64, image::imageops::FilterType::Lanczos3)
        .to_rgba8()
        .into_raw();
    let tray_rgba = img
        .resize_exact(32, 32, image::imageops::FilterType::Lanczos3)
        .to_rgba8()
        .into_raw();
    let win_icon = WindowIcon::from_rgba(win_rgba, 64, 64).ok();
    let tray_icon = TrayIconImage::from_rgba(tray_rgba, 32, 32)
        .ok()
        .or_else(|| TrayIconImage::from_resource(1, Some((32, 32))).ok());
    (win_icon, tray_icon)
}

fn webview_data_dir() -> Option<PathBuf> {
    std::env::var_os("LOCALAPPDATA")
        .or_else(|| std::env::var_os("APPDATA"))
        .or_else(|| std::env::var_os("TEMP"))
        .map(|base| PathBuf::from(base).join("DeskCraft").join("WebView2"))
}

fn open_edge_app_or_browser(url: &str) {
    let app_arg = format!("--app={url}");
    let candidates = [
        r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
        r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
        "msedge.exe",
    ];
    for bin in candidates {
        if Command::new(bin).arg(&app_arg).spawn().is_ok() {
            return;
        }
    }
    let _ = Command::new("cmd").args(["/C", "start", "", url]).spawn();
}

fn show_or_focus_window(win_wv: &Option<(Window, WebView)>, fallback_url: &str) {
    if let Some((window, _)) = win_wv {
        if window.is_minimized() {
            window.set_minimized(false);
        }
        window.set_visible(true);
        window.set_focus();
    } else {
        open_edge_app_or_browser(fallback_url);
    }
}

pub fn run_windows_gui(local_url: String, state: Arc<SharedState>, start_hidden: bool) -> ! {
    let mut el_builder = EventLoopBuilder::<GuiEvent>::with_user_event();
    el_builder.with_theme(Some(TaoTheme::Dark));
    let event_loop = el_builder.build();
    let proxy = event_loop.create_proxy();

    let focus_proxy = proxy.clone();
    state.set_focus_callback(Arc::new(move || {
        focus_proxy.send_event(GuiEvent::FocusWindow).is_ok()
    }));

    let tray_proxy = proxy.clone();
    TrayIconEvent::set_event_handler(Some(move |event| {
        let _ = tray_proxy.send_event(GuiEvent::Tray(event));
    }));

    let menu_proxy = proxy.clone();
    MenuEvent::set_event_handler(Some(Arc::new(move |event| {
        let _ = menu_proxy.send_event(GuiEvent::Menu(event));
    })));

    let (win_icon, tray_icon_img) = load_icons();

    let tray_menu = Menu::new();
    let show_item = MenuItem::new("显示 DeskCraft 窗口", true, None);
    let quit_item = MenuItem::new("退出 DeskCraft", true, None);
    let show_id = show_item.id().clone();
    let quit_id = quit_item.id().clone();
    let _ = tray_menu.append(&show_item);
    let _ = tray_menu.append(&PredefinedMenuItem::separator());
    let _ = tray_menu.append(&quit_item);

    let mut tray_builder = TrayIconBuilder::new()
        .with_tooltip(format!("DeskCraft v{}", env!("CARGO_PKG_VERSION")))
        .with_menu(Box::new(tray_menu))
        .with_menu_on_left_click(false)
        .with_guid(DESKCRAFT_TRAY_GUID);
    if let Some(icon) = tray_icon_img {
        tray_builder = tray_builder.with_icon(icon);
    }
    let mut tray_icon = tray_builder.build().ok();

    let mut win_builder = WindowBuilder::new()
        .with_title("DeskCraft")
        .with_inner_size(LogicalSize::new(920.0, 680.0))
        .with_min_inner_size(LogicalSize::new(480.0, 420.0))
        .with_visible(!start_hidden)
        .with_theme(Some(TaoTheme::Dark))
        .with_background_color((14, 16, 20, 255));
    if let Some(icon) = win_icon {
        win_builder = win_builder.with_window_icon(Some(icon));
    }

    let mut web_context = WebContext::new(webview_data_dir());
    let window_and_webview: Option<(Window, WebView)> = match win_builder.build(&event_loop) {
        Ok(window) => {
            let wv_res = WebViewBuilder::new_with_web_context(&mut web_context)
                .with_url(&local_url)
                .with_background_color((14, 16, 20, 255))
                .with_theme(WryTheme::Dark)
                .with_clipboard(true)
                .with_new_window_req_handler(|url, _| {
                    if url.starts_with("http://127.0.0.1:") || url.starts_with("http://localhost:") {
                        NewWindowResponse::Allow
                    } else {
                        NewWindowResponse::Deny
                    }
                })
                .build(&window);
            match wv_res {
                Ok(webview) => Some((window, webview)),
                Err(err) => {
                    eprintln!("[DeskCraft WARN] WebView2 初始化失败（{err}），降级为 Edge 独立应用窗口模式");
                    drop(window);
                    if !start_hidden {
                        open_edge_app_or_browser(&local_url);
                    }
                    None
                }
            }
        }
        Err(err) => {
            eprintln!("[DeskCraft WARN] 原生窗口创建失败（{err}），降级为 Edge 独立应用窗口模式");
            if !start_hidden {
                open_edge_app_or_browser(&local_url);
            }
            None
        }
    };

    event_loop.run(move |event, _, control_flow| {
        *control_flow = ControlFlow::Wait;
        let _keep = &web_context;

        match event {
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => {
                if let Some((window, _)) = &window_and_webview {
                    window.set_visible(false);
                }
            }
            Event::UserEvent(GuiEvent::FocusWindow) => {
                show_or_focus_window(&window_and_webview, &local_url);
            }
            Event::UserEvent(GuiEvent::Tray(tray_ev)) => match tray_ev {
                TrayIconEvent::Click {
                    button: MouseButton::Left,
                    button_state: MouseButtonState::Up,
                    ..
                }
                | TrayIconEvent::DoubleClick {
                    button: MouseButton::Left,
                    ..
                } => {
                    show_or_focus_window(&window_and_webview, &local_url);
                }
                _ => {}
            },
            Event::UserEvent(GuiEvent::Menu(menu_ev)) => {
                if menu_ev.id() == &show_id {
                    show_or_focus_window(&window_and_webview, &local_url);
                } else if menu_ev.id() == &quit_id {
                    let _ = state.input_tx.send(InputCommand::ReleaseAllButtons);
                    drop(tray_icon.take());
                    *control_flow = ControlFlow::Exit;
                }
            }
            Event::LoopDestroyed => {
                let _ = state.input_tx.send(InputCommand::ReleaseAllButtons);
                drop(tray_icon.take());
            }
            _ => {}
        }
    });
}
