import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import VideoToolbox

// MARK: - Bidirectional Clipboard Sync Manager (Zero Echo Loop)

@MainActor
final class ClipboardSyncManager {
    private var timer: Timer?
    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var lastSyncedText: String = ""
    var isEnabled: Bool = true
    var onLocalClipboardChanged: ((String) -> Void)?

    func start() {
        stop()
        lastChangeCount = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        guard isEnabled else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        guard let str = pb.string(forType: .string), !str.isEmpty else { return }
        // Echo-loop guard: skip if identical to the remote text we just wrote
        if str == lastSyncedText { return }
        lastSyncedText = str
        onLocalClipboardChanged?(str)
    }

    func applyRemoteText(_ text: String) {
        guard isEnabled else { return }
        let pb = NSPasteboard.general
        if pb.string(forType: .string) == text {
            lastSyncedText = text
            return
        }
        lastSyncedText = text
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastChangeCount = pb.changeCount
    }

    func currentLocalText() -> String {
        NSPasteboard.general.string(forType: .string) ?? ""
    }
}

// MARK: - Hardware H.264 Encoder (VideoToolbox RealTime, Zero B-Frames)

final class H264HardwareEncoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var fps: Int = 60
    private var maxBitrateBps: Int = 8_000_000
    private var needKeyframe: Bool = true
    private let queue = DispatchQueue(label: "io.github.mofinnear.deskcraft.h264enc", qos: .userInteractive)
    var onEncodedPacket: ((BinaryVideoPacket) -> Void)?

    func configure(width: Int32, height: Int32, fps: Int, maxBitrateMbps: Double) {
        queue.sync {
            let bps = max(500_000, Int(min(30.0, max(1.0, maxBitrateMbps)) * 1_000_000))
            if session != nil && self.width == width && self.height == height {
                self.fps = min(60, max(5, fps))
                self.maxBitrateBps = bps
                applyRateProperties()
                return
            }
            if let old = session {
                VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(old)
                session = nil
            }
            self.width = max(2, (width / 2) * 2)
            self.height = max(2, (height / 2) * 2)
            self.fps = min(60, max(5, fps))
            self.maxBitrateBps = bps
            self.needKeyframe = true

            var sess: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: self.width,
                height: self.height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &sess
            )
            if status == noErr, let s = sess {
                session = s
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
                applyRateProperties()
                VTCompressionSessionPrepareToEncodeFrames(s)
            }
        }
    }

    private func applyRateProperties() {
        guard let s = session else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: max(30, fps * 2)))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: maxBitrateBps))
        let bytesPerSec = max(62_500, maxBitrateBps / 8)
        let limits: [NSNumber] = [NSNumber(value: bytesPerSec), NSNumber(value: 1)]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    func forceKeyframe() {
        queue.async { [weak self] in
            self?.needKeyframe = true
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        queue.sync {
            guard let s = session else { return }
            let forceKey = needKeyframe
            needKeyframe = false
            let w = UInt32(width)
            let h = UInt32(height)
            let callback = onEncodedPacket

            var frameProps: CFDictionary? = nil
            if forceKey {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            }
            let tsMs = UInt64(max(0, CMTimeGetSeconds(pts) * 1000.0))

            VTCompressionSessionEncodeFrame(
                s,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer, CMSampleBufferDataIsReady(sb) else { return }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sb) else { return }

                var length = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer) == noErr,
                      let ptr = dataPointer, length > 0 else { return }
                let avccData = Data(bytes: ptr, count: length)

                var isKey = false
                if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
                   let first = attachments.first {
                    let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
                    isKey = !notSync
                }

                if isKey, let fmt = CMSampleBufferGetFormatDescription(sb) {
                    var spsPtr: UnsafePointer<UInt8>?
                    var spsSize = 0
                    var ppsPtr: UnsafePointer<UInt8>?
                    var ppsSize = 0
                    let s1 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    let s2 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    if s1 == noErr, s2 == noErr, let sp = spsPtr, let pp = ppsPtr {
                        let sps = Data(bytes: sp, count: spsSize)
                        let pps = Data(bytes: pp, count: ppsSize)
                        let packed = BinaryVideoPacket.packH264Keyframe(sps: sps, pps: pps, avcc: avccData)
                        callback?(BinaryVideoPacket(type: .h264Keyframe, width: w, height: h, timestampMs: tsMs, payload: packed))
                        return
                    }
                }
                callback?(BinaryVideoPacket(type: .h264Delta, width: w, height: h, timestampMs: tsMs, payload: avccData))
            }
        }
    }

    func flushAndInvalidate() {
        queue.sync {
            if let s = session {
                VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(s)
                session = nil
            }
        }
    }
}

// MARK: - Hardware H.264 Decoder (VideoToolbox -> CGImage for Native Client)

final class H264HardwareDecoder: @unchecked Sendable {
    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var lastSPS: Data?
    private var lastPPS: Data?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()
    var onNeedKeyframe: (() -> Void)?

    func decode(packet: BinaryVideoPacket, onFrame: @escaping @Sendable (CGImage) -> Void) {
        if packet.type == .jpegFrame {
            if let src = CGImageSourceCreateWithData(packet.payload as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                onFrame(cg)
            }
            return
        }

        lock.lock()
        var avccData = packet.payload
        if packet.type == .h264Keyframe {
            guard let unpacked = BinaryVideoPacket.unpackH264Keyframe(packet.payload) else {
                lock.unlock()
                return
            }
            avccData = unpacked.avcc
            if unpacked.sps != lastSPS || unpacked.pps != lastPPS || session == nil {
                setupSessionLocked(sps: unpacked.sps, pps: unpacked.pps)
            }
        }
        guard let sess = session, let fmt = formatDesc else {
            let needCb = (packet.type == .h264Delta) ? onNeedKeyframe : nil
            lock.unlock()
            needCb?()
            return
        }

        var blockBuffer: CMBlockBuffer?
        let count = avccData.count
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == noErr, let bb = blockBuffer else {
            lock.unlock()
            return
        }
        avccData.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: count)
            }
        }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = count
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else {
            lock.unlock()
            return
        }

        VTDecompressionSessionDecodeFrame(
            sess,
            sampleBuffer: sb,
            flags: [],
            infoFlagsOut: nil
        ) { [ciContext] status, _, imageBuffer, _, _ in
            guard status == noErr, let pb = imageBuffer else { return }
            let ci = CIImage(cvPixelBuffer: pb)
            if let cg = ciContext.createCGImage(ci, from: ci.extent) {
                onFrame(cg)
            }
        }
        lock.unlock()
    }

    private func setupSessionLocked(sps: Data, pps: Data) {
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        var fmt: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                guard let sp = spsBuf.bindMemory(to: UInt8.self).baseAddress,
                      let pp = ppsBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [sp, pp]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &fmt
                )
            }
        }
        guard status == noErr, let f = fmt else { return }
        formatDesc = f
        lastSPS = sps
        lastPPS = pps
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var sess: VTDecompressionSession?
        let ds = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: f,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sess
        )
        if ds == noErr {
            session = sess
        }
    }

    func reset() {
        lock.lock()
        let old = session
        session = nil
        formatDesc = nil
        lastSPS = nil
        lastPPS = nil
        if let s = old {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
        }
        lock.unlock()
    }
}

// MARK: - ScreenCaptureKit 60fps Capture Engine

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let encoder = H264HardwareEncoder()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let captureQueue = DispatchQueue(label: "io.github.mofinnear.deskcraft.capture", qos: .userInteractive)
    private let configLock = NSLock()
    private var _currentConfig = StreamQualityConfig()
    private var currentConfig: StreamQualityConfig {
        get { configLock.withLock { _currentConfig } }
        set { configLock.withLock { _currentConfig = newValue } }
    }
    private var displays: [SCDisplay] = []
    private var _activeDisplayFrame: CGRect = .zero

    var onPacket: ((BinaryVideoPacket) -> Void)? {
        didSet { encoder.onEncodedPacket = onPacket }
    }
    var onDisplaysUpdated: (([DisplayDescriptor]) -> Void)?
    var onError: ((String) -> Void)?

    var activeBounds: CGRect {
        get { configLock.withLock { _activeDisplayFrame } }
        set { configLock.withLock { _activeDisplayFrame = newValue } }
    }

    func refreshDisplays() async throws -> [DisplayDescriptor] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        self.displays = content.displays
        let list = content.displays.enumerated().map { idx, d in
            DisplayDescriptor(index: idx, name: "显示器 \(idx + 1)", width: d.width, height: d.height)
        }
        onDisplaysUpdated?(list)
        return list
    }

    func start(config: StreamQualityConfig) async throws {
        await stop()
        currentConfig = config
        if displays.isEmpty {
            _ = try await refreshDisplays()
        }
        guard !displays.isEmpty else {
            throw NSError(domain: "DeskCraft", code: 1, userInfo: [NSLocalizedDescriptionKey: "未检测到可用显示器"])
        }
        let idx = min(max(0, config.displayIndex), displays.count - 1)
        let display = displays[idx]
        activeBounds = display.frame

        let (tw, th) = config.resolution.targetSize(for: display.width, sourceHeight: display.height)
        encoder.onEncodedPacket = onPacket
        encoder.configure(width: Int32(tw), height: Int32(th), fps: config.fps, maxBitrateMbps: config.maxBitrateMbps)

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scCfg = SCStreamConfiguration()
        scCfg.width = tw
        scCfg.height = th
        scCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, config.fps)))
        scCfg.queueDepth = 3
        scCfg.showsCursor = true
        scCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let s = SCStream(filter: filter, configuration: scCfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await s.startCapture()
        self.stream = s
    }

    func updateConfigLive(_ config: StreamQualityConfig) async {
        let displayChanged = config.displayIndex != currentConfig.displayIndex
        let resChanged = config.resolution != currentConfig.resolution
        currentConfig = config
        if displayChanged || resChanged {
            try? await start(config: config)
            return
        }
        guard let s = stream else { return }
        let idx = min(max(0, config.displayIndex), max(0, displays.count - 1))
        if idx < displays.count {
            let d = displays[idx]
            let (tw, th) = config.resolution.targetSize(for: d.width, sourceHeight: d.height)
            encoder.configure(width: Int32(tw), height: Int32(th), fps: config.fps, maxBitrateMbps: config.maxBitrateMbps)
            let scCfg = SCStreamConfiguration()
            scCfg.width = tw
            scCfg.height = th
            scCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, config.fps)))
            scCfg.queueDepth = 3
            scCfg.showsCursor = true
            scCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            try? await s.updateConfiguration(scCfg)
            encoder.forceKeyframe()
        }
    }

    func forceKeyframe() {
        encoder.forceKeyframe()
    }

    func stop() async {
        if let s = stream {
            try? await s.stopCapture()
            stream = nil
        }
        encoder.flushAndInvalidate()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer),
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if currentConfig.codec == .jpeg {
            let ci = CIImage(cvPixelBuffer: pb)
            let w = UInt32(CVPixelBufferGetWidth(pb))
            let h = UInt32(CVPixelBufferGetHeight(pb))
            let cs = CGColorSpaceCreateDeviceRGB()
            if let jpeg = ciContext.jpegRepresentation(
                of: ci,
                colorSpace: cs,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: currentConfig.jpegQuality]
            ) {
                let tsMs = UInt64(max(0, CMTimeGetSeconds(pts) * 1000.0))
                onPacket?(BinaryVideoPacket(type: .jpegFrame, width: w, height: h, timestampMs: tsMs, payload: jpeg))
            }
        } else {
            encoder.encode(pixelBuffer: pb, pts: pts)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error.localizedDescription)
    }
}

// MARK: - Remote Input Injector (CGEvent Mouse / Scroll / Keyboard)

enum RemoteInputInjector {
    private static let modifierLock = NSLock()
    private static var activeModifierVKs: Set<CGKeyCode> = []
    private static let metaVKs: [CGKeyCode] = [55, 54]
    private static let ctrlVKs: [CGKeyCode] = [59, 62]
    private static let altVKs: [CGKeyCode] = [58, 61]
    private static let shiftVKs: [CGKeyCode] = [56, 60]
    static let allModifierVKs: [CGKeyCode] = [55, 54, 59, 62, 58, 61, 56, 60]

    static func syncModifierState(
        vk: CGKeyCode,
        isDown: Bool,
        shift: Bool,
        ctrl: Bool,
        alt: Bool,
        meta: Bool
    ) -> [CGKeyCode] {
        modifierLock.lock()
        defer { modifierLock.unlock() }

        if allModifierVKs.contains(vk) {
            if isDown {
                activeModifierVKs.insert(vk)
            } else {
                activeModifierVKs.remove(vk)
            }
            return []
        }

        var staleToRelease: [CGKeyCode] = []
        if !meta {
            for m in metaVKs where activeModifierVKs.remove(m) != nil {
                staleToRelease.append(m)
            }
        }
        if !ctrl {
            for m in ctrlVKs where activeModifierVKs.remove(m) != nil {
                staleToRelease.append(m)
            }
        }
        if !alt {
            for m in altVKs where activeModifierVKs.remove(m) != nil {
                staleToRelease.append(m)
            }
        }
        if !shift {
            for m in shiftVKs where activeModifierVKs.remove(m) != nil {
                staleToRelease.append(m)
            }
        }
        return staleToRelease
    }

    static func activeModifiersSnapshot() -> Set<CGKeyCode> {
        modifierLock.lock()
        defer { modifierLock.unlock() }
        return activeModifierVKs
    }

    static func clearModifierTracking() {
        modifierLock.lock()
        activeModifierVKs.removeAll()
        modifierLock.unlock()
    }

    static func releaseAllModifiers() {
        modifierLock.lock()
        var vksToRelease: [CGKeyCode] = Array(activeModifierVKs)
        for vk in allModifierVKs where !vksToRelease.contains(vk) {
            vksToRelease.append(vk)
        }
        activeModifierVKs.removeAll()
        modifierLock.unlock()

        guard AXIsProcessTrusted() else { return }
        for modVK in vksToRelease {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: modVK, keyDown: false) {
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func openPrivacySettings(pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    static func injectMouse(action: String, normX: Double, normY: Double, button: Int, displayBounds: CGRect) {
        guard AXIsProcessTrusted() else { return }
        let bounds = displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : displayBounds
        let maxX = bounds.origin.x + max(0, bounds.width - 1)
        let maxY = bounds.origin.y + max(0, bounds.height - 1)
        let px = min(maxX, max(bounds.origin.x, bounds.origin.x + CGFloat(min(1, max(0, normX))) * bounds.width))
        let py = min(maxY, max(bounds.origin.y, bounds.origin.y + CGFloat(min(1, max(0, normY))) * bounds.height))
        let pt = CGPoint(x: px, y: py)

        let cgBtn: CGMouseButton
        switch button {
        case 1: cgBtn = .center
        case 2: cgBtn = .right
        default: cgBtn = .left
        }
        let evType: CGEventType
        switch action {
        case "down":
            evType = (cgBtn == .right) ? .rightMouseDown : (cgBtn == .center ? .otherMouseDown : .leftMouseDown)
        case "up":
            evType = (cgBtn == .right) ? .rightMouseUp : (cgBtn == .center ? .otherMouseUp : .leftMouseUp)
        case "drag":
            evType = (cgBtn == .right) ? .rightMouseDragged : (cgBtn == .center ? .otherMouseDragged : .leftMouseDragged)
        default:
            evType = .mouseMoved
        }

        if let ev = CGEvent(mouseEventSource: nil, mouseType: evType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.post(tap: .cghidEventTap)
        }
    }

    static func injectScroll(deltaX: Double, deltaY: Double) {
        guard AXIsProcessTrusted() else { return }
        let dy = Int32(max(-160, min(160, -deltaY)))
        let dx = Int32(max(-160, min(160, -deltaX)))
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
    }

    static func injectKey(keyCode: Int?, jsCode: String?, isDown: Bool, shift: Bool, ctrl: Bool, alt: Bool, meta: Bool) {
        guard AXIsProcessTrusted() else { return }
        let vkFromCode = jsCode.flatMap { mapJSCodeToMacVK($0) }
        guard let vk = vkFromCode ?? keyCode.flatMap({ CGKeyCode(exactly: $0) }) else { return }

        var flags: CGEventFlags = []
        if shift { flags.insert(.maskShift) }
        if ctrl { flags.insert(.maskControl) }
        if alt { flags.insert(.maskAlternate) }
        if meta { flags.insert(.maskCommand) }

        let staleModifiers = syncModifierState(vk: vk, isDown: isDown, shift: shift, ctrl: ctrl, alt: alt, meta: meta)
        for modVK in staleModifiers {
            if let releaseEv = CGEvent(keyboardEventSource: nil, virtualKey: modVK, keyDown: false) {
                releaseEv.flags = flags
                releaseEv.post(tap: .cghidEventTap)
            }
        }

        if let ev = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: isDown) {
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    static func macVKToJSCode(_ vk: Int) -> String? {
        for (code, mapped) in jsCodeToMacVKTable where Int(mapped) == vk {
            return code
        }
        return nil
    }

    private static let jsCodeToMacVKTable: [String: CGKeyCode] = [
        "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7,
        "KeyC": 8, "KeyV": 9, "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15,
        "KeyY": 16, "KeyT": 17, "Digit1": 18, "Digit2": 19, "Digit3": 20, "Digit4": 21,
        "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27,
        "Digit8": 28, "Digit0": 29, "BracketRight": 30, "KeyO": 31, "KeyU": 32, "BracketLeft": 33,
        "KeyI": 34, "KeyP": 35, "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40,
        "Semicolon": 41, "Backslash": 42, "Comma": 43, "Slash": 44, "KeyN": 45, "KeyM": 46,
        "Period": 47, "Tab": 48, "Space": 49, "Backquote": 50, "Backspace": 51, "Escape": 53,
        "MetaLeft": 55, "ShiftLeft": 56, "CapsLock": 57, "AltLeft": 58, "ControlLeft": 59,
        "ShiftRight": 60, "AltRight": 61, "ControlRight": 62, "MetaRight": 54,
        "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97,
        "F7": 98, "F8": 100, "F9": 101, "F10": 109, "F11": 103, "F12": 111,
        "Home": 115, "PageUp": 116, "Delete": 117, "End": 119, "PageDown": 121,
        "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
    ]

    private static func mapJSCodeToMacVK(_ code: String) -> CGKeyCode? {
        jsCodeToMacVKTable[code]
    }
}
