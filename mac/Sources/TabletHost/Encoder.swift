import Foundation
import VideoToolbox
import CoreMedia

/// Hardware H.264 encoder (S2): real-time, no B-frames, Annex-B output.
final class Encoder {
    /// (isKeyframe, ptsMicros, annexB payload, encodedHostTimeNs for stats)
    var onFrame: ((Bool, UInt64, Data) -> Void)?
    /// SPS+PPS in Annex-B, emitted on every keyframe (receiver dedups).
    var onConfig: ((Data) -> Void)?
    let stats: Stats

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceKey = true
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

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let session else { return }
        lock.lock(); let key = forceKey; forceKey = false; lock.unlock()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
        let captureTime = pts
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample else { return }
            self.handle(sample, captureTime: captureTime, fallbackNow: hostNow)
        }
    }

    private func handle(_ sample: CMSampleBuffer, captureTime: CMTime, fallbackNow: CMTime) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        stats.encodedFrame(captureToEncodedMs: max(0, CMTimeGetSeconds(now - captureTime) * 1000))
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
        let pts = UInt64(max(0, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) * 1_000_000))
        onFrame?(isKey, pts, out)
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
        if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(session) }
        session = nil
    }
}
