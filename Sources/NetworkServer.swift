import CoreGraphics
import CryptoKit
import Foundation
import Network

// MARK: - Network Interface Helper (LAN IP + Tailscale Detection)

func friendlyNetworkError(_ error: Error) -> String {
    let raw = error.localizedDescription
    let lower = raw.lowercased()
    if lower.contains("timed out") || lower.contains("timeout") {
        return "连接超时，请确认对方电脑已开机并联网"
    }
    if lower.contains("reset by peer") || lower.contains("connection reset") || lower.contains("broken pipe") {
        return "对方中断了连接，请稍后重试"
    }
    if lower.contains("could not connect") || lower.contains("refused") || lower.contains("connection refused") {
        return "对方未开启共享服务"
    }
    if lower.contains("address already in use") || lower.contains("already in use") {
        return "服务端口被占用"
    }
    if lower.contains("network is unreachable") || lower.contains("no route to host") || lower.contains("host is down") || lower.contains("offline") {
        return "网络不可达，请确认处于同一局域网或已连接异地组网 (Tailscale)"
    }
    if lower.contains("hostname could not be found") || lower.contains("cannot find host") || lower.contains("nodename nor servname") {
        return "找不到对方电脑地址，请检查连接口令或地址是否正确"
    }
    return raw
}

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

// MARK: - macOS LaunchAgent Manager (~/Library/LaunchAgents/io.github.mofinnear.deskcraft.plist)

enum LaunchAgentManager {
    static let label = "io.github.mofinnear.deskcraft"
    static let defaultExecutablePath = "/Applications/DeskCraft.app/Contents/MacOS/DeskCraft"

    static func defaultPlistURL() -> URL? {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist", isDirectory: false)
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func buildPlist(executablePath: String = defaultExecutablePath) -> String {
        let escapedExec = xmlEscape(executablePath)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>\(label)</string>
          <key>ProgramArguments</key>
          <array>
            <string>\(escapedExec)</string>
          </array>
          <key>RunAtLoad</key>
          <true/>
          <key>KeepAlive</key>
          <dict>
            <key>Crashed</key>
            <true/>
          </dict>
        </dict>
        </plist>
        """
    }

    static func isEnabled(plistOverride: URL? = nil) -> Bool {
        guard let url = plistOverride ?? defaultPlistURL() else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func setEnabled(
        _ enabled: Bool,
        plistOverride: URL? = nil,
        executablePath: String = defaultExecutablePath
    ) -> (ok: Bool, message: String) {
        guard let plistURL = plistOverride ?? defaultPlistURL() else {
            return (false, "无法定位 ~/Library/LaunchAgents 目录")
        }
        let fm = FileManager.default
        if enabled {
            do {
                try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let content = buildPlist(executablePath: executablePath) + "\n"
                try content.write(to: plistURL, atomically: true, encoding: .utf8)
                if plistOverride == nil {
                    runLaunchctl(["enable", "gui/\(getuid())/\(label)"])
                }
                return (true, "已开启开机自动启动")
            } catch {
                return (false, "写入 LaunchAgent 失败：\(error.localizedDescription)")
            }
        } else {
            if plistOverride == nil {
                let uid = getuid()
                runLaunchctl(["bootout", "gui/\(uid)", plistURL.path])
                runLaunchctl(["disable", "gui/\(uid)/\(label)"])
            }
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    return (false, "移除 LaunchAgent 失败：\(error.localizedDescription)")
                }
            }
            return (true, "已关闭开机自动启动")
        }
    }

    private static func runLaunchctl(_ args: [String]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
    }
}

// MARK: - Clash Verge Rev Safe Auto-Configuration (Backup + Idempotent YAML Merge)

enum ClashVergeFixer {
    static let routeExcludeCIDRs = [
        "100.64.0.0/10",
        "192.168.0.0/16",
        "10.0.0.0/8",
    ]

    static let prependRules = [
        "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
        "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        "PROCESS-NAME,DeskCraft,DIRECT",
        "PROCESS-NAME,deskcraft-agent.exe,DIRECT",
        "PROCESS-NAME,DropCraft,DIRECT",
        "PROCESS-NAME,dropcraft-agent.exe,DIRECT",
    ]

    struct ApplyResult {
        var ok: Bool
        var status: String
        var detectedProxy: String
        var installed: Bool
        var changed: Bool
        var alreadyConfigured: Bool
        var mergePath: String
        var backupPath: String?
        var addedRouteExclude: [String]
        var addedPrependRules: [String]
        var message: String
    }

    struct MergeOutcome {
        var merged: String
        var addedRouteExclude: [String]
        var addedPrependRules: [String]
    }

    private static func appSupportDir() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    static func clashVergeBaseDir() -> URL? {
        appSupportDir()?.appendingPathComponent("io.github.clash-verge-rev.clash-verge-rev", isDirectory: true)
    }

    static func detectInstalledProxy() -> String {
        guard let appSup = appSupportDir() else { return "unknown_or_none" }
        let candidates: [(String, [String])] = [
            ("Clash Verge Rev", ["io.github.clash-verge-rev.clash-verge-rev"]),
            ("Mihomo Party", ["mihomo-party"]),
            ("FlClash", ["FlClash", "com.follow.clash"]),
            ("Clash Nyanpasu", ["clash-nyanpasu", "moe.elaina.clash-nyanpasu"]),
        ]
        for (name, folders) in candidates {
            for folder in folders {
                let p = appSup.appendingPathComponent(folder, isDirectory: true)
                if FileManager.default.fileExists(atPath: p.path) {
                    return name
                }
            }
        }
        return "unknown_or_none"
    }

    static func applyBypass(targetOverride: URL? = nil, dryRun: Bool = false) -> ApplyResult {
        let detectedProxy: String
        let mergeURL: URL

        if let override = targetOverride {
            detectedProxy = "Clash Verge Rev"
            mergeURL = override
        } else {
            detectedProxy = detectInstalledProxy()
            guard let base = clashVergeBaseDir() else {
                return ApplyResult(
                    ok: false, status: "error", detectedProxy: detectedProxy, installed: false,
                    changed: false, alreadyConfigured: false, mergePath: "", backupPath: nil,
                    addedRouteExclude: [], addedPrependRules: [],
                    message: "无法定位 Application Support 目录，请使用「复制规则」手动配置"
                )
            }
            if !FileManager.default.fileExists(atPath: base.path) {
                let expected = base.appendingPathComponent("profiles/Merge.yaml").path
                let msg = detectedProxy == "unknown_or_none"
                    ? "未检测到 Clash Verge Rev 安装目录，请点「复制规则」手动粘贴到您的代理软件"
                    : "检测到 \(detectedProxy)（非 Clash Verge Rev），请点「复制规则」手动粘贴直连规则"
                return ApplyResult(
                    ok: true, status: "not_installed", detectedProxy: detectedProxy, installed: false,
                    changed: false, alreadyConfigured: false, mergePath: expected, backupPath: nil,
                    addedRouteExclude: [], addedPrependRules: [], message: msg
                )
            }
            mergeURL = base.appendingPathComponent("profiles/Merge.yaml")
        }

        let fm = FileManager.default
        let mergeExists = fm.fileExists(atPath: mergeURL.path)
        let original: String
        if mergeExists {
            do {
                original = try String(contentsOf: mergeURL, encoding: .utf8)
            } catch {
                return ApplyResult(
                    ok: false, status: "error", detectedProxy: detectedProxy, installed: true,
                    changed: false, alreadyConfigured: false, mergePath: mergeURL.path, backupPath: nil,
                    addedRouteExclude: [], addedPrependRules: [],
                    message: "读取代理扩展配置失败：\(error.localizedDescription)"
                )
            }
        } else {
            original = ""
        }

        let outcome = mergeYAML(original)
        let hasChanges = !outcome.addedRouteExclude.isEmpty || !outcome.addedPrependRules.isEmpty || !mergeExists
        if !hasChanges {
            return ApplyResult(
                ok: true, status: "already_configured", detectedProxy: detectedProxy, installed: true,
                changed: false, alreadyConfigured: true, mergePath: mergeURL.path, backupPath: nil,
                addedRouteExclude: [], addedPrependRules: [],
                message: "Clash Verge 已包含全部 DeskCraft 直连规则（无需重复修改）；若仍走代理请在 Clash Verge 重载配置或重开代理模式"
            )
        }

        if dryRun {
            return ApplyResult(
                ok: true, status: "dry_run", detectedProxy: detectedProxy, installed: true,
                changed: true, alreadyConfigured: false, mergePath: mergeURL.path, backupPath: nil,
                addedRouteExclude: outcome.addedRouteExclude, addedPrependRules: outcome.addedPrependRules,
                message: "[Dry-Run] 将向 \(mergeURL.path) 合并缺失直连规则"
            )
        }

        do {
            try fm.createDirectory(at: mergeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var backupPath: String? = nil
            if mergeExists {
                let ts = Int(Date().timeIntervalSince1970)
                let bakURL = mergeURL.deletingLastPathComponent()
                    .appendingPathComponent("\(mergeURL.lastPathComponent).deskcraft-bak-\(ts)")
                if fm.fileExists(atPath: bakURL.path) {
                    try fm.removeItem(at: bakURL)
                }
                try fm.copyItem(at: mergeURL, to: bakURL)
                backupPath = bakURL.path
            }
            try outcome.merged.write(to: mergeURL, atomically: true, encoding: .utf8)
            let msg: String
            if let bak = backupPath {
                let bakName = URL(fileURLWithPath: bak).lastPathComponent
                msg = "已自动写入 Clash 直连规则（原配置已备份为 \(bakName)）。请在 Clash Verge 重新启用/重载全局扩展配置或重启代理生效。"
            } else {
                msg = "已写入 Clash 直连规则。请在 Clash Verge 重载配置或重启代理生效。"
            }
            return ApplyResult(
                ok: true, status: "applied", detectedProxy: detectedProxy, installed: true,
                changed: true, alreadyConfigured: false, mergePath: mergeURL.path, backupPath: backupPath,
                addedRouteExclude: outcome.addedRouteExclude, addedPrependRules: outcome.addedPrependRules,
                message: msg
            )
        } catch {
            return ApplyResult(
                ok: false, status: "error", detectedProxy: detectedProxy, installed: true,
                changed: false, alreadyConfigured: false, mergePath: mergeURL.path, backupPath: nil,
                addedRouteExclude: [], addedPrependRules: [],
                message: "写入代理扩展配置失败：\(error.localizedDescription)"
            )
        }
    }

    private static func leadingSpaces(_ s: String) -> Int {
        s.prefix { $0 == " " }.count
    }

    private static func stripComment(_ s: String) -> String {
        var inSingle = false
        var inDouble = false
        let chars = Array(s)
        for i in 0..<chars.count {
            let c = chars[i]
            if c == "'" && !inDouble {
                inSingle.toggle()
            } else if c == "\"" && !inSingle {
                inDouble.toggle()
            } else if c == "#" && !inSingle && !inDouble {
                if i == 0 || chars[i - 1].isWhitespace {
                    return String(chars[0..<i])
                }
            }
        }
        return s
    }

    private static func splitKeyValue(_ line: String) -> (String, String)? {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("-") else { return nil }
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        let rest = String(trimmed[trimmed.index(after: colon)...])
        if let first = rest.first, first != " ", first != "\t", first != "#" {
            return nil
        }
        return (key, stripComment(rest).trimmingCharacters(in: .whitespaces))
    }

    private static func normalizeScalar(_ raw: String) -> String {
        let noComment = stripComment(raw).trimmingCharacters(in: .whitespaces)
        let stripped = noComment.hasPrefix("-")
            ? String(noComment.dropFirst()).trimmingCharacters(in: .whitespaces)
            : noComment
        if (stripped.hasPrefix("'") && stripped.hasSuffix("'") && stripped.count >= 2)
            || (stripped.hasPrefix("\"") && stripped.hasSuffix("\"") && stripped.count >= 2) {
            return String(stripped.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return stripped
    }

    private static func parseInlineList(_ val: String) -> [String]? {
        let t = val.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), t.hasSuffix("]") else { return nil }
        let inner = String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return [] }
        var out: [String] = []
        var cur = ""
        var inS = false
        var inD = false
        for ch in inner {
            if ch == "'" && !inD {
                inS.toggle(); cur.append(ch)
            } else if ch == "\"" && !inS {
                inD.toggle(); cur.append(ch)
            } else if ch == "," && !inS && !inD {
                let s = normalizeScalar(cur)
                if !s.isEmpty { out.append(s) }
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        let last = normalizeScalar(cur)
        if !last.isEmpty { out.append(last) }
        return out
    }

    private static func findKeyLine(_ lines: [String], start: Int, end: Int, key: String, exactIndent: Int?) -> Int? {
        guard start < end else { return nil }
        for i in start..<end {
            if let req = exactIndent, leadingSpaces(lines[i]) != req { continue }
            if let (k, _) = splitKeyValue(lines[i]), k == key { return i }
        }
        return nil
    }

    private static func mappingBlockBounds(_ lines: [String], keyIdx: Int, keyIndent: Int) -> (Int, Int) {
        var end = lines.count
        var lastContent = keyIdx
        if keyIdx + 1 < lines.count {
            for i in (keyIdx + 1)..<lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") { continue }
                if leadingSpaces(lines[i]) <= keyIndent {
                    end = i
                    break
                }
                lastContent = i
            }
        }
        return (end, lastContent)
    }

    private static func sequenceBlockBounds(_ lines: [String], keyIdx: Int, keyIndent: Int) -> (Int, Int) {
        var end = lines.count
        var lastContent = keyIdx
        if keyIdx + 1 < lines.count {
            for i in (keyIdx + 1)..<lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") { continue }
                let ind = leadingSpaces(lines[i])
                let isSeqItem = t == "-" || t.hasPrefix("- ") || t.hasPrefix("-\t")
                if ind < keyIndent || (ind == keyIndent && !isSeqItem) {
                    end = i
                    break
                }
                lastContent = i
            }
        }
        return (end, lastContent)
    }

    private static func ensureSequenceItems(_ lines: inout [String], keyIdx: Int, keyIndent: Int, required: [String]) -> [String] {
        let kv = splitKeyValue(lines[keyIdx])
        let val = kv?.1 ?? ""
        let keyName = kv?.0 ?? ""
        let defaultItemIndent = String(repeating: " ", count: keyIndent + 2)

        if let inlineItems = parseInlineList(val) {
            lines[keyIdx] = "\(String(repeating: " ", count: keyIndent))\(keyName):"
            var expanded = inlineItems.map { "\(defaultItemIndent)- \($0)" }
            var added: [String] = []
            for req in required where !inlineItems.contains(req) {
                expanded.append("\(defaultItemIndent)- \(req)")
                added.append(req)
            }
            lines.insert(contentsOf: expanded, at: keyIdx + 1)
            return added
        }

        if val == "null" || val == "~" || val == "{}" {
            lines[keyIdx] = "\(String(repeating: " ", count: keyIndent))\(keyName):"
        }

        let (blockEnd, lastContent) = sequenceBlockBounds(lines, keyIdx: keyIdx, keyIndent: keyIndent)
        var existing: [String] = []
        var itemIndent: String? = nil
        if keyIdx + 1 < blockEnd {
            for line in lines[(keyIdx + 1)..<blockEnd] {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t == "-" || t.hasPrefix("- ") || t.hasPrefix("-\t") {
                    if itemIndent == nil {
                        itemIndent = String(repeating: " ", count: leadingSpaces(line))
                    }
                    existing.append(normalizeScalar(t))
                }
            }
        }

        let indentStr = itemIndent ?? defaultItemIndent
        var added: [String] = []
        var toInsert: [String] = []
        for req in required where !existing.contains(req) {
            toInsert.append("\(indentStr)- \(req)")
            added.append(req)
        }
        lines.insert(contentsOf: toInsert, at: lastContent + 1)
        return added
    }

    static func mergeYAML(_ input: String) -> MergeOutcome {
        let lineEnding = input.contains("\r\n") ? "\r\n" : "\n"
        let hadTrailingNL = input.hasSuffix("\n")
        var lines: [String] = input.isEmpty ? [] : input.split(separator: "\n", omittingEmptySubsequences: false).map {
            let s = String($0)
            return s.hasSuffix("\r") ? String(s.dropLast()) : s
        }
        if hadTrailingNL, lines.last?.isEmpty == true {
            lines.removeLast()
        }

        let addedRouteExclude: [String]
        if let tunIdx = findKeyLine(lines, start: 0, end: lines.count, key: "tun", exactIndent: 0) {
            let tunVal = splitKeyValue(lines[tunIdx])?.1 ?? ""
            if tunVal == "{}" || tunVal == "null" || tunVal == "~" {
                lines[tunIdx] = "tun:"
                lines.insert("  route-exclude-address:", at: tunIdx + 1)
                addedRouteExclude = ensureSequenceItems(&lines, keyIdx: tunIdx + 1, keyIndent: 2, required: routeExcludeCIDRs)
            } else {
                let (tunEnd, tunLast) = mappingBlockBounds(lines, keyIdx: tunIdx, keyIndent: 0)
                if let reaIdx = findKeyLine(lines, start: tunIdx + 1, end: tunEnd, key: "route-exclude-address", exactIndent: nil) {
                    let reaInd = leadingSpaces(lines[reaIdx])
                    addedRouteExclude = ensureSequenceItems(&lines, keyIdx: reaIdx, keyIndent: reaInd, required: routeExcludeCIDRs)
                } else {
                    var childInd = 2
                    if tunIdx + 1 < tunEnd {
                        for l in lines[(tunIdx + 1)..<tunEnd] {
                            let t = l.trimmingCharacters(in: .whitespaces)
                            if !t.isEmpty && !t.hasPrefix("#") {
                                childInd = leadingSpaces(l)
                                break
                            }
                        }
                    }
                    let insertAt = tunLast + 1
                    lines.insert("\(String(repeating: " ", count: childInd))route-exclude-address:", at: insertAt)
                    addedRouteExclude = ensureSequenceItems(&lines, keyIdx: insertAt, keyIndent: childInd, required: routeExcludeCIDRs)
                }
            }
        } else {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append("")
            }
            let tunIdx = lines.count
            lines.append("tun:")
            lines.append("  route-exclude-address:")
            addedRouteExclude = ensureSequenceItems(&lines, keyIdx: tunIdx + 1, keyIndent: 2, required: routeExcludeCIDRs)
        }

        let addedPrependRules: [String]
        if let prIdx = findKeyLine(lines, start: 0, end: lines.count, key: "prepend-rules", exactIndent: 0) {
            addedPrependRules = ensureSequenceItems(&lines, keyIdx: prIdx, keyIndent: 0, required: prependRules)
        } else {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append("")
            }
            let prIdx = lines.count
            lines.append("prepend-rules:")
            addedPrependRules = ensureSequenceItems(&lines, keyIdx: prIdx, keyIndent: 0, required: prependRules)
        }

        var merged = lines.joined(separator: lineEnding)
        if !merged.isEmpty { merged += lineEnding }
        return MergeOutcome(merged: merged, addedRouteExclude: addedRouteExclude, addedPrependRules: addedPrependRules)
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
    private var _deviceId = ""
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
    var deviceId: String {
        get { stateLock.withLock { _deviceId } }
        set { stateLock.withLock { _deviceId = newValue } }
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

    func sendControlAndClose(_ env: ControlEnvelope) {
        guard isWebSocket, let data = try? JSONEncoder().encode(env) else {
            close()
            return
        }
        let frame = WebSocketCodec.encodeFrame(opcode: 0x1, payload: data)
        connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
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

// MARK: - Trusted Device Store (~/Library/Application Support/DeskCraft/trusted_devices.json)

final class TrustedDeviceStore: @unchecked Sendable {
    private let storageURL: URL?
    private let lock = NSLock()
    private var records: [TrustedDeviceRecord] = []

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            self.storageURL = Self.defaultStorageURL()
        }
        self.records = Self.loadFromDisk(self.storageURL)
    }

    static func defaultStorageURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("DeskCraft", isDirectory: true)
            .appendingPathComponent("trusted_devices.json", isDirectory: false)
    }

    static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func generateRandomHexToken() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { raw in
            raw.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard !ab.isEmpty, ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    func verify(deviceId: String, trustToken: String) -> Bool {
        let did = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = trustToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !did.isEmpty, !tok.isEmpty else { return false }
        let suppliedHash = Self.sha256Hex(tok)
        return lock.withLock {
            guard let rec = records.first(where: { $0.deviceId == did }) else { return false }
            return Self.constantTimeEqual(rec.tokenHash, suppliedHash)
        }
    }

    func pair(deviceId: String, deviceName: String) -> String {
        let did = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "Client" : cleanName
        let token = Self.generateRandomHexToken()
        let record = TrustedDeviceRecord(
            deviceId: did,
            deviceName: finalName,
            tokenHash: Self.sha256Hex(token),
            pairedAt: UInt64(max(0, Date().timeIntervalSince1970))
        )
        lock.withLock {
            records.removeAll { $0.deviceId == did }
            records.append(record)
            Self.saveToDisk(storageURL, records: records)
        }
        return token
    }

    func list() -> [TrustedDeviceRecord] {
        lock.withLock {
            records.sorted { $0.pairedAt > $1.pairedAt }
        }
    }

    @discardableResult
    func revoke(deviceId: String) -> Bool {
        let did = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !did.isEmpty else { return false }
        return lock.withLock {
            let before = records.count
            records.removeAll { $0.deviceId == did }
            let removed = records.count < before
            if removed {
                Self.saveToDisk(storageURL, records: records)
            }
            return removed
        }
    }

    private static func loadFromDisk(_ url: URL?) -> [TrustedDeviceRecord] {
        guard let url, let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([TrustedDeviceRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveToDisk(_ url: URL?, records: [TrustedDeviceRecord]) {
        guard let url else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(records) else { return }
        try? data.write(to: url, options: .atomic)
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
                self?.onListenerFailed?(friendlyNetworkError(err))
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
        if current.contains(where: \.isAuthenticated) {
            RemoteInputInjector.releaseAllModifiers()
        }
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
            let wasAuthed = p.isAuthenticated
            self.peers.removeValue(forKey: p.id)
            let authedCount = self.peers.values.filter(\.isAuthenticated).count
            self.peerLock.unlock()
            if wasAuthed {
                RemoteInputInjector.releaseAllModifiers()
            }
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

    @discardableResult
    func disconnectPeers(withDeviceId deviceId: String) -> Int {
        let did = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !did.isEmpty else { return 0 }
        peerLock.lock()
        let matched = peers.values.filter { $0.isAuthenticated && $0.deviceId == did }
        peerLock.unlock()
        guard !matched.isEmpty else { return 0 }
        for p in matched {
            p.isAuthenticated = false
            p.sendControlAndClose(ControlEnvelope(
                type: "auth_fail",
                ok: false,
                message: "该设备已被主机取消信任"
            ))
        }
        notifyAuthChanged()
        RemoteInputInjector.releaseAllModifiers()
        return matched.count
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
    private(set) var attemptedHosts: [String] = []
    private(set) var connectedHost: String = ""
    private(set) var connectedPort: UInt16 = DESKCRAFT_DEFAULT_PORT
    private var pendingPort: UInt16 = DESKCRAFT_DEFAULT_PORT
    private var pendingPin: String = ""
    private var pendingDeviceId: String? = nil
    private var pendingTrustToken: String? = nil
    private var pendingTrustDevice: Bool = true
    private var usedTrustTokenOnly: Bool = false
    private let decoder = H264HardwareDecoder()
    private var frameCounter = 0
    private var byteCounter = 0
    private var statsTimer: Timer?
    private var lastKeyframeRequestAt: Date = .distantPast
    var onRemoteClipboard: ((String) -> Void)?
    var onTrustTokenIssued: ((String, String) -> Void)?
    var onTrustTokenRejected: ((String, UInt16) -> Void)?
    var onAuthConnected: ((String) -> Void)?

    init() {
        decoder.onNeedKeyframe = { [weak self] in
            Task { @MainActor in
                guard let self, self.isConnected else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastKeyframeRequestAt) >= 1.0 else { return }
                self.lastKeyframeRequestAt = now
                self.sendControl(ControlEnvelope(type: "request_keyframe"))
            }
        }
    }

    func connectAuto(
        hosts: [String],
        port: UInt16,
        pin: String,
        initialConfig: StreamQualityConfig,
        deviceId: String? = nil,
        trustToken: String? = nil,
        trustDevice: Bool = true
    ) {
        let cleaned = hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var unique: [String] = []
        for h in cleaned where !unique.contains(h) {
            unique.append(h)
        }
        guard let first = unique.first else {
            statusText = "无效地址"
            return
        }
        let cleanPin = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = trustToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        attemptedHosts = unique
        pendingPort = port
        pendingPin = cleanPin
        pendingDeviceId = deviceId
        pendingTrustToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        pendingTrustDevice = trustDevice
        usedTrustTokenOnly = cleanPin.isEmpty && (pendingTrustToken != nil)
        if unique.count == 1 {
            pendingFallbackHosts = []
            connectSingle(host: first, port: port, pin: cleanPin, initialConfig: initialConfig)
            return
        }

        disconnect(clearFallbacks: true)
        attemptedHosts = unique
        pendingPort = port
        pendingPin = cleanPin
        pendingDeviceId = deviceId
        pendingTrustToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        pendingTrustDevice = trustDevice
        usedTrustTokenOnly = cleanPin.isEmpty && (pendingTrustToken != nil)
        activeConfig = initialConfig
        let probeSid = UUID()
        sessionId = probeSid
        statusText = "正在并发探测最优线路 (\(unique.joined(separator: ", ")))…"

        Task { @MainActor [weak self] in
            guard let self, self.sessionId == probeSid else { return }
            if let winner = await self.raceHealthiestHost(hosts: unique, port: port) {
                guard self.sessionId == probeSid else { return }
                self.pendingFallbackHosts = unique.filter { $0 != winner }
                self.connectSingle(host: winner, port: port, pin: cleanPin, initialConfig: initialConfig)
            } else {
                guard self.sessionId == probeSid else { return }
                self.pendingFallbackHosts = Array(unique.dropFirst())
                self.connectSingle(host: first, port: port, pin: cleanPin, initialConfig: initialConfig)
            }
        }
    }

    private func raceHealthiestHost(hosts: [String], port: UInt16) async -> String? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 1.8
        cfg.timeoutIntervalForResource = 1.8
        let urlSession = URLSession(configuration: cfg)
        defer { urlSession.invalidateAndCancel() }

        return await withTaskGroup(of: String?.self) { group in
            for host in hosts {
                group.addTask {
                    guard let url = URL(string: "http://\(host):\(port)/health") else { return nil }
                    var req = URLRequest(url: url)
                    req.httpMethod = "GET"
                    req.timeoutInterval = 1.8
                    do {
                        let (_, response) = try await urlSession.data(for: req)
                        if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                            return host
                        }
                    } catch {
                        return nil
                    }
                    return nil
                }
            }
            for await winner in group {
                if let winner {
                    group.cancelAll()
                    return winner
                }
            }
            return nil
        }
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
        connectedHost = cleanHost
        connectedPort = port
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
            deviceId: pendingDeviceId,
            trustToken: pendingTrustToken,
            trustDevice: pendingTrustDevice,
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
        lastKeyframeRequestAt = .distantPast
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
                            self.statusText = "连接已断开：\(friendlyNetworkError(err))"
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
            remoteHostName = env.hostName ?? (connectedHost.isEmpty ? "远程主机" : connectedHost)
            if let cfg = env.config { activeConfig = cfg }
            if let ds = env.displays { remoteDisplays = ds }
            statusText = "已连接到 \(remoteHostName)"
            if let tok = env.trustToken, !tok.isEmpty {
                onTrustTokenIssued?(remoteHostName, tok)
            } else {
                onAuthConnected?(remoteHostName)
            }
        case "auth_fail":
            if usedTrustTokenOnly {
                statusText = "对方已取消信任，请重新粘贴连接口令"
                onTrustTokenRejected?(connectedHost, connectedPort)
            } else {
                statusText = env.message ?? "访问码不正确"
            }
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
