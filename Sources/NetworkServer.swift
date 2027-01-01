import CoreGraphics
import CryptoKit
import Foundation
import Network

// MARK: - Network Interface Helper (LAN IP + Tailscale 100.64.0.0/10 Detection)

struct LocalNetworkAddresses {
    var lanIP: String?
    var tailscaleIP: String?
    var hasTunProxy: Bool = false

    static func detect() -> LocalNetworkAddresses {
        var lan: String?
        var ts: String?
        var hasTun = false
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return LocalNetworkAddresses() }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            if let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: cur.pointee.ifa_name)
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostBuf)
                    let parts = ip.split(separator: ".").compactMap { Int($0) }
                    guard parts.count == 4 else { ptr = cur.pointee.ifa_next; continue }
                    if parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127 {
                        ts = ip
                    } else if parts[0] == 198 && (parts[1] == 18 || parts[1] == 19) {
                        hasTun = true
                    } else if name.hasPrefix("en") &&
                                ((parts[0] == 192 && parts[1] == 168) ||
                                 (parts[0] == 10) ||
                                 (parts[0] == 172 && parts[1] >= 16 && parts[1] <= 31)) {
                        if lan == nil || name == "en0" {
                            lan = ip
                        }
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return LocalNetworkAddresses(lanIP: lan, tailscaleIP: ts, hasTunProxy: hasTun)
    }
}

// MARK: - RFC 6455 WebSocket Framing Helper

enum WebSocketCodec {
    static let magicGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    static func acceptKey(for clientKey: String) -> String {
        let combined = (clientKey.trimmingCharacters(in: .whitespacesAndNewlines) + magicGUID).data(using: .utf8)!
        let digest = Insecure.SHA1.hash(data: combined)
        return Data(digest).base64EncodedString()
    }

    static func encodeFrame(opcode: UInt8, payload: Data) -> Data {
        var out = Data(capacity: 10 + payload.count)
        out.append(0x80 | (opcode & 0x0F))
        let len = payload.count
        if len < 126 {
            out.append(UInt8(len))
        } else if len <= 65535 {
            out.append(126)
            var l16 = UInt16(len).bigEndian
            out.append(Data(bytes: &l16, count: 2))
        } else {
            out.append(127)
            var l64 = UInt64(len).bigEndian
            out.append(Data(bytes: &l64, count: 8))
        }
        out.append(payload)
        return out
    }

    struct DecodedFrame {
        var fin: Bool
        var opcode: UInt8
        var payload: Data
    }

    static let maxPayloadBytes: UInt64 = 32 * 1024 * 1024

    enum PopResult {
        case needMore
        case frame(DecodedFrame)
        case protocolError
    }

    /// Parses one complete WebSocket frame from buffer if available, consuming bytes from buffer.
    static func popFrame(from buffer: inout Data) -> PopResult {
        guard buffer.count >= 2 else { return .needMore }
        let base = buffer.startIndex
        let b0 = buffer[base]
        let b1 = buffer[base + 1]
        let fin = (b0 & 0x80) != 0
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var payloadLen = UInt64(b1 & 0x7F)
        var offset = 2

        if payloadLen == 126 {
            guard buffer.count >= offset + 2 else { return .needMore }
            payloadLen = UInt64(buffer.subdata(in: (base + offset)..<(base + offset + 2))
                .withUnsafeBytes { $0.load(as: UInt16.self).bigEndian })
            offset += 2
        } else if payloadLen == 127 {
            guard buffer.count >= offset + 8 else { return .needMore }
            payloadLen = buffer.subdata(in: (base + offset)..<(base + offset + 8))
                .withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
            offset += 8
        }

        if opcode >= 0x8 && (payloadLen > 125 || !fin) { return .protocolError }
        if payloadLen > maxPayloadBytes { return .protocolError }
        let maskLen = masked ? 4 : 0
        let totalLen = offset + maskLen + Int(payloadLen)
        guard buffer.count >= totalLen else { return .needMore }

        var payload = buffer.subdata(in: (base + offset + maskLen)..<(base + totalLen))
        if masked {
            let mask = [
                buffer[base + offset],
                buffer[base + offset + 1],
                buffer[base + offset + 2],
                buffer[base + offset + 3],
            ]
            let count = payload.count
            payload.withUnsafeMutableBytes { raw in
                guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in 0..<count {
                    bytes[i] ^= mask[i & 3]
                }
            }
        }
        buffer.removeFirst(totalLen)
        return .frame(DecodedFrame(fin: fin, opcode: opcode, payload: payload))
    }
}

// MARK: - Host Client Connection

final class HostPeerConnection: @unchecked Sendable {
    let id = UUID()
    let connection: NWConnection
    private let stateLock = NSLock()
    private var _isWebSocket = false
    private var _isAuthenticated = false
    private var didDisconnect = false
    var clientName: String = "Client"
    private var rxBuffer = Data()
    private var fragmentOpcode: UInt8? = nil
    private var fragmentBuffer = Data()
    private var isSendingVideo = false
    private var pendingVideoData: Data?
    private let sendLock = NSLock()

    var isWebSocket: Bool {
        get { stateLock.withLock { _isWebSocket } }
        set { stateLock.withLock { _isWebSocket = newValue } }
    }
    var isAuthenticated: Bool {
        get { stateLock.withLock { _isAuthenticated } }
        set { stateLock.withLock { _isAuthenticated = newValue } }
    }

    var onControlMessage: ((HostPeerConnection, ControlEnvelope) -> Void)?
    var onDisconnect: ((HostPeerConnection) -> Void)?

    init(connection: NWConnection) {
        self.connection = connection
    }

    private func fireDisconnectOnce() {
        let shouldFire = stateLock.withLock { () -> Bool in
            if didDisconnect { return false }
            didDisconnect = true
            return true
        }
        if shouldFire {
            onDisconnect?(self)
        }
    }

    func start(queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.fireDisconnectOnce()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop()
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                if self.rxBuffer.count + data.count > 32 * 1024 * 1024 {
                    self.connection.cancel()
                    self.fireDisconnectOnce()
                    return
                }
                self.rxBuffer.append(data)
                if !self.isWebSocket {
                    if self.rxBuffer.count > 16 * 1024 && self.rxBuffer.range(of: Data("\r\n\r\n".utf8)) == nil {
                        self.connection.cancel()
                        self.fireDisconnectOnce()
                        return
                    }
                    self.handleHTTPHandshake()
                } else {
                    self.handleWebSocketFrames()
                }
            }
            if isComplete || error != nil {
                self.connection.cancel()
                self.fireDisconnectOnce()
            } else {
                self.receiveLoop()
            }
        }
    }

    private func handleHTTPHandshake() {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = rxBuffer.range(of: separator) else { return }
        let headerData = rxBuffer.subdata(in: rxBuffer.startIndex..<range.lowerBound)
        rxBuffer.removeSubrange(rxBuffer.startIndex..<range.upperBound)

        guard let headerText = String(data: headerData, encoding: .utf8) else {
            connection.cancel()
            return
        }
        let lines = headerText.components(separatedBy: "\r\n")
        let reqLine = lines.first ?? ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        if headers["upgrade"]?.lowercased() == "websocket", let wsKey = headers["sec-websocket-key"] {
            let accept = WebSocketCodec.acceptKey(for: wsKey)
            let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            isWebSocket = true
            connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in })
            handleWebSocketFrames()
            return
        }

        // Serve built-in zero-CDN Web / PWA Control Client on GET /
        if reqLine.hasPrefix("GET ") {
            let body = Data(WebClientHTML.page.utf8)
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            var full = Data(resp.utf8)
            full.append(body)
            connection.send(content: full, completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
            })
        } else {
            connection.cancel()
        }
    }

    private func handleWebSocketFrames() {
        while true {
            switch WebSocketCodec.popFrame(from: &rxBuffer) {
            case .needMore:
                return
            case .protocolError:
                connection.cancel()
                fireDisconnectOnce()
                return
            case .frame(let frame):
                switch frame.opcode {
                case 0x8: // Close
                    connection.cancel()
                    fireDisconnectOnce()
                    return
                case 0x9: // Ping -> Pong (allowed mid-fragment per RFC 6455)
                    let pong = WebSocketCodec.encodeFrame(opcode: 0xA, payload: frame.payload)
                    connection.send(content: pong, completion: .contentProcessed { _ in })
                case 0xA: // Pong
                    break
                case 0x1, 0x2:
                    if frame.fin {
                        if frame.opcode == 0x1, let env = try? JSONDecoder().decode(ControlEnvelope.self, from: frame.payload) {
                            onControlMessage?(self, env)
                        }
                    } else {
                        fragmentOpcode = frame.opcode
                        fragmentBuffer = frame.payload
                    }
                case 0x0: // Continuation frame
                    if let op = fragmentOpcode {
                        if fragmentBuffer.count + frame.payload.count > 32 * 1024 * 1024 {
                            connection.cancel()
                            fireDisconnectOnce()
                            return
                        }
                        fragmentBuffer.append(frame.payload)
                        if frame.fin {
                            let full = fragmentBuffer
                            fragmentBuffer.removeAll(keepingCapacity: false)
                            fragmentOpcode = nil
                            if op == 0x1, let env = try? JSONDecoder().decode(ControlEnvelope.self, from: full) {
                                onControlMessage?(self, env)
                            }
                        }
                    }
                default:
                    break
                }
            }
        }
    }

    func sendControl(_ env: ControlEnvelope) {
        guard isWebSocket, let data = try? JSONEncoder().encode(env) else { return }
        let frame = WebSocketCodec.encodeFrame(opcode: 0x1, payload: data)
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    /// Backpressure-aware video frame sender: drops stale delta frames if client link is congested!
    func sendVideoFrame(_ packetData: Data, isKeyframe: Bool) {
        guard isWebSocket && isAuthenticated else { return }
        sendLock.lock()
        if isSendingVideo {
            // Keep latest keyframe or newest frame to prevent latency buildup
            if isKeyframe || pendingVideoData == nil {
                pendingVideoData = packetData
            }
            sendLock.unlock()
            return
        }
        isSendingVideo = true
        sendLock.unlock()
        transmitVideoLocked(packetData)
    }

    private func transmitVideoLocked(_ packetData: Data) {
        let frame = WebSocketCodec.encodeFrame(opcode: 0x2, payload: packetData)
        connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.sendLock.lock()
            if let next = self.pendingVideoData {
                self.pendingVideoData = nil
                self.sendLock.unlock()
                self.transmitVideoLocked(next)
            } else {
                self.isSendingVideo = false
                self.sendLock.unlock()
            }
        })
    }

    func close() {
        connection.cancel()
    }
}

// MARK: - DeskCraft Host Server (HTTP + WebSocket + Bonjour mDNS)

final class DeskCraftHostServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "io.github.mofinnear.deskcraft.server", qos: .userInteractive)
    private var peers: [UUID: HostPeerConnection] = [:]
    private let peerLock = NSLock()

    var onControlMessage: ((HostPeerConnection, ControlEnvelope) -> Void)?
    var onPeerCountChanged: ((Int) -> Void)?
    var onListenerFailed: ((String) -> Void)?

    func start(port: UInt16, serviceName: String) throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "DeskCraft", code: 2, userInfo: [NSLocalizedDescriptionKey: "无效端口号"])
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: nwPort)
        l.service = NWListener.Service(name: serviceName, type: "_deskcraft._tcp")
        l.stateUpdateHandler = { [weak self] state in
            if case .failed(let err) = state {
                self?.onListenerFailed?(err.localizedDescription)
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        l.start(queue: queue)
        self.listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
        peerLock.lock()
        let current = Array(peers.values)
        peers.removeAll()
        peerLock.unlock()
        for p in current { p.close() }
        onPeerCountChanged?(0)
    }

    private func accept(_ conn: NWConnection) {
        let peer = HostPeerConnection(connection: conn)
        peer.onControlMessage = { [weak self] p, env in
            self?.onControlMessage?(p, env)
        }
        peer.onDisconnect = { [weak self] p in
            guard let self else { return }
            self.peerLock.lock()
            self.peers.removeValue(forKey: p.id)
            let authedCount = self.peers.values.filter(\.isAuthenticated).count
            self.peerLock.unlock()
            self.onPeerCountChanged?(authedCount)
        }
        peerLock.lock()
        peers[peer.id] = peer
        peerLock.unlock()
        peer.start(queue: queue)
    }

    func notifyAuthChanged() {
        peerLock.lock()
        let count = peers.values.filter(\.isAuthenticated).count
        peerLock.unlock()
        onPeerCountChanged?(count)
    }

    func broadcastVideo(_ packet: BinaryVideoPacket) {
        let encoded = packet.encode()
        let isKey = (packet.type == .h264Keyframe || packet.type == .jpegFrame)
        peerLock.lock()
        let active = peers.values.filter(\.isAuthenticated)
        peerLock.unlock()
        for p in active {
            p.sendVideoFrame(encoded, isKeyframe: isKey)
        }
    }

    func broadcastControl(_ env: ControlEnvelope, excluding: UUID? = nil) {
        peerLock.lock()
        let active = peers.values.filter { $0.isAuthenticated && $0.id != excluding }
        peerLock.unlock()
        for p in active {
            p.sendControl(env)
        }
    }
}

// MARK: - Bonjour mDNS Peer Browser (Auto-Discover LAN Hosts)

final class LANPeerBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate, @unchecked Sendable {
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private var foundMap: [String: DiscoveredPeer] = [:]
    var onPeersUpdated: (([DiscoveredPeer]) -> Void)?

    func start() {
        browser.delegate = self
        browser.searchForServices(ofType: "_deskcraft._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
        resolving.removeAll()
        foundMap.removeAll()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 5.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        resolving.removeAll { $0 === service || $0.name == service.name }
        foundMap.removeValue(forKey: service.name)
        onPeersUpdated?(Array(foundMap.values).sorted { $0.name < $1.name })
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.removeAll { $0 === sender }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        defer { resolving.removeAll { $0 === sender } }
        guard let addresses = sender.addresses else { return }
        for addrData in addresses {
            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok: Bool = addrData.withUnsafeBytes { raw in
                guard let sa = raw.bindMemory(to: sockaddr.self).baseAddress else { return false }
                guard sa.pointee.sa_family == UInt8(AF_INET) else { return false }
                return getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0
            }
            if ok {
                let ip = String(cString: hostBuf)
                if !ip.hasPrefix("127.") {
                    foundMap[sender.name] = DiscoveredPeer(name: sender.name, host: ip, port: UInt16(max(1, sender.port)))
                    onPeersUpdated?(Array(foundMap.values).sorted { $0.name < $1.name })
                    break
                }
            }
        }
    }
}

// MARK: - Native DeskCraft WebSocket Client

@MainActor
final class DeskCraftClientSession: ObservableObject {
    @Published var isConnected: Bool = false
    @Published var statusText: String = ""
    @Published var remoteHostName: String = ""
    @Published var currentFrame: CGImage? = nil
    @Published var remoteDisplays: [DisplayDescriptor] = []
    @Published var activeConfig = StreamQualityConfig()
    @Published var liveFPS: Int = 0
    @Published var liveRTTMs: Int = 0
    @Published var liveMbps: Double = 0.0
    @Published var remoteClipboardPreview: String = ""

    private var wsTask: URLSessionWebSocketTask?
    private var sessionId = UUID()
    private var pendingFallbackHosts: [String] = []
    private var pendingPort: UInt16 = DESKCRAFT_DEFAULT_PORT
    private var pendingPin: String = ""
    private let decoder = H264HardwareDecoder()
    private var frameCounter = 0
    private var byteCounter = 0
    private var statsTimer: Timer?
    var onRemoteClipboard: ((String) -> Void)?

    func connectAuto(hosts: [String], port: UInt16, pin: String, initialConfig: StreamQualityConfig) {
        let cleaned = hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let first = cleaned.first else {
            statusText = "无效地址"
            return
        }
        pendingFallbackHosts = Array(cleaned.dropFirst())
        pendingPort = port
        pendingPin = pin
        connectSingle(host: first, port: port, pin: pin, initialConfig: initialConfig)
    }

    func connect(host: String, port: UInt16, pin: String, initialConfig: StreamQualityConfig) {
        connectAuto(hosts: [host], port: port, pin: pin, initialConfig: initialConfig)
    }

    private func connectSingle(host: String, port: UInt16, pin: String, initialConfig: StreamQualityConfig) {
        disconnect(clearFallbacks: false)
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "ws://\(cleanHost):\(port)/ws") else {
            statusText = "无效地址"
            return
        }
        statusText = "正在自动探测并连接 \(cleanHost):\(String(port))…"
        activeConfig = initialConfig
        let sid = UUID()
        sessionId = sid
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = pendingFallbackHosts.isEmpty ? 8 : 2.5
        // Bypass macOS System HTTP/SOCKS Proxy (Clash Verge / Surge) so direct LAN/Tailscale traffic never detours!
        cfg.connectionProxyDictionary = [:]
        let task = URLSession(configuration: cfg).webSocketTask(with: url)
        task.maximumMessageSize = 32 * 1024 * 1024
        wsTask = task
        task.resume()

        sendControl(ControlEnvelope(
            type: "auth",
            pin: pin,
            clientName: Host.current().localizedName ?? "DeskCraft Mac",
            config: initialConfig
        ))
        receiveLoop(task: task, sid: sid)
        startStatsTimer()
    }

    func disconnect(clearFallbacks: Bool = true) {
        sessionId = UUID()
        if clearFallbacks { pendingFallbackHosts.removeAll() }
        statsTimer?.invalidate()
        statsTimer = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        decoder.reset()
        isConnected = false
        currentFrame = nil
        liveFPS = 0
        liveMbps = 0
        liveRTTMs = 0
    }

    func sendControl(_ env: ControlEnvelope) {
        guard let task = wsTask, let data = try? JSONEncoder().encode(env),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    func applyStreamConfig(_ config: StreamQualityConfig) {
        activeConfig = config
        sendControl(ControlEnvelope(type: "stream_config", config: config))
    }

    func pushClipboard(_ text: String) {
        guard !text.isEmpty else { return }
        sendControl(ControlEnvelope(type: "clipboard_sync", text: text))
    }

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isConnected else { return }
                self.liveFPS = self.frameCounter
                self.liveMbps = Double(self.byteCounter * 8) / 1_000_000.0
                self.frameCounter = 0
                self.byteCounter = 0
                self.sendControl(ControlEnvelope(type: "ping", ts: UInt64(Date().timeIntervalSince1970 * 1000)))
            }
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask, sid: UUID) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    if let data = text.data(using: .utf8),
                       let env = try? JSONDecoder().decode(ControlEnvelope.self, from: data) {
                        Task { @MainActor in
                            guard self.sessionId == sid else { return }
                            self.handleControl(env)
                        }
                    }
                case .data(let data):
                    if let pkt = BinaryVideoPacket.decode(data) {
                        let byteCount = data.count
                        self.decoder.decode(packet: pkt) { cg in
                            Task { @MainActor in
                                guard self.sessionId == sid else { return }
                                self.currentFrame = cg
                                self.frameCounter += 1
                                self.byteCounter += byteCount
                            }
                        }
                    }
                @unknown default:
                    break
                }
                Task { @MainActor in
                    guard self.sessionId == sid else { return }
                    self.receiveLoop(task: task, sid: sid)
                }
            case .failure(let err):
                Task { @MainActor in
                    if self.sessionId == sid {
                        if !self.isConnected, !self.pendingFallbackHosts.isEmpty {
                            let nextHost = self.pendingFallbackHosts.removeFirst()
                            self.statusText = "当前线路不可达，自动切换至 \(nextHost)…"
                            self.connectSingle(host: nextHost, port: self.pendingPort, pin: self.pendingPin, initialConfig: self.activeConfig)
                        } else {
                            self.statusText = "连接已断开：\(err.localizedDescription)"
                            self.disconnect()
                        }
                    }
                }
            }
        }
    }

    private func handleControl(_ env: ControlEnvelope) {
        switch env.type {
        case "auth_ok":
            isConnected = true
            remoteHostName = env.hostName ?? "远程主机"
            if let cfg = env.config { activeConfig = cfg }
            if let ds = env.displays { remoteDisplays = ds }
            statusText = "已连接到 \(remoteHostName)"
        case "auth_fail":
            statusText = env.message ?? "访问码不正确"
            disconnect()
        case "pong":
            if let ts = env.ts {
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                if nowMs >= ts {
                    liveRTTMs = Int(min(99_999, max(1, nowMs - ts)))
                }
            }
        case "clipboard_sync":
            if let txt = env.text {
                remoteClipboardPreview = txt
                if activeConfig.clipboardSync {
                    onRemoteClipboard?(txt)
                }
            }
        case "stream_config":
            if let cfg = env.config { activeConfig = cfg }
        default:
            break
        }
    }
}
