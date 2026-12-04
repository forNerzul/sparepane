import Foundation
import VideoToolbox
import CoreMedia

/// Decides when to push a real frame out of the tablet decoder (S2/S9). That decoder holds ~2 frames, and ScreenCaptureKit
/// sends nothing on a static screen, so after each real frame up to `count` repeat frames (unchanged image, tiny
/// P-frames) are encoded if no newer real frame arrives first.
struct RepeatPlanner {
    let count: Int
    /// The decoder needs more frames to produce its first picture after (re)start, so keyframes get more repeats.
    let keyCount: Int
    private(set) var left = 0
    init(count: Int, keyCount: Int? = nil) { self.count = count; self.keyCount = count == 0 ? 0 : (keyCount ?? count) }
    /// A real (captured) frame was encoded: a new flush sequence starts.
    mutating func realFrame(key: Bool = false) { left = key ? keyCount : count }
    /// The idle timer fired: true if a repeat frame should be encoded now.
    mutating func timerFired() -> Bool { guard left > 0 else { return false }; left -= 1; return true }
    var armed: Bool { left > 0 }
}

/// Hardware H.264 encoder (S2): real-time, no B-frames, Annex-B output.
final class Encoder {
    /// (isKeyframe, ptsMicros, annexB payload, encodedHostTimeNs for stats)
    var onFrame: ((Bool, Bool, UInt64, Data) -> Void)?   // isKey, isRepeat, pts, payload
    /// SPS+PPS in Annex-B, emitted on every keyframe (receiver dedups).
    var onConfig: ((Data) -> Void)?
    let stats: Stats

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceKey = true
    // S9 static-screen flush. All guarded by encLock (capture queue and the repeat timer both call into VideoToolbox).
    private let encLock = NSLock()
    private let repeatQueue = DispatchQueue(label: "tablet.encoder.repeat", qos: .userInteractive)
    private var repeatTimer: DispatchSourceTimer?
    private var planner = RepeatPlanner(count: Encoder.repeatFrames, keyCount: Encoder.repeatFrames == 0 ? 0 : 8)
    private var repeatBuffer: CVPixelBuffer?
    private var lastPts = CMTime.invalid
    /// Repeat frames after each real frame; TD_REPEAT_FRAMES=0 disables (diagnostics).
    static let repeatFrames = Int(ProcessInfo.processInfo.environment["TD_REPEAT_FRAMES"] ?? "") ?? 2
    /// Wait this long for a newer real frame before flushing: more than one 60 Hz interval (16.7 ms) so that
    /// continuous motion never triggers repeats.
    static let repeatDelay = 0.025
    private static let startCode: [UInt8] = [0, 0, 0, 1]

    init(width: Int, height: Int, stats: Stats) throws {
        self.stats = stats
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var s: VTCompressionSession?
        var st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if st != noErr || s == nil {
            // Low-latency spec rejected: retry without it.
            print("[encoder] low-latency rate control unavailable (\(st)); falling back")
            st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard st == noErr, let session = s else { throw NSError(domain: "Encoder", code: Int(st)) }
        self.session = session
        func set(_ k: CFString, _ v: Any) {
            let r = VTSessionSetProperty(session, key: k, value: v as CFTypeRef)
            if r != noErr { print("[encoder] property \(k) rejected (\(r))") }
        }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, 8_000_000)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, 60)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 120)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 2)
        set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    func requestKeyframe() { lock.lock(); forceKey = true; lock.unlock() }
    var keyframePending: Bool { lock.lock(); defer { lock.unlock() }; return forceKey }

    /// Encodes a captured (real) frame, then arms the flush of repeat frames.
    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        encLock.lock(); defer { encLock.unlock() }
        let wasKey = encodeLocked(pixelBuffer, pts: pts, isRepeat: false)
        planner.realFrame(key: wasKey)
        repeatBuffer = pixelBuffer
        armRepeatTimer(after: Self.repeatDelay)
    }

    private func armRepeatTimer(after delay: Double) {
        repeatTimer?.cancel(); repeatTimer = nil
        guard planner.armed else { repeatBuffer = nil; return }
        let t = DispatchSource.makeTimerSource(queue: repeatQueue)
        t.schedule(deadline: .now() + delay)
        t.setEventHandler { [weak self] in self?.repeatFired() }
        t.resume(); repeatTimer = t
    }

    private func repeatFired() {
        encLock.lock(); defer { encLock.unlock() }
        guard let buf = repeatBuffer, planner.timerFired() else { repeatBuffer = nil; return }
        encodeLocked(buf, pts: CMClockGetTime(CMClockGetHostTimeClock()), isRepeat: true)
        armRepeatTimer(after: 1.0 / 60)
    }

    @discardableResult
    private func encodeLocked(_ pixelBuffer: CVPixelBuffer, pts: CMTime, isRepeat: Bool) -> Bool {
        guard let session else { return false }
        // VideoToolbox needs strictly increasing timestamps; a real frame can be older than a repeat just encoded.
        var pts = pts
        if lastPts.isValid && pts <= lastPts { pts = lastPts + CMTime(value: 1, timescale: 1000) }
        lastPts = pts
        lock.lock(); let key = forceKey; forceKey = false; lock.unlock()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
        let captureTime = pts
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample else { return }
            self.handle(sample, captureTime: captureTime, fallbackNow: hostNow, isRepeat: isRepeat)
        }
        return key
    }

    private func handle(_ sample: CMSampleBuffer, captureTime: CMTime, fallbackNow: CMTime, isRepeat: Bool) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if !isRepeat { stats.encodedFrame(captureToEncodedMs: max(0, CMTimeGetSeconds(now - captureTime) * 1000)) }
        var isKey = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = atts.first {
            isKey = !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        }
        if isKey, let fmt = CMSampleBufferGetFormatDescription(sample), let cfg = Self.annexBParameterSets(fmt) {
            onConfig?(cfg)
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var length = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let base = ptr else { return }
        // AVCC (4-byte length prefix) -> Annex-B
        var out = Data(capacity: length + 16)
        var off = 0
        let raw = UnsafeRawPointer(base)
        while off + 4 <= length {
            let n = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)))
            off += 4
            guard n > 0, off + n <= length else { break }
            out.append(contentsOf: Self.startCode)
            out.append(Data(bytes: raw + off, count: n))
            off += n
        }
        // S9: trailing AUD tells the Qualcomm decoder the access unit is complete, so it need not wait for the next frame.
        out.append(contentsOf: H264.accessUnitDelimiter)
        let pts = UInt64(max(0, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) * 1_000_000))
        onFrame?(isKey, isRepeat, pts, out)
    }

    private static func annexBParameterSets(_ fmt: CMFormatDescription) -> Data? {
        var count = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                 parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                 nalUnitHeaderLengthOut: nil) == noErr else { return nil }
        var d = Data()
        for i in 0..<count {
            var p: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                     nalUnitHeaderLengthOut: nil) == noErr, let p else { return nil }
            d.append(contentsOf: startCode)
            d.append(p, count: size)
        }
        return d
    }

    func stop() {
        encLock.lock(); repeatTimer?.cancel(); repeatTimer = nil; repeatBuffer = nil; encLock.unlock()
        if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(session) }
        session = nil
    }
}
