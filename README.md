# DeskCraft v1.5.2

**极简、低延迟、跨平台直连远程桌面**（macOS / Windows / Ubuntu），开箱即用、零强制中转服务器。  
Direct, low-latency cross-platform remote desktop for **macOS, Windows, and Ubuntu/Linux** with zero mandatory relay servers.

---

## 核心特性 / Key Features

- **直连零中转（Direct P2P）**：自动识别局域网（Bonjour / 私网 IP）与异地组网（Tailscale），并自动绕过 Clash/Surge 系统代理，并发竞速直连最短路径。
- **局部省流（Smart Dirty-Tile & Zero-Traffic Idle）**：屏幕静止时自动零流量跳过，仅针对变化区域编码传输；支持 H.264 硬件/实时编码与实时热切换分辨率（`原画 / 1080p / 720p / 540p`）、帧率与码率。
- **信任设备免密握手（Trusted Device Pairing）**：首次输入 6 位 PIN 配对后下发设备信任令牌（服务端仅存 SHA-256 哈希），后续一键免密直连，支持随时在设置页撤回信任。
- **防卡键保护（Anti-Sticky-Key Guard）**：切窗、失焦、断线或退出时自动释放远程组合键（`Ctrl / Command / Alt / Shift`）与鼠标按键，彻底告别打字卡成快捷键。
- **Windows 原生托盘桌面端（Native Tray + WebView2）**：`deskcraft-agent.exe` 自带深色原生桌面窗口与右下角系统托盘，关闭窗口静默驻留后台不掉线，支持一键配置开机自启与 Clash 直连分流。
- **MCP 开箱编排（AI Agent Ready）**：内置零依赖 stdio JSON-RPC 2.0 MCP Server（`deskcraft-agent --mcp`），AI 助手可自动诊断网络、配齐开机自启与直连规则并生成连接口令。

---

## 三步极速上手 / 3-Step Quick Start

### 1. 下载安装 / Download (macOS / Windows / Ubuntu)
前往 [GitHub Releases](https://github.com/mofinnear/deskcraft/releases) 下载对应平台产物：
- **macOS (Apple Silicon & Intel)**：`deskcraft-<version>-macos-universal.dmg`，拖入「应用程序」打开（按提示授予「屏幕录制」与「辅助功能」权限）。
- **Windows (x86_64)**：下载 `deskcraft-agent-windows-x86_64.exe` 与 `scripts/install_and_start_deskcraft.bat`，双击运行即可完成安装、防火墙放行、桌面快捷方式与开机自启配置。
- **Ubuntu / Linux (x86_64)**：下载 Linux 二进制包，直接运行 `./deskcraft-agent --port 17900`。

### 2. 被控端开启共享 / Start Host
打开 DeskCraft，切换到「**让别人连我**」标签，点击「**复制连接口令**」（包含本机局域网 + 异地组网线路与 6 位访问码）。

### 3. 控制端一键直连 / Connect in 1 Click
在另一台电脑打开 Mac 版 `DeskCraft.app` 或任意浏览器访问控制页，切换到「**我要连别人**」点击「**粘贴并连接**」。首次连接后自动记住信任设备，下次无需再输访问码。

---

## 本地编译与运行 / Build Locally

```bash
# macOS Universal App (.app + optional DMG)
./build_deskcraft.sh
./build_deskcraft.sh --release 1.5.2

# Cross-Platform Rust Host Agent (Windows / Ubuntu / macOS)
cd agent-rs && cargo test --offline
cd agent-rs && cargo build --release
./target/release/deskcraft-agent --port 17900

# MCP Server mode for AI Agents
./target/release/deskcraft-agent --mcp
```

---

## License

[AI Equilibrium License 1.0 (AEL-1.0)](https://github.com/mofinnear/ai-equilibrium-license) — see [LICENSE](LICENSE).
