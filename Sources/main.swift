import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SwiftUI

// MARK: - DeskCraft Central Store

@MainActor
final class DeskCraftStore: ObservableObject {
    static let shared = DeskCraftStore()

    // Workspace mode: 0 = Host (允许被控), 1 = Client (控制远程)
    @Published var mainTab: Int = 0

    // Host state
    @Published var isHosting: Bool = false
    @Published var hostPort: UInt16 = DESKCRAFT_DEFAULT_PORT
    @Published var hostPin: String = ""
    @Published var hostConfig = StreamQualityConfig()
    @Published var connectedClients: Int = 0
    @Published var localDisplays: [DisplayDescriptor] = []
    @Published var lanIP: String? = nil
    @Published var tailscaleIP: String? = nil
    @Published var hasTunProxy: Bool = false
    @Published var hasScreenPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var hostStatusMessage: String = ""
    @Published var clashFixResultMessage: String = ""

    // Client connection form & peers
    @Published var connectHost: String = ""
    @Published var connectAltHosts: [String] = []
    @Published var connectPort: String = "\(DESKCRAFT_DEFAULT_PORT)"
    @Published var connectPin: String = ""
    @Published var discoveredPeers: [DiscoveredPeer] = []
    @Published var savedPeers: [SavedPeer] = []
    @Published var statusToast: String? = nil

    let client = DeskCraftClientSession()
    private let capture = ScreenCaptureEngine()
    private let server = DeskCraftHostServer()
    private let clipboard = ClipboardSyncManager()
    private let lanBrowser = LANPeerBrowser()
    private var toastId = UUID()
    private var failedAuthAttempts: Int = 0
    private var authLockoutUntil: Date = .distantPast

    init() {
        self.hostPin = Self.generateRandomPin()
        loadSavedPeers()
        refreshNetworkAndPermissions()
        wireCallbacks()
    }

    private func wireCallbacks() {
        let srv = self.server
        capture.onPacket = { pkt in
            srv.broadcastVideo(pkt)
        }
        capture.onDisplaysUpdated = { [weak self] ds in
            Task { @MainActor in self?.localDisplays = ds }
        }
        capture.onError = { [weak self] err in
            Task { @MainActor in
                self?.hostStatusMessage = "采集中断：\(err)"
                self?.stopHosting()
            }
        }

        server.onPeerCountChanged = { [weak self] count in
            Task { @MainActor in self?.connectedClients = count }
        }
        server.onControlMessage = { [weak self] peer, env in
            Task { @MainActor in self?.handleHostControl(from: peer, env: env) }
        }
        server.onListenerFailed = { [weak self] errMsg in
            Task { @MainActor in
                self?.hostStatusMessage = "端口 \(self?.hostPort ?? 17900) 监听失败（可能已被占用）：\(errMsg)"
                self?.stopHosting()
                self?.toast("❌ 端口监听失败：\(errMsg)")
            }
        }

        clipboard.onLocalClipboardChanged = { [weak self] text in
            guard let self else { return }
            if self.isHosting && self.hostConfig.clipboardSync {
                self.server.broadcastControl(ControlEnvelope(type: "clipboard_sync", text: text))
            }
            if self.client.isConnected && self.client.activeConfig.clipboardSync {
                self.client.pushClipboard(text)
            }
        }

        client.onRemoteClipboard = { [weak self] text in
            self?.clipboard.applyRemoteText(text)
            self?.toast("📋 已同步远端剪贴板")
        }

        lanBrowser.onPeersUpdated = { [weak self] peers in
            Task { @MainActor in self?.discoveredPeers = peers }
        }
        lanBrowser.start()
        clipboard.start()
    }

    func refreshNetworkAndPermissions() {
        let addrs = LocalNetworkAddresses.detect()
        lanIP = addrs.lanIP
        tailscaleIP = addrs.tailscaleIP
        hasTunProxy = addrs.hasTunProxy
        hasScreenPermission = RemoteInputInjector.hasScreenRecordingPermission
        hasAccessibilityPermission = RemoteInputInjector.hasAccessibilityPermission
    }

    static let clashDirectRulesSnippet: String = """
    # Clash Verge / Mihomo 直连规则（避免 DeskCraft 走代理绕远）
    # 1. 在「覆写 / 规则」中添加：
    - PROCESS-NAME,DeskCraft,DIRECT
    - PROCESS-NAME,deskcraft-agent.exe,DIRECT
    - PROCESS-NAME,DropCraft,DIRECT
    - PROCESS-NAME,dropcraft-agent.exe,DIRECT
    - IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
    - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
    - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
    - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
    # 2. 若开启 TUN 模式，建议在 tun.route-exclude-address 中加入：
    #    - 100.64.0.0/10
    #    - 192.168.0.0/16
    #    - 10.0.0.0/8
    """

    func autoConfigureClashBypass() {
        let res = ClashVergeFixer.applyBypass()
        clashFixResultMessage = res.message
        if !res.ok {
            toast("❌ Clash 自动配置失败")
        } else if res.status == "not_installed" {
            toast("⚠️ 未检测到 Clash Verge，可点「复制规则」")
        } else if res.alreadyConfigured {
            toast("✅ Clash Verge 直连规则已就绪")
        } else {
            toast("✅ 已自动写入 Clash Verge 直连规则")
        }
    }

    func applyScenePreset(resolution: ResolutionPreset, fps: Int, mbps: Double, name: String) {
        hostConfig.resolution = resolution
        hostConfig.fps = fps
        hostConfig.maxBitrateMbps = mbps
        hostConfig.codec = .h264
        applyHostConfigLive()
        toast("⚡ 已切换「\(name)」：\(resolution.label) · \(fps)fps · \(String(format: "%.1f", mbps))Mbps")
    }

    func regeneratePin() {
        hostPin = Self.generateRandomPin()
        toast("🔑 已刷新 6 位访问码")
    }

    static func generateRandomPin() -> String {
        String(format: "%06d", Int.random(in: 100000...999999))
    }

    func toast(_ msg: String) {
        let tid = UUID()
        toastId = tid
        statusToast = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            if self?.toastId == tid { self?.statusToast = nil }
        }
    }

    // MARK: Host Lifecycle

    func toggleHosting() {
        if isHosting {
            stopHosting()
        } else {
            startHosting()
        }
    }

    func startHosting() {
        refreshNetworkAndPermissions()
        hostStatusMessage = "正在启动本机串流服务…"
        let hostName = Host.current().localizedName ?? "DeskCraft Mac"
        do {
            try server.start(port: hostPort, serviceName: hostName)
        } catch {
            hostStatusMessage = "端口启动失败：\(error.localizedDescription)"
            toast("❌ 端口 \(hostPort) 启动失败")
            return
        }

        Task {
            do {
                _ = try await capture.refreshDisplays()
                try await capture.start(config: hostConfig)
                await MainActor.run {
                    self.isHosting = true
                    self.hostStatusMessage = "主机运行中 · 端口 \(self.hostPort)"
                    self.toast("✅ DeskCraft 主机已开启，等待连接")
                }
            } catch {
                await MainActor.run {
                    self.server.stop()
                    self.isHosting = false
                    self.hostStatusMessage = "抓屏启动失败（请确认已授予「屏幕录制」权限）：\(error.localizedDescription)"
                    self.toast("⚠️ 请在系统设置中授予屏幕录制权限")
                }
            }
        }
    }

    func stopHosting() {
        server.stop()
        Task { await capture.stop() }
        isHosting = false
        connectedClients = 0
        hostStatusMessage = "已停止"
    }

    func applyHostConfigLive() {
        clipboard.isEnabled = hostConfig.clipboardSync
        guard isHosting else { return }
        let cfg = hostConfig
        server.broadcastControl(ControlEnvelope(type: "stream_config", config: cfg))
        Task { await capture.updateConfigLive(cfg) }
        toast("⚡ 已热更新：\(cfg.resolution.label) · \(cfg.fps)fps · \(String(format: "%.1f", cfg.maxBitrateMbps))Mbps")
    }

    func pushLocalClipboardNow() {
        let txt = clipboard.currentLocalText()
        guard !txt.isEmpty else { toast("本机剪贴板为空"); return }
        if client.isConnected {
            client.pushClipboard(txt)
            toast("📤 已推送本机剪贴板到远端")
        } else if isHosting {
            server.broadcastControl(ControlEnvelope(type: "clipboard_sync", text: txt))
            toast("📤 已广播本机剪贴板给已连设备")
        }
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private func handleHostControl(from peer: HostPeerConnection, env: ControlEnvelope) {
        switch env.type {
        case "auth":
            guard !peer.isAuthenticated else { return }
            let now = Date()
            if now < authLockoutUntil {
                let waitSec = max(1, Int(authLockoutUntil.timeIntervalSince(now)))
                peer.sendControl(ControlEnvelope(type: "auth_fail", ok: false, message: "失败次数过多，请 \(waitSec) 秒后再试"))
                peer.close()
                return
            }
            let supplied = (env.pin ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.constantTimeEqual(supplied, hostPin) {
                failedAuthAttempts = 0
                peer.isAuthenticated = true
                peer.clientName = env.clientName ?? "Client"
                server.notifyAuthChanged()
                if let reqCfg = env.config, reqCfg.codec != hostConfig.codec {
                    hostConfig.codec = reqCfg.codec
                    let updated = hostConfig
                    Task { await capture.updateConfigLive(updated) }
                }
                peer.sendControl(ControlEnvelope(
                    type: "auth_ok",
                    hostName: Host.current().localizedName ?? "DeskCraft Mac",
                    ok: true,
                    config: hostConfig,
                    displays: localDisplays
                ))
                capture.forceKeyframe()
                if hostConfig.clipboardSync {
                    let curClip = clipboard.currentLocalText()
                    if !curClip.isEmpty && curClip.utf8.count <= 1_048_576 {
                        peer.sendControl(ControlEnvelope(type: "clipboard_sync", text: curClip))
                    }
                }
            } else {
                failedAuthAttempts += 1
                if failedAuthAttempts >= 5 {
                    authLockoutUntil = now.addingTimeInterval(30)
                    failedAuthAttempts = 0
                }
                peer.sendControl(ControlEnvelope(type: "auth_fail", ok: false, message: "访问码不正确，请核对主机上的 6 位 PIN"))
                peer.close()
            }

        case "stream_config":
            guard peer.isAuthenticated, var cfg = env.config else { return }
            cfg.fps = min(60, max(5, cfg.fps))
            cfg.maxBitrateMbps = min(30.0, max(1.0, cfg.maxBitrateMbps))
            cfg.jpegQuality = min(0.95, max(0.3, cfg.jpegQuality))
            cfg.displayIndex = min(max(0, cfg.displayIndex), max(0, localDisplays.count - 1))
            hostConfig = cfg
            clipboard.isEnabled = cfg.clipboardSync
            Task { await capture.updateConfigLive(cfg) }
            server.broadcastControl(ControlEnvelope(type: "stream_config", config: cfg), excluding: peer.id)

        case "input_mouse":
            guard peer.isAuthenticated else { return }
            RemoteInputInjector.injectMouse(
                action: env.action ?? "move",
                normX: env.x ?? 0.5,
                normY: env.y ?? 0.5,
                button: env.button ?? 0,
                displayBounds: capture.activeBounds
            )

        case "input_scroll":
            guard peer.isAuthenticated else { return }
            RemoteInputInjector.injectScroll(deltaX: env.deltaX ?? 0, deltaY: env.deltaY ?? 0)

        case "input_key":
            guard peer.isAuthenticated else { return }
            RemoteInputInjector.injectKey(
                keyCode: env.keyCode,
                jsCode: env.code,
                isDown: env.isDown ?? true,
                shift: env.shift ?? false,
                ctrl: env.ctrl ?? false,
                alt: env.alt ?? false,
                meta: env.meta ?? false
            )

        case "clipboard_sync":
            guard peer.isAuthenticated, hostConfig.clipboardSync, let txt = env.text, txt.utf8.count <= 1_048_576 else { return }
            clipboard.applyRemoteText(txt)
            server.broadcastControl(ControlEnvelope(type: "clipboard_sync", text: txt), excluding: peer.id)

        case "ping":
            guard peer.isAuthenticated else { return }
            peer.sendControl(ControlEnvelope(type: "pong", ts: env.ts))

        default:
            break
        }
    }

    // MARK: Client Connection & Saved Peers

    func applySmartPaste(_ raw: String) {
        guard let parsed = ConnectionStringParser.parse(raw) else { return }
        connectHost = parsed.host
        connectAltHosts = parsed.altHosts
        if let p = parsed.port { connectPort = String(p) }
        if let pin = parsed.pin { connectPin = pin }
    }

    func pasteAndConnectFromClipboard() {
        guard let txt = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !txt.isEmpty else {
            toast("剪贴板为空，请先在另一台电脑点「一键复制连接口令」")
            return
        }
        applySmartPaste(txt)
        if !connectHost.isEmpty && !connectPin.isEmpty {
            connectToPeer()
        } else {
            toast("已填入地址，请补充 6 位访问码")
        }
    }

    func connectToPeer() {
        let rawHost = connectHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = ConnectionStringParser.parse(rawHost) {
            connectHost = parsed.host
            if !parsed.altHosts.isEmpty { connectAltHosts = parsed.altHosts }
            if let p = parsed.port { connectPort = String(p) }
            if let pin = parsed.pin, connectPin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                connectPin = pin
            }
        }
        let h = connectHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = UInt16(connectPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? DESKCRAFT_DEFAULT_PORT
        let pin = connectPin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !pin.isEmpty else {
            toast("请填写目标主机地址与 6 位访问码（或直接粘贴一键连接口令）")
            return
        }
        var hosts = [h]
        for alt in connectAltHosts where !hosts.contains(alt) { hosts.append(alt) }
        client.connectAuto(hosts: hosts, port: p, pin: pin, initialConfig: hostConfig)
        savePeer(name: h, host: h, port: p, pin: pin)
    }

    private func loadSavedPeers() {
        guard let data = UserDefaults.standard.data(forKey: "deskcraft.savedPeers"),
              let decoded = try? JSONDecoder().decode([SavedPeer].self, from: data) else { return }
        savedPeers = decoded
    }

    private func savePeer(name: String, host: String, port: UInt16, pin: String) {
        if let idx = savedPeers.firstIndex(where: { $0.host == host && $0.port == port }) {
            savedPeers[idx].lastPin = pin
        } else {
            savedPeers.insert(SavedPeer(name: name, host: host, port: port, lastPin: pin), at: 0)
            if savedPeers.count > 12 { savedPeers.removeLast() }
        }
        if let data = try? JSONEncoder().encode(savedPeers) {
            UserDefaults.standard.set(data, forKey: "deskcraft.savedPeers")
        }
    }

    func removeSavedPeer(_ id: UUID) {
        savedPeers.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(savedPeers) {
            UserDefaults.standard.set(data, forKey: "deskcraft.savedPeers")
        }
    }

    func copyToPasteboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        toast("📋 已复制\(label)")
    }
}

// MARK: - Native Remote Viewport (Mouse / Scroll / Keyboard Capture)

struct RemoteViewportNSView: NSViewRepresentable {
    let frameImage: CGImage?
    let onMouse: (String, Double, Double, Int) -> Void
    let onScroll: (Double, Double) -> Void
    let onKey: (Int, String?, String?, Bool, Bool, Bool, Bool, Bool) -> Void

    func makeNSView(context: Context) -> InteractiveRemoteCanvas {
        let v = InteractiveRemoteCanvas()
        v.onMouse = onMouse
        v.onScroll = onScroll
        v.onKey = onKey
        return v
    }

    func updateNSView(_ nsView: InteractiveRemoteCanvas, context: Context) {
        nsView.frameImage = frameImage
        nsView.onMouse = onMouse
        nsView.onScroll = onScroll
        nsView.onKey = onKey
        nsView.needsDisplay = true
    }
}

final class InteractiveRemoteCanvas: NSView {
    var frameImage: CGImage?
    var onMouse: ((String, Double, Double, Int) -> Void)?
    var onScroll: ((Double, Double) -> Void)?
    var onKey: ((Int, String?, String?, Bool, Bool, Bool, Bool, Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private var lastMoveTime: TimeInterval = 0

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    private func imageDrawRect() -> CGRect {
        guard let img = frameImage else { return bounds }
        let iw = CGFloat(img.width)
        let ih = CGFloat(img.height)
        guard iw > 0, ih > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / iw, bounds.height / ih)
        let w = iw * scale
        let h = ih * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor(red: 0.04, green: 0.045, blue: 0.06, alpha: 1).cgColor)
        ctx.fill(bounds)
        guard let img = frameImage else { return }
        let r = imageDrawRect()
        ctx.saveGState()
        // Un-flip for CGContext.draw(CGImage)
        ctx.translateBy(x: 0, y: r.origin.y * 2 + r.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(img, in: r)
        ctx.restoreGState()
    }

    private func normalizedPoint(for event: NSEvent) -> (Double, Double) {
        let pt = convert(event.locationInWindow, from: nil)
        let r = imageDrawRect()
        let nx = min(1, max(0, Double((pt.x - r.minX) / max(1, r.width))))
        let ny = min(1, max(0, Double((pt.y - r.minY) / max(1, r.height))))
        return (nx, ny)
    }

    override func mouseMoved(with event: NSEvent) {
        let now = CACurrentMediaTime()
        if now - lastMoveTime < 0.012 { return }
        lastMoveTime = now
        let (x, y) = normalizedPoint(for: event)
        onMouse?("move", x, y, 0)
    }
    override func mouseDragged(with event: NSEvent) {
        let now = CACurrentMediaTime()
        if now - lastMoveTime < 0.012 { return }
        lastMoveTime = now
        let (x, y) = normalizedPoint(for: event)
        onMouse?("drag", x, y, 0)
    }
    override func rightMouseDragged(with event: NSEvent) {
        let now = CACurrentMediaTime()
        if now - lastMoveTime < 0.012 { return }
        lastMoveTime = now
        let (x, y) = normalizedPoint(for: event)
        onMouse?("drag", x, y, 2)
    }
    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let (x, y) = normalizedPoint(for: event)
        onMouse?("down", x, y, 1)
    }
    override func otherMouseUp(with event: NSEvent) {
        let (x, y) = normalizedPoint(for: event)
        onMouse?("up", x, y, 1)
    }
    override func otherMouseDragged(with event: NSEvent) {
        let now = CACurrentMediaTime()
        if now - lastMoveTime < 0.012 { return }
        lastMoveTime = now
        let (x, y) = normalizedPoint(for: event)
        onMouse?("drag", x, y, 1)
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let (x, y) = normalizedPoint(for: event)
        onMouse?("down", x, y, 0)
    }
    override func mouseUp(with event: NSEvent) {
        let (x, y) = normalizedPoint(for: event)
        onMouse?("up", x, y, 0)
    }
    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let (x, y) = normalizedPoint(for: event)
        onMouse?("down", x, y, 2)
    }
    override func rightMouseUp(with event: NSEvent) {
        let (x, y) = normalizedPoint(for: event)
        onMouse?("up", x, y, 2)
    }
    override func scrollWheel(with event: NSEvent) {
        let mult: Double = event.hasPreciseScrollingDeltas ? 1.0 : 20.0
        onScroll?(Double(event.scrollingDeltaX) * mult, Double(event.scrollingDeltaY) * mult)
    }
    private var lastModifierFlags: NSEvent.ModifierFlags = []

    override func flagsChanged(with event: NSEvent) {
        let m = event.modifierFlags
        let vk = Int(event.keyCode)
        let isDown: Bool
        switch vk {
        case 56, 60: isDown = m.contains(.shift)
        case 59, 62: isDown = m.contains(.control)
        case 58, 61: isDown = m.contains(.option)
        case 55, 54: isDown = m.contains(.command)
        case 57: isDown = m.contains(.capsLock)
        default: isDown = m.rawValue > lastModifierFlags.rawValue
        }
        lastModifierFlags = m
        onKey?(vk, nil, RemoteInputInjector.macVKToJSCode(vk), isDown, m.contains(.shift), m.contains(.control), m.contains(.option), m.contains(.command))
    }

    override func keyDown(with event: NSEvent) {
        let m = event.modifierFlags
        let vk = Int(event.keyCode)
        onKey?(vk, event.charactersIgnoringModifiers, RemoteInputInjector.macVKToJSCode(vk), true, m.contains(.shift), m.contains(.control), m.contains(.option), m.contains(.command))
    }
    override func keyUp(with event: NSEvent) {
        let m = event.modifierFlags
        let vk = Int(event.keyCode)
        onKey?(vk, event.charactersIgnoringModifiers, RemoteInputInjector.macVKToJSCode(vk), false, m.contains(.shift), m.contains(.control), m.contains(.option), m.contains(.command))
    }
}

// MARK: - DeskCraft Root UI (Warm Charcoal Darkroom + Ocean-Teal Accent)

struct DeskCraftRootView: View {
    @ObservedObject var store: DeskCraftStore
    @ObservedObject var client: DeskCraftClientSession

    @State private var showClientQualityPopover: Bool = false

    private let bgCanvas = Color(red: 0.055, green: 0.062, blue: 0.078)
    private let bgChrome = Color(red: 0.092, green: 0.102, blue: 0.125)
    private let bgElevated = Color(red: 0.122, green: 0.135, blue: 0.165)
    private let bgInput = Color(red: 0.067, green: 0.075, blue: 0.094)
    private let strokeSubtle = Color.white.opacity(0.08)
    private let strokeInput = Color.white.opacity(0.12)
    private let accent = Color(red: 0.13, green: 0.78, blue: 0.85) // Ocean Cyan-Teal

    var body: some View {
        ZStack {
            bgCanvas.ignoresSafeArea()

            if client.isConnected {
                connectedRemoteView
            } else {
                VStack(spacing: 0) {
                    topBar
                    Rectangle().fill(strokeSubtle).frame(height: 1)
                    if store.mainTab == 0 {
                        hostDashboard
                    } else {
                        clientDashboard
                    }
                }
            }

            if let msg = store.statusToast {
                VStack {
                    Spacer()
                    HStack(spacing: 7) {
                        Circle().fill(accent).frame(width: 6, height: 6)
                        Text(msg)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(bgElevated.opacity(0.96))
                    .overlay(Capsule().stroke(Color.white.opacity(0.15), lineWidth: 1))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                    .padding(.bottom, 20)
                }
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 920, minHeight: 620)
    }

    // MARK: Top Bar
    private var topBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                if let icns = Bundle.main.url(forResource: "DeskCraft", withExtension: "icns"),
                   let img = NSImage(contentsOf: icns) {
                    Image(nsImage: img).resizable().frame(width: 24, height: 24)
                }
                Text("DeskCraft")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                Text("v\(DESKCRAFT_VERSION)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.45))
            }

            Spacer()

            HStack(spacing: 4) {
                modeTab("允许被控 (主机)", icon: "desktopcomputer", active: store.mainTab == 0) {
                    store.mainTab = 0
                    store.refreshNetworkAndPermissions()
                }
                modeTab("控制远程 (客户端)", icon: "rectangle.connected.to.line.below", active: store.mainTab == 1) {
                    store.mainTab = 1
                }
            }
            .padding(3)
            .background(bgInput)
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(strokeInput, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(store.isHosting ? Color.green : Color.white.opacity(0.25))
                    .frame(width: 7, height: 7)
                Text(store.isHosting ? "主机在线 · \(store.connectedClients) 已连" : "主机待机")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .monospacedDigit()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(bgElevated.opacity(0.7))
            .clipShape(Capsule())
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .background(bgChrome)
    }

    @ViewBuilder
    private func modeTab(_ title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 12, weight: active ? .semibold : .medium))
            }
            .foregroundColor(active ? Color(red: 0.04, green: 0.09, blue: 0.11) : .white.opacity(0.6))
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(active ? accent : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func card<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 12.5, weight: .semibold)).foregroundColor(accent)
                Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundColor(.white)
                Spacer()
            }
            content()
        }
        .padding(18)
        .background(bgElevated.opacity(0.72))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(strokeSubtle, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func tealPill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundColor(active ? Color(red: 0.04, green: 0.10, blue: 0.12) : .white.opacity(0.68))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(active ? accent : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Tab 0 - Host Dashboard (Balanced, Cohesive Darkroom Layout)
    private var hostDashboard: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 18) {
                // Left Column: Host Status + Smart Token + Permissions + Clash/TUN Bypass
                VStack(spacing: 16) {
                    card(title: "本机被控主机", icon: "antenna.radiowaves.left.and.right") {
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("6 位安全访问码 (PIN)")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.white.opacity(0.5))
                                Text(store.hostPin)
                                    .font(.system(size: 30, weight: .bold, design: .monospaced))
                                    .foregroundColor(accent)
                                    .tracking(4)
                            }
                            Spacer()
                            VStack(spacing: 8) {
                                Button {
                                    store.toggleHosting()
                                } label: {
                                    Label(store.isHosting ? "停止共享" : "开启被控服务", systemImage: store.isHosting ? "stop.fill" : "play.fill")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .frame(width: 132)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(store.isHosting ? .red : accent)
                                .controlSize(.regular)

                                Button("刷新访问码") { store.regeneratePin() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .frame(width: 132)
                            }
                        }

                        if !store.hostStatusMessage.isEmpty {
                            Text(store.hostStatusMessage)
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.55))
                        }

                        if let smartToken = ConnectionStringParser.buildSmartToken(
                            lanIP: store.lanIP,
                            tailscaleIP: store.tailscaleIP,
                            port: store.hostPort,
                            pin: store.hostPin
                        ) {
                            endpointRow(label: "一键连接口令（自动选路，已含 PIN）", value: smartToken)
                        }
                    }

                    card(title: "系统权限与代理直连", icon: "checkmark.shield") {
                        permissionRow(
                            title: "屏幕录制权限（画面串流）",
                            granted: store.hasScreenPermission,
                            pane: "Privacy_ScreenCapture"
                        )
                        permissionRow(
                            title: "辅助功能权限（键鼠操控）",
                            granted: store.hasAccessibilityPermission,
                            pane: "Privacy_Accessibility"
                        )

                        Divider().opacity(0.14)

                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: store.hasTunProxy ? "bolt.shield.fill" : "network")
                                .foregroundColor(store.hasTunProxy ? .orange : accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.hasTunProxy ? "检测到 Clash / TUN 代理网卡" : "已启用自动绕过系统代理直连")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(.white.opacity(0.9))
                                Text("开启 TUN 模式时建议放行 100.64.0.0/10 与局域网网段")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.white.opacity(0.48))
                            }
                            Spacer()
                            if store.hasTunProxy {
                                Button("一键自动配置 Clash 直连") {
                                    store.autoConfigureClashBypass()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.mini)

                                Button("复制规则") {
                                    store.copyToPasteboard(DeskCraftStore.clashDirectRulesSnippet, label: " Clash Verge 直连规则")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            } else {
                                Button("一键配置 Clash") {
                                    store.autoConfigureClashBypass()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)

                                Button("复制规则") {
                                    store.copyToPasteboard(DeskCraftStore.clashDirectRulesSnippet, label: " Clash Verge 直连规则")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }

                        if !store.clashFixResultMessage.isEmpty {
                            Text(store.clashFixResultMessage)
                                .font(.system(size: 10.5))
                                .foregroundColor(accent)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity)

                // Right Column: Scene Presets + Cohesive Ocean-Teal Controls + Clipboard Sync
                VStack(spacing: 16) {
                    card(title: "画质与省流控制（不断连热切换）", icon: "slider.horizontal.3") {
                        // 3 One-Click Scene Presets
                        VStack(alignment: .leading, spacing: 6) {
                            Text("快捷场景预设（默认 H.264 帧间压缩 + 静止零流量）")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.white.opacity(0.5))
                            HStack(spacing: 8) {
                                presetCard("极速省流", sub: "540p · 20fps · 1.5M", active: store.hostConfig.resolution == .p540 && store.hostConfig.maxBitrateMbps <= 2.0) {
                                    store.applyScenePreset(resolution: .p540, fps: 20, mbps: 1.5, name: "极速省流")
                                }
                                presetCard("办公均衡", sub: "720p · 30fps · 3M", active: store.hostConfig.resolution == .p720 && store.hostConfig.maxBitrateMbps <= 4.0) {
                                    store.applyScenePreset(resolution: .p720, fps: 30, mbps: 3.0, name: "办公均衡")
                                }
                                presetCard("高清丝滑", sub: "1080p · 60fps · 8M", active: store.hostConfig.resolution == .p1080 && store.hostConfig.fps == 60) {
                                    store.applyScenePreset(resolution: .p1080, fps: 60, mbps: 8.0, name: "高清丝滑")
                                }
                            }
                        }

                        // Resolution pills (Ocean-Teal, zero system blue clash)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("清晰度")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.white.opacity(0.5))
                            HStack(spacing: 3) {
                                ForEach(ResolutionPreset.allCases) { r in
                                    tealPill(r.label, active: store.hostConfig.resolution == r) {
                                        store.hostConfig.resolution = r
                                        store.applyHostConfigLive()
                                    }
                                }
                            }
                            .padding(3)
                            .background(bgInput)
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(strokeInput, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }

                        // FPS + Codec side by side
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("帧率上限")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.white.opacity(0.5))
                                HStack(spacing: 3) {
                                    ForEach([15, 30, 60], id: \.self) { f in
                                        tealPill("\(f) FPS", active: store.hostConfig.fps == f) {
                                            store.hostConfig.fps = f
                                            store.applyHostConfigLive()
                                        }
                                    }
                                }
                                .padding(3)
                                .background(bgInput)
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(strokeInput, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text("编码")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.white.opacity(0.5))
                                HStack(spacing: 3) {
                                    tealPill("H.264", active: store.hostConfig.codec == .h264) {
                                        store.hostConfig.codec = .h264
                                        store.applyHostConfigLive()
                                    }
                                    tealPill("JPEG", active: store.hostConfig.codec == .jpeg) {
                                        store.hostConfig.codec = .jpeg
                                        store.applyHostConfigLive()
                                    }
                                }
                                .padding(3)
                                .background(bgInput)
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(strokeInput, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                            .frame(width: 136)
                        }

                        // Smooth tickless continuous bandwidth slider
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("带宽上限")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.white.opacity(0.5))
                                Spacer()
                                Text(String(format: "%.1f Mbps", store.hostConfig.maxBitrateMbps))
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundColor(accent)
                            }
                            Slider(value: $store.hostConfig.maxBitrateMbps, in: 1.0...30.0) { editing in
                                if !editing {
                                    store.hostConfig.maxBitrateMbps = (store.hostConfig.maxBitrateMbps * 2).rounded() / 2
                                    store.applyHostConfigLive()
                                }
                            }
                            .tint(accent)
                        }
                    }

                    card(title: "双向剪贴板同步", icon: "doc.on.clipboard") {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("实时双向同步（防回环）")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(.white.opacity(0.9))
                                Text("任一侧复制文本 0.4 秒内自动同步到另一台设备")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.white.opacity(0.45))
                            }
                            Spacer()
                            Toggle("", isOn: $store.hostConfig.clipboardSync)
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .tint(accent)
                                .onChange(of: store.hostConfig.clipboardSync) { _ in
                                    store.applyHostConfigLive()
                                }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func presetCard(_ title: String, sub: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(active ? accent : .white.opacity(0.9))
                Text(sub)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.48))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(active ? accent.opacity(0.14) : bgInput)
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(active ? accent.opacity(0.6) : strokeInput, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func endpointRow(label: String, value: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 10.5)).foregroundColor(.white.opacity(0.48))
                Text(value).font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundColor(.white)
            }
            Spacer()
            Button {
                store.copyToPasteboard(value, label: label)
            } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(bgInput)
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(strokeInput, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    @ViewBuilder
    private func permissionRow(title: String, granted: Bool, pane: String) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(granted ? .green : .orange)
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.88))
            Spacer()
            if !granted {
                Button("去授权") { RemoteInputInjector.openPrivacySettings(pane: pane) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            } else {
                Text("已授权").font(.system(size: 11, weight: .semibold)).foregroundColor(.green)
            }
        }
    }

    // MARK: Tab 1 - Client Connection Dashboard
    private var clientDashboard: some View {
        ScrollView {
            VStack(spacing: 18) {
                card(title: "连接远程 DeskCraft 主机（支持粘贴一键连接口令）", icon: "bolt.horizontal.circle") {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("一键口令 / 主机 IP").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                            TextField("粘贴 http://IP:17900/?pin=xxxxxx 或直接填 IP", text: $store.connectHost)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(bgInput)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(strokeInput, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .onChange(of: store.connectHost) { newVal in
                                    if newVal.contains("://") || newVal.contains("?pin=") || newVal.contains(" ") {
                                        store.applySmartPaste(newVal)
                                    }
                                }
                                .onSubmit { store.connectToPeer() }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("端口").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                            TextField("17900", text: $store.connectPort)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .frame(width: 74)
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(bgInput)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(strokeInput, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("6 位访问码").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                            TextField("482910", text: $store.connectPin)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .frame(width: 100)
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(bgInput)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(strokeInput, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .onSubmit { store.connectToPeer() }
                        }
                        VStack {
                            Spacer().frame(height: 16)
                            HStack(spacing: 6) {
                                Button("粘贴口令直连") { store.pasteAndConnectFromClipboard() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.regular)
                                Button("立即连接") { store.connectToPeer() }
                                    .buttonStyle(.borderedProminent)
                                    .tint(accent)
                                    .controlSize(.regular)
                            }
                        }
                    }

                    if !client.statusText.isEmpty {
                        Text(client.statusText)
                            .font(.system(size: 11.5))
                            .foregroundColor(.orange)
                    }
                }

                HStack(alignment: .top, spacing: 18) {
                    card(title: "局域网自动发现 (\(store.discoveredPeers.count))", icon: "bonjour") {
                        if store.discoveredPeers.isEmpty {
                            Text("正在扫描局域网内开启 DeskCraft 主机的设备…")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.45))
                                .padding(.vertical, 10)
                        } else {
                            ForEach(store.discoveredPeers) { peer in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.name).font(.system(size: 12.5, weight: .semibold))
                                        Text("\(peer.host):\(String(peer.port))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.white.opacity(0.5))
                                    }
                                    Spacer()
                                    Button("填入地址") {
                                        store.connectHost = peer.host
                                        store.connectPort = "\(peer.port)"
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                                .padding(10)
                                .background(bgInput)
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)

                    card(title: "最近连接的设备 (\(store.savedPeers.count))", icon: "clock") {
                        if store.savedPeers.isEmpty {
                            Text("连接过的设备会自动保存在这里，方便下次一键重连。")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.45))
                                .padding(.vertical, 10)
                        } else {
                            ForEach(store.savedPeers) { peer in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.name).font(.system(size: 12.5, weight: .semibold))
                                        Text("\(peer.host):\(String(peer.port))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.white.opacity(0.5))
                                    }
                                    Spacer()
                                    Button("连接") {
                                        store.connectHost = peer.host
                                        store.connectPort = "\(peer.port)"
                                        store.connectPin = peer.lastPin
                                        store.connectToPeer()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(accent)
                                    .controlSize(.mini)
                                    Button {
                                        store.removeSavedPeer(peer.id)
                                    } label: {
                                        Image(systemName: "trash").font(.system(size: 10.5)).foregroundColor(.white.opacity(0.4))
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(10)
                                .background(bgInput)
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(20)
        }
    }

    // MARK: Connected Fullscreen Remote Desktop View
    private var connectedRemoteView: some View {
        ZStack(alignment: .top) {
            RemoteViewportNSView(
                frameImage: client.currentFrame,
                onMouse: { action, x, y, btn in
                    client.sendControl(ControlEnvelope(type: "input_mouse", x: x, y: y, button: btn, action: action))
                },
                onScroll: { dx, dy in
                    client.sendControl(ControlEnvelope(type: "input_scroll", deltaX: dx, deltaY: dy))
                },
                onKey: { keyCode, keyStr, jsCode, down, s, c, a, m in
                    client.sendControl(ControlEnvelope(type: "input_key", keyCode: keyCode, key: keyStr, code: jsCode, isDown: down, shift: s, ctrl: c, alt: a, meta: m))
                }
            )
            .ignoresSafeArea()

            // Floating Darkroom Telemetry & Live Control Bar
            HStack(spacing: 10) {
                Text(client.remoteHostName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)

                Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1, height: 14)

                Text("\(client.liveFPS) FPS")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(accent)
                Text("\(client.liveRTTMs) ms")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                Text(String(format: "%.1f Mbps", client.liveMbps))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))

                Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1, height: 14)

                Button("画质与带宽") { showClientQualityPopover.toggle() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .popover(isPresented: $showClientQualityPopover) {
                        clientQualityPopover
                    }

                Button(client.activeConfig.clipboardSync ? "📋 同步开" : "📋 同步关") {
                    var cfg = client.activeConfig
                    cfg.clipboardSync.toggle()
                    client.applyStreamConfig(cfg)
                    store.toast(cfg.clipboardSync ? "已开启双向剪贴板同步" : "已暂停剪贴板同步")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("推送剪贴板") { store.pushLocalClipboardNow() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                Button("断开") { client.disconnect() }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.76))
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
            .clipShape(Capsule())
            .padding(.top, 12)
        }
    }

    private var clientQualityPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("实时画质与带宽控制").font(.system(size: 13, weight: .bold))
            Picker("清晰度", selection: $client.activeConfig.resolution) {
                ForEach(ResolutionPreset.allCases) { r in Text(r.label).tag(r) }
            }
            Picker("帧率", selection: $client.activeConfig.fps) {
                Text("15 FPS").tag(15)
                Text("30 FPS").tag(30)
                Text("60 FPS").tag(60)
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("带宽上限").font(.system(size: 11.5))
                    Spacer()
                    Text(String(format: "%.1f Mbps", client.activeConfig.maxBitrateMbps))
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundColor(accent)
                }
                Slider(value: $client.activeConfig.maxBitrateMbps, in: 1.0...30.0, step: 0.5)
                    .tint(accent)
            }

            if client.remoteDisplays.count > 1 {
                Picker("显示器", selection: $client.activeConfig.displayIndex) {
                    ForEach(client.remoteDisplays) { d in
                        Text("\(d.name) (\(d.width)×\(d.height))").tag(d.index)
                    }
                }
            }

            HStack {
                Spacer()
                Button("应用设置") {
                    client.applyStreamConfig(client.activeConfig)
                    showClientQualityPopover = false
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

// MARK: - AppDelegate & Entrypoint

final class DeskCraftAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icns = Bundle.main.url(forResource: "DeskCraft", withExtension: "icns"),
           let img = NSImage(contentsOf: icns) {
            NSApplication.shared.applicationIconImage = img
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            DeskCraftStore.shared.stopHosting()
            DeskCraftStore.shared.client.disconnect()
        }
    }
}

struct DeskCraftApp: App {
    @NSApplicationDelegateAdaptor(DeskCraftAppDelegate.self) var appDelegate
    @ObservedObject private var store = DeskCraftStore.shared

    var body: some Scene {
        Window("DeskCraft", id: "main") {
            DeskCraftRootView(store: store, client: store.client)
        }
        .windowStyle(.titleBar)
    }
}

@main
enum DeskCraftEntry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--version") || args.contains("-v") {
            print("DeskCraft \(DESKCRAFT_VERSION)")
            return
        }
        if args.contains("--self-test") {
            runSelfTest()
            return
        }
        if let idx = args.firstIndex(of: "--probe-ws"), idx + 2 < args.count {
            let host = args[idx + 1]
            let port = UInt16(args[idx + 2]) ?? DESKCRAFT_DEFAULT_PORT
            let sema = DispatchSemaphore(value: 0)
            var resultMsg = "TIMEOUT"
            var exitCode: Int32 = 1
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 4
            let url = URL(string: "ws://\(host):\(port)/ws")!
            let task = URLSession(configuration: cfg).webSocketTask(with: url)
            task.resume()
            task.send(.string("{\"type\":\"ping\",\"ts\":1}")) { err in
                if let err {
                    resultMsg = "SEND_ERR: \(err.localizedDescription)"
                    sema.signal()
                } else {
                    resultMsg = "WS_HANDSHAKE_OK (no ATS block)"
                    exitCode = 0
                    sema.signal()
                }
            }
            _ = sema.wait(timeout: .now() + 5)
            task.cancel(with: .normalClosure, reason: nil)
            print("PROBE \(host):\(port) -> \(resultMsg)")
            exit(exitCode)
        }
        DeskCraftApp.main()
    }

    static func runSelfTest() {
        // 1. Binary video packet round-trip + H.264 keyframe packing
        let sps = Data([0x67, 0x4D, 0x40, 0x1F])
        let pps = Data([0x68, 0xEE, 0x3C, 0x80])
        let avcc = Data([0x00, 0x00, 0x00, 0x04, 0x65, 0x88, 0x84, 0x01])
        let packed = BinaryVideoPacket.packH264Keyframe(sps: sps, pps: pps, avcc: avcc)
        let pkt = BinaryVideoPacket(type: .h264Keyframe, width: 1920, height: 1080, timestampMs: 123456, payload: packed)
        let raw = pkt.encode()
        guard let dec = BinaryVideoPacket.decode(raw),
              dec.width == 1920, dec.height == 1080, dec.timestampMs == 123456,
              let unp = BinaryVideoPacket.unpackH264Keyframe(dec.payload),
              unp.sps == sps, unp.pps == pps, unp.avcc == avcc else {
            fputs("FAIL: binary packet round-trip\n", stderr)
            exit(1)
        }

        // 2. WebSocket RFC 6455 accept key & frame codec test (official RFC 6455 vector)
        let accept = WebSocketCodec.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==")
        guard accept == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" else {
            fputs("FAIL: RFC 6455 accept key mismatch: \(accept)\n", stderr)
            exit(1)
        }
        var wsBuf = WebSocketCodec.encodeFrame(opcode: 0x1, payload: Data("hello".utf8))
        if case .frame(let popped) = WebSocketCodec.popFrame(from: &wsBuf) {
            guard popped.fin && popped.opcode == 0x1 && popped.payload == Data("hello".utf8) && wsBuf.isEmpty else {
                fputs("FAIL: ws frame fields mismatch\n", stderr); exit(1)
            }
        } else {
            fputs("FAIL: ws popFrame\n", stderr)
            exit(1)
        }
        // Control frame > 125 bytes must be rejected
        var badPing = WebSocketCodec.encodeFrame(opcode: 0x9, payload: Data(repeating: 0x41, count: 126))
        if case .protocolError = WebSocketCodec.popFrame(from: &badPing) {
            // expected
        } else {
            fputs("FAIL: oversized ping not rejected\n", stderr); exit(1)
        }

        // 3. Real VideoToolbox H.264 hardware encoding test on a synthetic 640x360 pixel buffer
        let enc = H264HardwareEncoder()
        let sema = DispatchSemaphore(value: 0)
        var gotH264Packet = false
        enc.onEncodedPacket = { p in
            if p.type == .h264Keyframe && !p.payload.isEmpty {
                gotH264Packet = true
                sema.signal()
            }
        }
        enc.configure(width: 640, height: 360, fps: 30, maxBitrateMbps: 4.0)
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        guard status == kCVReturnSuccess, let pixelBuf = pb else { fputs("FAIL: pixelbuffer\n", stderr); exit(1) }
        enc.encode(pixelBuffer: pixelBuf, pts: CMTime(value: 1, timescale: 30))
        _ = sema.wait(timeout: .now() + 3.0)
        enc.flushAndInvalidate()
        guard gotH264Packet else { fputs("FAIL: VideoToolbox H.264 hardware encoder did not emit keyframe\n", stderr); exit(1) }

        // 4. Resolution preset math & JSON control round-trip
        let (tw, th) = ResolutionPreset.p720.targetSize(for: 2560, sourceHeight: 1440)
        guard tw == 1280 && th == 720 else { fputs("FAIL: res math\n", stderr); exit(1) }
        let env = ControlEnvelope(type: "clipboard_sync", text: "DeskCraft Clipboard Test")
        let envData = try! JSONEncoder().encode(env)
        let envBack = try! JSONDecoder().decode(ControlEnvelope.self, from: envData)
        guard envBack.text == "DeskCraft Clipboard Test" else { fputs("FAIL: clipboard json\n", stderr); exit(1) }

        // 5. Smart connection string parser test (with auto-route alt hosts)
        let p1 = ConnectionStringParser.parse("http://192.168.1.162:17900/?pin=300458&alt=100.79.14.34")
        guard p1?.host == "192.168.1.162" && p1?.altHosts == ["100.79.14.34"] && p1?.port == 17900 && p1?.pin == "300458" else {
            fputs("FAIL: smart parser url+pin+alt\n", stderr); exit(1)
        }
        let p2 = ConnectionStringParser.parse("http://100.79.14.34:17900/")
        guard p2?.host == "100.79.14.34" && p2?.port == 17900 && p2?.pin == nil else {
            fputs("FAIL: smart parser url\n", stderr); exit(1)
        }
        let p3 = ConnectionStringParser.parse("192.168.1.162:17900 482910")
        guard p3?.host == "192.168.1.162" && p3?.port == 17900 && p3?.pin == "482910" else {
            fputs("FAIL: smart parser space-sep\n", stderr); exit(1)
        }

        // 6. Clash Verge YAML merge self-test (isolated temp directory only!)
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskcraft_swift_clash_test_\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tmpMerge = tmpDir.appendingPathComponent("Merge.yaml")
        let sampleYAML = "tun:\n  enable: true\nprepend-rules:\n  - DOMAIN-SUFFIX,example.com,DIRECT\n"
        try! sampleYAML.write(to: tmpMerge, atomically: true, encoding: .utf8)
        let r1 = ClashVergeFixer.applyBypass(targetOverride: tmpMerge, dryRun: false)
        let r2 = ClashVergeFixer.applyBypass(targetOverride: tmpMerge, dryRun: false)
        let mergedText = try! String(contentsOf: tmpMerge, encoding: .utf8)
        guard r1.ok && r1.changed && r1.backupPath != nil && FileManager.default.fileExists(atPath: r1.backupPath!)
                && mergedText.contains("enable: true") && mergedText.contains("PROCESS-NAME,DropCraft,DIRECT")
                && mergedText.contains("100.64.0.0/10") && r2.ok && !r2.changed && r2.alreadyConfigured else {
            fputs("FAIL: ClashVergeFixer idempotent merge\n", stderr); exit(1)
        }

        print("SELF-TEST PASS: h264_hw_keyframe=true, ws_rfc6455=ok, ping_cap=ok, smart_parse=ok, clash_merge=ok, res_720p=\(tw)x\(th), clipboard_proto=ok")
    }
}
