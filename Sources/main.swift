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
    @Published var launchAtLogin: Bool = LaunchAgentManager.isEnabled()

    // Client connection form & peers
    @Published var connectInput: String = ""
    @Published var connectHost: String = ""
    @Published var connectAltHosts: [String] = []
    @Published var connectPort: String = "\(DESKCRAFT_DEFAULT_PORT)"
    @Published var connectPin: String = ""
    @Published var discoveredPeers: [DiscoveredPeer] = []
    @Published var savedPeers: [SavedPeer] = []
    @Published var trustedDevices: [TrustedDeviceRecord] = []
    @Published var statusToast: String? = nil

    let client = DeskCraftClientSession()
    let localDeviceId: String
    private let capture = ScreenCaptureEngine()
    private let server = DeskCraftHostServer()
    private let trustedStore = TrustedDeviceStore()
    private let clipboard = ClipboardSyncManager()
    private let lanBrowser = LANPeerBrowser()
    private var toastId = UUID()
    private var failedAuthAttempts: Int = 0
    private var authLockoutUntil: Date = .distantPast

    init() {
        if let existingId = UserDefaults.standard.string(forKey: "deskcraft.localDeviceId"),
           !existingId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.localDeviceId = existingId
        } else {
            let newId = UUID().uuidString.lowercased()
            UserDefaults.standard.set(newId, forKey: "deskcraft.localDeviceId")
            self.localDeviceId = newId
        }
        self.hostPin = Self.generateRandomPin()
        self.trustedDevices = trustedStore.list()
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

        client.onTrustTokenIssued = { [weak self] hostName, token in
            self?.handleTrustTokenIssued(hostName: hostName, token: token)
        }
        client.onAuthConnected = { [weak self] hostName in
            self?.handleAuthConnected(hostName: hostName)
        }
        client.onTrustTokenRejected = { [weak self] host, port in
            self?.handleTrustTokenRejected(host: host, port: port)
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

    func setLaunchAtLogin(_ enabled: Bool) {
        let res = LaunchAgentManager.setEnabled(enabled)
        launchAtLogin = LaunchAgentManager.isEnabled()
        if res.ok {
            toast(enabled ? "✅ \(res.message)" : res.message)
        } else {
            toast("❌ \(res.message)")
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
            hostStatusMessage = "端口启动失败：\(friendlyNetworkError(error))"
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
            let suppliedDeviceId = (env.deviceId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let suppliedToken = (env.trustToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let suppliedName = (env.clientName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let clientLabel = suppliedName.isEmpty ? "Client" : suppliedName

            // 1) Priority trusted-device verification (skips PIN & failure counter)
            if !suppliedDeviceId.isEmpty && !suppliedToken.isEmpty &&
                trustedStore.verify(deviceId: suppliedDeviceId, trustToken: suppliedToken) {
                peer.isAuthenticated = true
                peer.deviceId = suppliedDeviceId
                peer.clientName = clientLabel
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
                    trustedPaired: true,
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
                return
            }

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
                peer.deviceId = suppliedDeviceId
                peer.clientName = clientLabel
                server.notifyAuthChanged()
                if let reqCfg = env.config, reqCfg.codec != hostConfig.codec {
                    hostConfig.codec = reqCfg.codec
                    let updated = hostConfig
                    Task { await capture.updateConfigLive(updated) }
                }
                var issuedToken: String? = nil
                var paired: Bool? = nil
                if (env.trustDevice ?? true) && !suppliedDeviceId.isEmpty {
                    issuedToken = trustedStore.pair(deviceId: suppliedDeviceId, deviceName: clientLabel)
                    paired = true
                    self.trustedDevices = trustedStore.list()
                }
                peer.sendControl(ControlEnvelope(
                    type: "auth_ok",
                    hostName: Host.current().localizedName ?? "DeskCraft Mac",
                    ok: true,
                    trustToken: issuedToken,
                    trustedPaired: paired,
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
                let failMsg = (!suppliedToken.isEmpty && supplied.isEmpty)
                    ? "对方已取消信任，请重新粘贴连接口令"
                    : "访问码不正确，请核对主机上的 6 位 PIN"
                peer.sendControl(ControlEnvelope(type: "auth_fail", ok: false, message: failMsg))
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

        case "request_keyframe":
            guard peer.isAuthenticated else { return }
            capture.forceKeyframe()

        case "ping":
            guard peer.isAuthenticated else { return }
            peer.sendControl(ControlEnvelope(type: "pong", ts: env.ts))

        default:
            break
        }
    }

    // MARK: Client Connection & Saved Peers

    @discardableResult
    func copySmartToken() -> Bool {
        guard let token = ConnectionStringParser.buildSmartToken(
            lanIP: lanIP,
            tailscaleIP: tailscaleIP,
            port: hostPort,
            pin: hostPin
        ) else {
            toast("暂未检测到可用网络线路，请点右上角 ⚙️ 查看诊断")
            return false
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
        toast("已复制，发给对方粘贴即可")
        return true
    }

    func applySmartPaste(_ raw: String) {
        guard let parsed = ConnectionStringParser.parse(raw) else { return }
        connectHost = parsed.host
        connectAltHosts = parsed.altHosts
        if let p = parsed.port { connectPort = String(p) }
        if let pin = parsed.pin { connectPin = pin }
    }

    /// Handles "粘贴并连接": uses typed input if non-empty, otherwise reads clipboard.
    /// Returns `true` if a PIN is still needed so the UI can expand manual entry.
    @discardableResult
    func pasteOrConnectFromInput() -> Bool {
        let typed = connectInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw: String
        if !typed.isEmpty {
            raw = typed
        } else {
            guard let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !clip.isEmpty else {
                toast("剪贴板为空，请先复制对方发来的连接口令")
                return false
            }
            raw = clip
            connectInput = clip
        }
        applySmartPaste(raw)
        if !connectHost.isEmpty && !connectPin.isEmpty {
            connectToPeer()
            return false
        } else if !connectHost.isEmpty {
            toast("已识别地址，请补充 6 位访问码")
            return true
        } else {
            toast("无法识别连接口令，请检查格式或手动输入")
            return true
        }
    }

    func pasteAndConnectFromClipboard() {
        _ = pasteOrConnectFromInput()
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
        var hosts = [h]
        for alt in connectAltHosts where !hosts.contains(alt) { hosts.append(alt) }
        let existingPeer = matchingSavedPeer(hosts: hosts, port: p)
        let existingToken = (existingPeer?.isTrusted == true) ? existingPeer?.trustToken : nil
        guard !h.isEmpty, (!pin.isEmpty || !(existingToken ?? "").isEmpty) else {
            toast("请填写目标主机地址与 6 位访问码")
            return
        }
        client.connectAuto(
            hosts: hosts,
            port: p,
            pin: pin,
            initialConfig: hostConfig,
            deviceId: localDeviceId,
            trustToken: existingToken,
            trustDevice: true
        )
        savePeer(name: existingPeer?.name ?? h, host: h, hosts: hosts, port: p, pin: pin)
    }

    @discardableResult
    func connectSavedPeer(_ peer: SavedPeer) -> Bool {
        let hosts = peer.effectiveHosts
        guard !hosts.isEmpty else { return false }
        if peer.isTrusted == true, let tok = peer.trustToken, !tok.isEmpty {
            client.connectAuto(
                hosts: hosts,
                port: peer.port,
                pin: "",
                initialConfig: hostConfig,
                deviceId: localDeviceId,
                trustToken: tok,
                trustDevice: true
            )
            return true
        }
        connectHost = peer.host
        connectAltHosts = Array(hosts.dropFirst())
        connectPort = String(peer.port)
        connectPin = peer.lastPin
        let pin = peer.lastPin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pin.isEmpty else {
            toast("该设备尚未配对信任，请输入 6 位访问码")
            return false
        }
        connectToPeer()
        return true
    }

    func revokeTrustedDevice(_ deviceId: String) {
        let did = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trustedStore.revoke(deviceId: did) {
            trustedDevices = trustedStore.list()
            server.disconnectPeers(withDeviceId: did)
            toast("已取消对该设备的信任")
        }
    }

    private func matchingSavedPeer(hosts: [String], port: UInt16) -> SavedPeer? {
        let lowerSet = Set(hosts.map { $0.lowercased() })
        return savedPeers.first { p in
            p.port == port && p.effectiveHosts.contains { lowerSet.contains($0.lowercased()) }
        }
    }

    private func handleTrustTokenIssued(hostName: String, token: String) {
        let hosts = client.attemptedHosts.isEmpty ? [client.connectedHost].filter { !$0.isEmpty } : client.attemptedHosts
        let port = client.connectedPort
        let primary = client.connectedHost.isEmpty ? (hosts.first ?? "") : client.connectedHost
        guard !primary.isEmpty else { return }
        let cleanName = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = cleanName.isEmpty ? primary : cleanName
        savePeer(
            name: displayName,
            host: primary,
            hosts: hosts,
            port: port,
            pin: connectPin.trimmingCharacters(in: .whitespacesAndNewlines),
            trustToken: token,
            isTrusted: true
        )
        toast("🤝 已记住信任设备「\(displayName)」，下次可免密直连")
    }

    private func handleAuthConnected(hostName: String) {
        let hosts = client.attemptedHosts.isEmpty ? [client.connectedHost].filter { !$0.isEmpty } : client.attemptedHosts
        let port = client.connectedPort
        let primary = client.connectedHost.isEmpty ? (hosts.first ?? "") : client.connectedHost
        guard !primary.isEmpty else { return }
        let cleanName = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = matchingSavedPeer(hosts: hosts, port: port) {
            savePeer(
                name: cleanName.isEmpty ? existing.name : cleanName,
                host: primary,
                hosts: Array(Set(hosts + existing.effectiveHosts)),
                port: port,
                pin: existing.lastPin,
                trustToken: existing.trustToken,
                isTrusted: existing.isTrusted
            )
        }
    }

    private func handleTrustTokenRejected(host: String, port: UInt16) {
        let lower = host.lowercased()
        var changed = false
        for i in savedPeers.indices {
            if savedPeers[i].port == port && savedPeers[i].effectiveHosts.contains(where: { $0.lowercased() == lower }) {
                savedPeers[i].trustToken = nil
                savedPeers[i].isTrusted = false
                changed = true
            }
        }
        if changed {
            persistSavedPeers()
        }
        toast("⚠️ 对方已取消信任，请重新粘贴连接口令")
    }

    nonisolated static func sanitizePeer(_ peer: SavedPeer) -> SavedPeer? {
        let parsed = ConnectionStringParser.parse(peer.host)
        let cleanHost = (parsed?.host ?? peer.host).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return nil }
        let cleanPort = parsed?.port ?? (peer.port == 0 ? DESKCRAFT_DEFAULT_PORT : peer.port)
        let cleanPin = peer.lastPin.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleanName = peer.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.isEmpty
            || cleanName.contains("://")
            || cleanName.contains("/?pin=")
            || cleanName == peer.host {
            cleanName = cleanHost
        } else if let nameParsed = ConnectionStringParser.parse(cleanName),
                  cleanName.contains(":\(cleanPort)") || cleanName.contains("/") {
            cleanName = nameParsed.host
        }
        var cleanHosts: [String] = [cleanHost]
        for h in (peer.hosts ?? []) {
            let hp = ConnectionStringParser.parse(h)?.host ?? h
            let ch = hp.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ch.isEmpty && !cleanHosts.contains(ch) {
                cleanHosts.append(ch)
            }
        }
        let cleanTok = peer.trustToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasTrust = (peer.isTrusted == true) && (cleanTok?.isEmpty == false)
        return SavedPeer(
            id: peer.id,
            name: cleanName,
            host: cleanHost,
            hosts: cleanHosts,
            port: cleanPort,
            lastPin: cleanPin,
            trustToken: hasTrust ? cleanTok : nil,
            isTrusted: hasTrust ? true : nil
        )
    }

    nonisolated static func sanitizePeers(_ peers: [SavedPeer]) -> [SavedPeer] {
        var out: [SavedPeer] = []
        var seen = Set<String>()
        for p in peers {
            guard let clean = sanitizePeer(p) else { continue }
            let key = "\(clean.host.lowercased()):\(clean.port)"
            if seen.insert(key).inserted {
                out.append(clean)
            }
        }
        return Array(out.prefix(12))
    }

    private func loadSavedPeers() {
        guard let data = UserDefaults.standard.data(forKey: "deskcraft.savedPeers"),
              let decoded = try? JSONDecoder().decode([SavedPeer].self, from: data) else { return }
        let cleaned = Self.sanitizePeers(decoded)
        savedPeers = cleaned
        if cleaned != decoded, let encoded = try? JSONEncoder().encode(cleaned) {
            UserDefaults.standard.set(encoded, forKey: "deskcraft.savedPeers")
        }
    }

    private func persistSavedPeers() {
        if let data = try? JSONEncoder().encode(savedPeers) {
            UserDefaults.standard.set(data, forKey: "deskcraft.savedPeers")
        }
    }

    private func savePeer(
        name: String,
        host: String,
        hosts: [String]? = nil,
        port: UInt16,
        pin: String,
        trustToken: String? = nil,
        isTrusted: Bool? = nil
    ) {
        let candidate = SavedPeer(
            name: name,
            host: host,
            hosts: hosts,
            port: port,
            lastPin: pin,
            trustToken: trustToken,
            isTrusted: isTrusted
        )
        guard let clean = Self.sanitizePeer(candidate) else { return }
        let lowerHosts = Set(clean.effectiveHosts.map { $0.lowercased() })
        if let idx = savedPeers.firstIndex(where: {
            $0.port == clean.port && $0.effectiveHosts.contains { lowerHosts.contains($0.lowercased()) }
        }) {
            if !clean.lastPin.isEmpty {
                savedPeers[idx].lastPin = clean.lastPin
            }
            savedPeers[idx].host = clean.host
            var mergedHosts = clean.effectiveHosts
            for oldH in savedPeers[idx].effectiveHosts where !mergedHosts.contains(oldH) {
                mergedHosts.append(oldH)
            }
            savedPeers[idx].hosts = mergedHosts
            if clean.name != clean.host || savedPeers[idx].name.contains("://") {
                savedPeers[idx].name = clean.name
            }
            if let tok = clean.trustToken, !tok.isEmpty {
                savedPeers[idx].trustToken = tok
                savedPeers[idx].isTrusted = true
            }
            let updated = savedPeers.remove(at: idx)
            savedPeers.insert(updated, at: 0)
        } else {
            savedPeers.insert(clean, at: 0)
        }
        savedPeers = Self.sanitizePeers(savedPeers)
        persistSavedPeers()
    }

    func removeSavedPeer(_ id: UUID) {
        savedPeers.removeAll { $0.id == id }
        persistSavedPeers()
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

    @State private var showSettingsSheet: Bool = false
    @State private var showHelpSheet: Bool = false
    @State private var showManualInput: Bool = false
    @State private var showAdvancedQuality: Bool = false
    @State private var showGeekAddresses: Bool = false
    @State private var copiedTokenFeedback: Bool = false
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
        .frame(minWidth: 760, minHeight: 560)
        .sheet(isPresented: $showSettingsSheet) {
            settingsSheetView
        }
        .sheet(isPresented: $showHelpSheet) {
            helpSheetView
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refreshNetworkAndPermissions()
        }
    }

    // MARK: Top Bar
    private var topBar: some View {
        HStack(spacing: 12) {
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
                modeTab("让别人连我", icon: "desktopcomputer", active: store.mainTab == 0) {
                    store.mainTab = 0
                    store.refreshNetworkAndPermissions()
                }
                modeTab("我要连别人", icon: "rectangle.connected.to.line.below", active: store.mainTab == 1) {
                    store.mainTab = 1
                }
            }
            .padding(3)
            .background(bgInput)
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(strokeInput, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            Spacer()

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(store.isHosting ? Color.green : Color.white.opacity(0.28))
                        .frame(width: 7, height: 7)
                    Text(store.isHosting ? "共享中 · \(store.connectedClients) 已连" : "待机中")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(bgElevated.opacity(0.75))
                .clipShape(Capsule())

                Button {
                    showHelpSheet = true
                } label: {
                    Image(systemName: "questionmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.82))
                        .frame(width: 30, height: 30)
                        .background(bgElevated.opacity(0.75))
                        .overlay(Circle().stroke(strokeSubtle, lineWidth: 1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("常见问题")
                .accessibilityLabel("常见问题")

                Button {
                    store.refreshNetworkAndPermissions()
                    showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.82))
                        .frame(width: 30, height: 30)
                        .background(bgElevated.opacity(0.75))
                        .overlay(Circle().stroke(strokeSubtle, lineWidth: 1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("设置")
                .accessibilityLabel("设置")
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 50)
        .background(bgChrome)
    }

    @ViewBuilder
    private func modeTab(_ title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 12, weight: active ? .semibold : .medium))
            }
            .foregroundColor(active ? Color(red: 0.04, green: 0.09, blue: 0.11) : .white.opacity(0.62))
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(active ? accent : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func card<Content: View>(title: String? = nil, icon: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                HStack(spacing: 7) {
                    if let icon {
                        Image(systemName: icon).font(.system(size: 12.5, weight: .semibold)).foregroundColor(accent)
                    }
                    Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundColor(.white)
                    Spacer()
                }
            }
            content()
        }
        .padding(20)
        .background(bgElevated.opacity(0.76))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(strokeSubtle, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .buttonStyle(.plain)
    }

    // MARK: Tab 0 - Host Dashboard (Minimal Single Column, maxWidth 460)
    private var hostDashboard: some View {
        let smartToken = ConnectionStringParser.buildSmartToken(
            lanIP: store.lanIP,
            tailscaleIP: store.tailscaleIP,
            port: store.hostPort,
            pin: store.hostPin
        )
        let missingPermPane = !store.hasScreenPermission ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        let permPrompt: String = {
            if !store.hasScreenPermission && !store.hasAccessibilityPermission {
                return "需要开启「屏幕录制」与「辅助功能」权限才能共享屏幕"
            } else if !store.hasScreenPermission {
                return "需要开启「屏幕录制」权限才能共享屏幕"
            } else {
                return "需要开启「辅助功能」权限才能远程操控键鼠"
            }
        }()

        return ScrollView {
            VStack(spacing: 14) {
                if !store.hasScreenPermission || !store.hasAccessibilityPermission {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.orange)
                        Text(permPrompt)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(2)
                        Spacer()
                        Button("去授权") {
                            RemoteInputInjector.openPrivacySettings(pane: missingPermPane)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.orange.opacity(0.35), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                card {
                    VStack(spacing: 20) {
                        // Focus 1: Big 6-digit PIN + small refresh button
                        VStack(spacing: 8) {
                            Text("本机 6 位访问码")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.white.opacity(0.55))

                            HStack(spacing: 10) {
                                Text(store.hostPin)
                                    .font(.system(size: 36, weight: .bold, design: .monospaced))
                                    .foregroundColor(accent)
                                    .tracking(6)

                                Button {
                                    store.regeneratePin()
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.7))
                                        .frame(width: 28, height: 28)
                                        .background(bgInput)
                                        .overlay(Circle().stroke(strokeInput, lineWidth: 1))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .help("刷新访问码")
                                .accessibilityLabel("刷新访问码")
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)

                        // Focus 2: Primary Start / Stop Sharing Button
                        Button {
                            store.toggleHosting()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: store.isHosting ? "stop.fill" : "play.fill")
                                    .font(.system(size: 13, weight: .bold))
                                Text(store.isHosting ? "停止共享" : "开始共享屏幕")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(store.isHosting ? .red : accent)
                        .controlSize(.large)

                        // Focus 3: Minimal Friendly Capsule + Copy Connection Token Button
                        VStack(spacing: 10) {
                            HStack(spacing: 6) {
                                Image(systemName: smartToken != nil ? "checkmark.circle.fill" : "wifi.exclamationmark")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(smartToken != nil ? .green : .orange)
                                Text(smartToken != nil ? "已就绪 · 自动优选局域网与异地线路" : "暂未检测到局域网或异地网络")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(.white.opacity(0.75))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(bgInput)
                            .overlay(Capsule().stroke(strokeInput, lineWidth: 1))
                            .clipShape(Capsule())

                            Button {
                                if store.copySmartToken() {
                                    copiedTokenFeedback = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                        copiedTokenFeedback = false
                                    }
                                }
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: copiedTokenFeedback ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Text(copiedTokenFeedback ? "已复制，发给对方粘贴即可" : "复制连接口令")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .disabled(smartToken == nil)
                        }
                    }
                }
            }
            .frame(maxWidth: 460)
            .padding(.horizontal, 20)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Tab 1 - Client Connection Dashboard (Minimal Single Column, maxWidth 560)
    private var clientDashboard: some View {
        ScrollView {
            VStack(spacing: 16) {
                card(title: "连接对方电脑", icon: "bolt.horizontal.circle") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            TextField("粘贴对方发来的连接口令", text: $store.connectInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(bgInput)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(strokeInput, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .onSubmit {
                                    if store.pasteOrConnectFromInput() {
                                        showManualInput = true
                                    }
                                }

                            Button {
                                if store.pasteOrConnectFromInput() {
                                    showManualInput = true
                                }
                            } label: {
                                Text("粘贴并连接")
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(accent)
                            .controlSize(.large)
                        }

                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showManualInput.toggle()
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: showManualInput ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("手动输入地址")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundColor(.white.opacity(0.62))
                        }
                        .buttonStyle(.plain)

                        if showManualInput {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("主机 IP").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                                    TextField("192.168.1.100", text: $store.connectHost)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                        .background(bgInput)
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(strokeInput, lineWidth: 1))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    Text("端口").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                                    TextField("17900", text: $store.connectPort)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .frame(width: 78)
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
                                        .frame(width: 96)
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                        .background(bgInput)
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(strokeInput, lineWidth: 1))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .onSubmit { store.connectToPeer() }
                                }

                                VStack {
                                    Spacer().frame(height: 16)
                                    Button("连接") { store.connectToPeer() }
                                        .buttonStyle(.borderedProminent)
                                        .tint(accent)
                                        .controlSize(.regular)
                                }
                            }
                            .padding(.top, 2)
                        }

                        if !client.statusText.isEmpty {
                            Text(client.statusText)
                                .font(.system(size: 11.5))
                                .foregroundColor(.orange)
                        }
                    }
                }

                card(title: "附近设备 (\(store.discoveredPeers.count))", icon: "bonjour") {
                    if store.discoveredPeers.isEmpty {
                        Text("正在搜寻同一局域网内的 DeskCraft 设备…")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.45))
                            .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(store.discoveredPeers) { peer in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.name)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundColor(.white)
                                        Text("\(peer.host):\(String(peer.port))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.white.opacity(0.5))
                                    }
                                    Spacer()
                                    Button("填入地址") {
                                        store.connectHost = peer.host
                                        store.connectPort = String(peer.port)
                                        showManualInput = true
                                        store.toast("已填入 \(peer.name)，请输入 6 位访问码")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(10)
                                .background(bgInput)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }
                }

                card(title: "最近连接 (\(store.savedPeers.count))", icon: "clock") {
                    if store.savedPeers.isEmpty {
                        Text("连接过的设备会保存在这里，下次点一下就能连。")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.45))
                            .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(store.savedPeers) { peer in
                                let isPaired = (peer.isTrusted == true) && !(peer.trustToken ?? "").isEmpty
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(peer.name)
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundColor(.white)
                                            if isPaired {
                                                Text("免密直连")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundColor(Color(red: 0.20, green: 0.85, blue: 0.52))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green.opacity(0.16))
                                                    .overlay(Capsule().stroke(Color.green.opacity(0.35), lineWidth: 1))
                                                    .clipShape(Capsule())
                                            }
                                        }
                                        Text("\(peer.effectiveHosts.joined(separator: " · ")):\(String(peer.port))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.white.opacity(0.5))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button(isPaired ? "免密直连" : "连接") {
                                        if !store.connectSavedPeer(peer) {
                                            showManualInput = true
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(accent)
                                    .controlSize(.small)
                                    Button {
                                        store.removeSavedPeer(peer.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 11))
                                            .foregroundColor(.white.opacity(0.42))
                                            .padding(4)
                                    }
                                    .buttonStyle(.plain)
                                    .help("删除记录")
                                }
                                .padding(10)
                                .background(bgInput)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Settings Sheet (.sheet)
    // MARK: Help Sheet (?)
    private var helpSheetView: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "questionmark.circle.fill").foregroundColor(accent)
                    Text("常见问题与小贴士")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                }
                Spacer()
                Button("知道了") { showHelpSheet = false }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(accent)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(bgChrome)

            Rectangle().fill(strokeSubtle).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    helpCard(
                        icon: "keyboard",
                        title: "打字突然变成组合键（如按 U 变 Command+U）？",
                        body: "DeskCraft 已内置防卡键保护：切窗、失焦、关闭程序或断线都会自动松开 Ctrl / Command / Alt / Shift。若偶发异常，轻按一下 Ctrl 键即可瞬间恢复。"
                    )
                    helpCard(
                        icon: "wifi.exclamationmark",
                        title: "连不上或画面卡顿怎么办？",
                        body: "请确认两台电脑在同一局域网或都已开启异地组网 (Tailscale)。如果开了加速/代理软件导致连不上或绕路，点设置一键修复即可恢复高速直连。"
                    )
                    helpCard(
                        icon: "sparkles",
                        title: "画面不够清晰或想更省流量？",
                        body: "默认已开启「办公均衡 + 局部省流」（静止画面零流量）。在「⚙️ 设置」里可随时无感切换流畅优先或清晰优先。"
                    )
                    helpCard(
                        icon: "power",
                        title: "人不在家，电脑重启后怎么自动上线？",
                        body: "在「⚙️ 设置」里打开「开机自动启动」即可。Mac 主机建议在系统设置中开启“断电后自动启动”并关闭文件保险箱。"
                    )
                }
                .padding(20)
            }
        }
        .frame(width: 480, height: 420)
        .background(bgCanvas)
        .preferredColorScheme(.dark)
    }

    private func helpCard(icon: String, title: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(accent)
                .frame(width: 24, height: 24)
                .background(accent.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white)
                Text(body)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.68))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(bgChrome)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(strokeSubtle, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var settingsSheetView: some View {
        let fullToken = ConnectionStringParser.buildSmartToken(
            lanIP: store.lanIP,
            tailscaleIP: store.tailscaleIP,
            port: store.hostPort,
            pin: store.hostPin
        )
        return VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "gearshape.fill").foregroundColor(accent)
                    Text("设置")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                }
                Spacer()
                Button("完成") { showSettingsSheet = false }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(bgChrome)

            Rectangle().fill(strokeSubtle).frame(height: 1)

            ScrollView {
                VStack(spacing: 16) {
                    // 1. 画质与省流
                    card(title: "画质与省流", icon: "slider.horizontal.3") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                presetCard(
                                    "流畅优先",
                                    sub: "540p · 20fps · 1.5M",
                                    active: store.hostConfig.resolution == .p540 && store.hostConfig.fps <= 20 && store.hostConfig.maxBitrateMbps <= 2.0
                                ) {
                                    store.applyScenePreset(resolution: .p540, fps: 20, mbps: 1.5, name: "流畅优先")
                                }
                                presetCard(
                                    "办公均衡（推荐）",
                                    sub: "720p · 30fps · 3M",
                                    active: store.hostConfig.resolution == .p720 && store.hostConfig.fps == 30 && abs(store.hostConfig.maxBitrateMbps - 3.0) < 0.6
                                ) {
                                    store.applyScenePreset(resolution: .p720, fps: 30, mbps: 3.0, name: "办公均衡")
                                }
                                presetCard(
                                    "清晰优先",
                                    sub: "1080p · 60fps · 8M",
                                    active: store.hostConfig.resolution == .p1080 && store.hostConfig.fps == 60 && store.hostConfig.maxBitrateMbps >= 6.0
                                ) {
                                    store.applyScenePreset(resolution: .p1080, fps: 60, mbps: 8.0, name: "清晰优先")
                                }
                            }

                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    showAdvancedQuality.toggle()
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: showAdvancedQuality ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("高级画质微调")
                                        .font(.system(size: 12, weight: .medium))
                                }
                                .foregroundColor(.white.opacity(0.65))
                            }
                            .buttonStyle(.plain)

                            if showAdvancedQuality {
                                VStack(alignment: .leading, spacing: 12) {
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
                                        .frame(width: 140)
                                    }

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
                                .padding(.top, 2)
                            }
                        }
                    }

                    // 2. 剪贴板
                    card(title: "剪贴板", icon: "doc.on.clipboard") {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("两台电脑互通复制粘贴")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(.white.opacity(0.92))
                                Text("复制文本后自动同步到另一台设备（默认开启）")
                                    .font(.system(size: 11))
                                    .foregroundColor(.white.opacity(0.48))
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

                    // 3. 启动与系统
                    card(title: "启动与系统", icon: "power") {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("开机自动启动")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(.white.opacity(0.92))
                                Text("登录 macOS 时自动启动 DeskCraft（~/Library/LaunchAgents）")
                                    .font(.system(size: 11))
                                    .foregroundColor(.white.opacity(0.48))
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { store.launchAtLogin },
                                set: { store.setLaunchAtLogin($0) }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .tint(accent)
                        }
                    }

                    // 4. 已信任的电脑
                    card(title: "已信任的电脑 (\(store.trustedDevices.count))", icon: "checkmark.shield") {
                        if store.trustedDevices.isEmpty {
                            Text("暂无已信任的设备。对方首次输入 6 位访问码连入本机后会自动配对，之后可免口令直连；你随时可以在这里一键撤销。")
                                .font(.system(size: 11.5))
                                .foregroundColor(.white.opacity(0.5))
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(store.trustedDevices) { dev in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(dev.deviceName)
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundColor(.white)
                                            Text("配对于 \(Self.formatPairedTime(dev.pairedAt)) · ID \(String(dev.deviceId.prefix(8)))")
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundColor(.white.opacity(0.48))
                                        }
                                        Spacer()
                                        Button("取消信任") {
                                            store.revokeTrustedDevice(dev.deviceId)
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(.red)
                                        .controlSize(.small)
                                    }
                                    .padding(10)
                                    .background(bgInput)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                        }
                    }

                    // 5. 网络与代理（连不上？点此诊断）
                    card(title: "网络与代理（连不上？点此诊断）", icon: "network") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(alignment: .center, spacing: 8) {
                                Image(systemName: store.hasTunProxy ? "bolt.shield.fill" : "checkmark.shield")
                                    .foregroundColor(store.hasTunProxy ? .orange : accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.hasTunProxy ? "检测到代理软件正在接管网络" : "已启用自动绕过系统代理直连")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.9))
                                    Text("若开了代理软件导致连不上，可点设置一键修复直连")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(.white.opacity(0.48))
                                }
                                Spacer()
                            }

                            HStack(spacing: 8) {
                                Button("一键配置 Clash 直连") {
                                    store.autoConfigureClashBypass()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(store.hasTunProxy ? .orange : accent)
                                .controlSize(.small)

                                Button("复制通用直连规则") {
                                    store.copyToPasteboard(DeskCraftStore.clashDirectRulesSnippet, label: "通用直连规则")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            if !store.clashFixResultMessage.isEmpty {
                                Text(store.clashFixResultMessage)
                                    .font(.system(size: 11))
                                    .foregroundColor(accent)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().opacity(0.14)

                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    showGeekAddresses.toggle()
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: showGeekAddresses ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("查看本机完整连接地址（给极客看）")
                                        .font(.system(size: 12, weight: .medium))
                                }
                                .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)

                            if showGeekAddresses {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("局域网 IP：\(store.lanIP ?? "未检测到")   ·   异地组网 IP：\(store.tailscaleIP ?? "未检测到")   ·   端口：\(String(store.hostPort))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.65))
                                    if let fullToken {
                                        endpointRow(label: "完整连接口令", value: fullToken)
                                    }
                                }
                            }

                            Divider().opacity(0.14)

                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("系统权限复查")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.85))
                                    Spacer()
                                    Button("重新检测") {
                                        store.refreshNetworkAndPermissions()
                                        store.toast("已刷新网络与权限状态")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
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
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .background(bgCanvas)
        .frame(width: 540, height: 590)
        .preferredColorScheme(.dark)
    }

    private static func formatPairedTime(_ unixSec: UInt64) -> String {
        let dt = Date(timeIntervalSince1970: TimeInterval(unixSec))
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.string(from: dt)
    }

    @ViewBuilder
    private func presetCard(_ title: String, sub: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(active ? accent : .white.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(sub)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(active ? accent.opacity(0.14) : bgInput)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(active ? accent.opacity(0.65) : strokeInput, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func endpointRow(label: String, value: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 10.5)).foregroundColor(.white.opacity(0.48))
                Text(value)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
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

        // 6. Dirty SavedPeer sanitization test
        let dirtyPeers = [
            SavedPeer(name: "http://100.79.14.34:17900/", host: "http://100.79.14.34:17900/:17900", port: 17900, lastPin: "123456"),
            SavedPeer(name: "100.79.14.34:17900", host: "100.79.14.34", port: 17900, lastPin: "123456"),
            SavedPeer(name: "办公室主机", host: "192.168.1.50:17900/?pin=654321", port: 17900, lastPin: "654321")
        ]
        let cleanedPeers = DeskCraftStore.sanitizePeers(dirtyPeers)
        guard cleanedPeers.count == 2,
              cleanedPeers[0].host == "100.79.14.34", cleanedPeers[0].port == 17900, cleanedPeers[0].name == "100.79.14.34",
              cleanedPeers[1].host == "192.168.1.50", cleanedPeers[1].port == 17900, cleanedPeers[1].name == "办公室主机" else {
            fputs("FAIL: dirty saved peer sanitization\n", stderr); exit(1)
        }

        // 7. Clash Verge YAML merge self-test (isolated temp directory only!)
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

        // 8. LaunchAgent plist generation self-test (isolated temp directory only!)
        let tmpPlist = tmpDir.appendingPathComponent("io.github.mofinnear.deskcraft.plist")
        let enableRes = LaunchAgentManager.setEnabled(true, plistOverride: tmpPlist)
        let plistContent = (try? String(contentsOf: tmpPlist, encoding: .utf8)) ?? ""
        let enabledAfterWrite = LaunchAgentManager.isEnabled(plistOverride: tmpPlist)
        let disableRes = LaunchAgentManager.setEnabled(false, plistOverride: tmpPlist)
        let enabledAfterRemove = LaunchAgentManager.isEnabled(plistOverride: tmpPlist)
        guard enableRes.ok && enabledAfterWrite
                && plistContent.contains("io.github.mofinnear.deskcraft")
                && plistContent.contains("/Applications/DeskCraft.app/Contents/MacOS/DeskCraft")
                && plistContent.contains("<key>RunAtLoad</key>")
                && disableRes.ok && !enabledAfterRemove else {
            fputs("FAIL: LaunchAgentManager temp plist test\n", stderr); exit(1)
        }

        // 9. RemoteInputInjector modifier sticky-key sync self-test (no CGEvent posted!)
        RemoteInputInjector.clearModifierTracking()
        defer { RemoteInputInjector.clearModifierTracking() }
        let modDown = RemoteInputInjector.syncModifierState(vk: 55, isDown: true, shift: false, ctrl: false, alt: false, meta: true)
        let modDownCtrl = RemoteInputInjector.syncModifierState(vk: 59, isDown: true, shift: false, ctrl: true, alt: false, meta: true)
        let snap1 = RemoteInputInjector.activeModifiersSnapshot()
        let staleRelease = RemoteInputInjector.syncModifierState(vk: 32, isDown: true, shift: false, ctrl: true, alt: false, meta: false)
        let snap2 = RemoteInputInjector.activeModifiersSnapshot()
        guard modDown.isEmpty && modDownCtrl.isEmpty
                && snap1 == Set([55, 59])
                && staleRelease == [55]
                && snap2 == Set([59]) else {
            fputs("FAIL: RemoteInputInjector modifier sync\n", stderr); exit(1)
        }

        // 10. TrustedDeviceStore pair, verify, disk hash-only check, and revoke (isolated temp dir!)
        let tmpTrustFile = tmpDir.appendingPathComponent("trusted_devices.json")
        let tStore = TrustedDeviceStore(storageURL: tmpTrustFile)
        let issuedTok = tStore.pair(deviceId: "test-dev-mac", deviceName: "Test MacBook")
        let diskRaw = (try? String(contentsOf: tmpTrustFile, encoding: .utf8)) ?? ""
        let tStoreReloaded = TrustedDeviceStore(storageURL: tmpTrustFile)
        guard issuedTok.count == 64
                && tStore.verify(deviceId: "test-dev-mac", trustToken: issuedTok)
                && !tStore.verify(deviceId: "test-dev-mac", trustToken: "wrong")
                && !diskRaw.contains(issuedTok)
                && diskRaw.contains(TrustedDeviceStore.sha256Hex(issuedTok))
                && tStoreReloaded.verify(deviceId: "test-dev-mac", trustToken: issuedTok)
                && tStoreReloaded.list().count == 1
                && tStoreReloaded.revoke(deviceId: "test-dev-mac")
                && !tStoreReloaded.verify(deviceId: "test-dev-mac", trustToken: issuedTok)
                && tStoreReloaded.list().isEmpty else {
            fputs("FAIL: TrustedDeviceStore pair/verify/revoke\n", stderr); exit(1)
        }

        // 11. Friendly network error translation self-test
        let eTimeout = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [NSLocalizedDescriptionKey: "The request timed out."])
        let eReset = NSError(domain: NSPOSIXErrorDomain, code: 54, userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"])
        let eRefused = NSError(domain: NSURLErrorDomain, code: -1004, userInfo: [NSLocalizedDescriptionKey: "Could not connect to the server."])
        let eInUse = NSError(domain: NSPOSIXErrorDomain, code: 48, userInfo: [NSLocalizedDescriptionKey: "Address already in use"])
        guard friendlyNetworkError(eTimeout).contains("连接超时"),
              friendlyNetworkError(eReset).contains("对方中断了连接"),
              friendlyNetworkError(eRefused).contains("对方未开启共享服务"),
              friendlyNetworkError(eInUse).contains("服务端口被占用") else {
            fputs("FAIL: friendlyNetworkError mapping\n", stderr); exit(1)
        }

        print("SELF-TEST PASS: h264_hw_keyframe=true, ws_rfc6455=ok, ping_cap=ok, smart_parse=ok, peer_sanitize=ok, clash_merge=ok, launch_plist=ok, modifier_sync=ok, trust_pair=ok, friendly_err=ok, res_720p=\(tw)x\(th), clipboard_proto=ok")
    }
}
