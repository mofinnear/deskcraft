import Foundation

let DESKCRAFT_VERSION = "1.5.1"
let DESKCRAFT_DEFAULT_PORT: UInt16 = 17900
let DESKCRAFT_FRAME_MAGIC: UInt8 = 0xDC

// MARK: - Stream Quality & Bandwidth Settings (User-Controllable Live)

enum ResolutionPreset: String, CaseIterable, Identifiable, Codable {
    case original = "original"
    case p1080 = "1080p"
    case p720 = "720p"
    case p540 = "540p"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "原画 (100%)"
        case .p1080: return "超清 1080p"
        case .p720: return "高清 720p"
        case .p540: return "省流 540p"
        }
    }

    var maxHeight: Int? {
        switch self {
        case .original: return nil
        case .p1080: return 1080
        case .p720: return 720
        case .p540: return 540
        }
    }

    func targetSize(for sourceWidth: Int, sourceHeight: Int) -> (Int, Int) {
        let sw = max(2, sourceWidth)
        let sh = max(2, sourceHeight)
        guard let maxH = maxHeight, sh > maxH else {
            return ((sw / 2) * 2, (sh / 2) * 2)
        }
        let scale = Double(maxH) / Double(sh)
        let tw = max(2, (Int(Double(sw) * scale) / 2) * 2)
        let th = max(2, (maxH / 2) * 2)
        return (tw, th)
    }
}

enum VideoCodecMode: String, CaseIterable, Identifiable, Codable {
    case h264 = "h264"
    case jpeg = "jpeg"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .h264: return "H.264 硬件加速"
        case .jpeg: return "兼容帧模式 (JPEG)"
        }
    }
}

struct StreamQualityConfig: Codable, Equatable {
    var resolution: ResolutionPreset = .p720
    var fps: Int = 30                  // 15, 30, 60
    var maxBitrateMbps: Double = 3.0   // 1.0 .. 30.0 Mbps
    var codec: VideoCodecMode = .h264
    var jpegQuality: Double = 0.72     // 0.3 .. 0.95 (used in JPEG fallback)
    var clipboardSync: Bool = true
    var displayIndex: Int = 0
}

// MARK: - Binary Video Frame Wire Format (Zero-JSON Overhead)

enum BinaryFrameType: UInt8 {
    case h264Keyframe = 0x01 // [2B spsLen][SPS][2B ppsLen][PPS][AVCC payload]
    case h264Delta = 0x02    // [AVCC payload]
    case jpegFrame = 0x03    // [Raw JPEG bytes]
}

struct BinaryVideoPacket {
    var type: BinaryFrameType
    var width: UInt32
    var height: UInt32
    var timestampMs: UInt64
    var payload: Data

    func encode() -> Data {
        var out = Data(capacity: 18 + payload.count)
        out.append(DESKCRAFT_FRAME_MAGIC)
        out.append(type.rawValue)
        var w = width.bigEndian
        var h = height.bigEndian
        var ts = timestampMs.bigEndian
        out.append(Data(bytes: &w, count: 4))
        out.append(Data(bytes: &h, count: 4))
        out.append(Data(bytes: &ts, count: 8))
        out.append(payload)
        return out
    }

    static func decode(_ data: Data) -> BinaryVideoPacket? {
        guard data.count >= 18,
              data[data.startIndex] == DESKCRAFT_FRAME_MAGIC,
              let ftype = BinaryFrameType(rawValue: data[data.startIndex + 1]) else {
            return nil
        }
        let base = data.startIndex
        let w = data.subdata(in: (base + 2)..<(base + 6)).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let h = data.subdata(in: (base + 6)..<(base + 10)).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let ts = data.subdata(in: (base + 10)..<(base + 18)).withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
        let payload = data.subdata(in: (base + 18)..<data.endIndex)
        return BinaryVideoPacket(type: ftype, width: w, height: h, timestampMs: ts, payload: payload)
    }

    static func packH264Keyframe(sps: Data, pps: Data, avcc: Data) -> Data {
        var buf = Data(capacity: 4 + sps.count + pps.count + avcc.count)
        var sLen = UInt16(sps.count).bigEndian
        var pLen = UInt16(pps.count).bigEndian
        buf.append(Data(bytes: &sLen, count: 2))
        buf.append(sps)
        buf.append(Data(bytes: &pLen, count: 2))
        buf.append(pps)
        buf.append(avcc)
        return buf
    }

    static func unpackH264Keyframe(_ payload: Data) -> (sps: Data, pps: Data, avcc: Data)? {
        guard payload.count >= 4 else { return nil }
        let base = payload.startIndex
        let sLen = Int(payload.subdata(in: base..<(base + 2)).withUnsafeBytes { $0.load(as: UInt16.self).bigEndian })
        guard payload.count >= 2 + sLen + 2 else { return nil }
        let sps = payload.subdata(in: (base + 2)..<(base + 2 + sLen))
        let pOffset = base + 2 + sLen
        let pLen = Int(payload.subdata(in: pOffset..<(pOffset + 2)).withUnsafeBytes { $0.load(as: UInt16.self).bigEndian })
        guard payload.count >= 2 + sLen + 2 + pLen else { return nil }
        let pps = payload.subdata(in: (pOffset + 2)..<(pOffset + 2 + pLen))
        let avcc = payload.subdata(in: (pOffset + 2 + pLen)..<payload.endIndex)
        return (sps, pps, avcc)
    }
}

// MARK: - JSON Control Protocol Messages

struct DisplayDescriptor: Codable, Identifiable, Equatable {
    var index: Int
    var name: String
    var width: Int
    var height: Int
    var id: Int { index }
}

struct ControlEnvelope: Codable {
    var type: String

    // Auth
    var pin: String?
    var clientName: String?
    var hostName: String?
    var ok: Bool?
    var message: String?
    var deviceId: String?
    var trustToken: String?
    var trustDevice: Bool?
    var trustedPaired: Bool?

    // Stream config & displays
    var config: StreamQualityConfig?
    var displays: [DisplayDescriptor]?

    // Mouse / Scroll (normalized 0.0 ... 1.0)
    var x: Double?
    var y: Double?
    var button: Int?       // 0 = left, 1 = right, 2 = middle
    var action: String?    // "move", "down", "up", "wheel"
    var deltaX: Double?
    var deltaY: Double?

    // Keyboard
    var keyCode: Int?      // macOS virtual keycode or browser key string
    var key: String?       // JS KeyboardEvent.key
    var code: String?      // JS KeyboardEvent.code
    var isDown: Bool?
    var shift: Bool?
    var ctrl: Bool?
    var alt: Bool?
    var meta: Bool?

    // Bidirectional Clipboard Sync
    var text: String?
    var sourceId: String?

    // Telemetry Ping/Pong
    var ts: UInt64?
    var fps: Double?
    var mbps: Double?
}

// MARK: - Trusted Device Pairing

struct TrustedDeviceRecord: Codable, Identifiable, Equatable {
    var deviceId: String
    var deviceName: String
    var tokenHash: String
    var pairedAt: UInt64
    var id: String { deviceId }
}

// MARK: - Saved & Discovered Peers

struct SavedPeer: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var hosts: [String]? = nil
    var port: UInt16
    var lastPin: String
    var trustToken: String? = nil
    var isTrusted: Bool? = nil

    var effectiveHosts: [String] {
        var list: [String] = []
        let primary = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty { list.append(primary) }
        for h in (hosts ?? []) {
            let clean = h.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !list.contains(clean) {
                list.append(clean)
            }
        }
        return list
    }
}

struct DiscoveredPeer: Identifiable, Equatable {
    var id: String { "\(name)-\(host)-\(port)" }
    var name: String
    var host: String
    var port: UInt16
}

// MARK: - Smart Connection String Parser (Accepts URL, deskcraft://, IP:Port PIN, or raw IP)

struct ParsedConnectionTarget: Equatable {
    var host: String
    var altHosts: [String] = []
    var port: UInt16?
    var pin: String?

    var allHosts: [String] {
        var list = [host]
        for h in altHosts where !h.isEmpty && !list.contains(h) {
            list.append(h)
        }
        return list
    }
}

enum ConnectionStringParser {
    static func buildSmartToken(lanIP: String?, tailscaleIP: String?, port: UInt16, pin: String) -> String? {
        let candidates = [lanIP, tailscaleIP].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let primary = candidates.first else { return nil }
        let alts = Array(candidates.dropFirst())
        if alts.isEmpty {
            return "http://\(primary):\(String(port))/?pin=\(pin)"
        }
        return "http://\(primary):\(String(port))/?pin=\(pin)&alt=\(alts.joined(separator: ","))"
    }

    static func parse(_ raw: String) -> ParsedConnectionTarget? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle "ip:port pin" or "ip pin" separated by whitespace
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let firstToken = tokens[0]
        var extractedPin: String? = (tokens.count >= 2 && tokens[1].allSatisfy(\.isNumber)) ? tokens[1] : nil
        var altHosts: [String] = []

        // Normalize scheme so URLComponents can parse cleanly
        let candidateURL: String
        if firstToken.contains("://") {
            candidateURL = firstToken
        } else {
            candidateURL = "http://\(firstToken)"
        }

        if let comps = URLComponents(string: candidateURL), let host = comps.host, !host.isEmpty {
            let port = comps.port.flatMap { UInt16(exactly: $0) }
            if let qPin = comps.queryItems?.first(where: { $0.name.lowercased() == "pin" })?.value,
               !qPin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                extractedPin = qPin.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let frag = comps.fragment, !frag.isEmpty, frag.allSatisfy(\.isNumber) {
                extractedPin = frag
            }
            if let qAlt = comps.queryItems?.first(where: { $0.name.lowercased() == "alt" })?.value {
                altHosts = qAlt
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            return ParsedConnectionTarget(host: host, altHosts: altHosts, port: port, pin: extractedPin)
        }

        // Fallback: strip any stray scheme/trailing slash
        let cleanHost = firstToken
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "ws://", with: "")
            .replacingOccurrences(of: "wss://", with: "")
            .replacingOccurrences(of: "deskcraft://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanHost.isEmpty else { return nil }
        return ParsedConnectionTarget(host: cleanHost, altHosts: [], port: nil, pin: extractedPin)
    }
}
