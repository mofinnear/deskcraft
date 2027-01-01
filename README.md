# DeskCraft

Direct-connect, low-latency cross-platform remote desktop studio for **macOS, Windows, and Ubuntu/Linux** — with zero mandatory relay servers, bidirectional clipboard sync, live resolution/FPS/bandwidth controls, and a built-in zero-install Web/PWA control client.

## Architecture (Direct Peer-to-Peer Path)

- **macOS Native App (`DeskCraft.app`, SwiftUI + AppKit)**
  - **Host & Client in one app**: Uses Apple `ScreenCaptureKit` (60fps) + `VideoToolbox` (Hardware H.264 real-time encoding/decoding) + `Network.framework` + `CGEvent`.
  - **LAN Bonjour Auto-Discovery + Tailscale IP Detection**: Automatically surfaces your LAN IP and Tailscale IP (`100.64.0.0/10`) for instant direct connection without any cloud relay.
- **Windows & Ubuntu Cross-Platform Agent (`agent-rs/`, Rust)**
  - Speaks the exact same **DeskCraft Protocol v1** (`0xDC` binary video frames + JSON control + 6-digit PIN auth).
  - Supports macOS `DeskCraft.app` native client connecting directly to Windows/Ubuntu hosts, plus Windows ↔ Ubuntu ↔ Mobile browser control!
- **Key Features**
  - **Bidirectional Clipboard Sync**: Automatic 400ms clipboard watcher with echo-loop guard + 1-click manual Push/Pull + instant privacy toggle.
  - **Live User-Controllable Streaming**: Hot-adjust Resolution (`Original` / `1080p` / `720p` / `540p`), Target FPS (`15` / `30` / `60`), Bandwidth Cap (`1.0–30.0 Mbps`), and Multi-Monitor switching without disconnecting.
  - **Built-in Zero-Install Web Client**: Open `http://<host-ip>:17900` from any browser (Windows, Ubuntu, iPhone, iPad) to control the host with zero app store fees.

## Build Locally

```bash
# macOS Universal App (.app + optional DMG)
./build_deskcraft.sh
./build_deskcraft.sh --release 1.0.0

# Cross-Platform Rust Host Agent (Windows / Ubuntu / macOS)
cd agent-rs && cargo build --release
./target/release/deskcraft-agent --port 17900
```

## License

[AI Equilibrium License 1.0 (AEL-1.0)](https://github.com/mofinnear/ai-equilibrium-license) — see [LICENSE](LICENSE).
