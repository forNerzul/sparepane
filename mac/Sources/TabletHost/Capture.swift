import Foundation
import ScreenCaptureKit
import CoreMedia

/// ScreenCaptureKit capture of the virtual display only (S2).
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "td.capture", qos: .userInteractive)
    private let encoder: Encoder
    private let stats: Stats
    private var lastBuffer: CVPixelBuffer?
    private var lastEncode = Date()
    private var timer: DispatchSourceTimer?
    var onFailure: ((Error) -> Void)?

    init(encoder: Encoder, stats: Stats) { self.encoder = encoder; self.stats = stats }

    func start(displayID: CGDirectDisplayID, width: Int, height: Int) async throws {
        var display: SCDisplay?
        for _ in 0..<50 {   // the virtual display can take a moment to show up
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            display = content.displays.first { $0.displayID == displayID }
            if display != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let display else { throw NSError(domain: "Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "virtual display \(displayID) not found by ScreenCaptureKit"]) }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = width; cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.queueDepth = 3
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = false   // S10: the tablet draws the pointer locally
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        // SCK only delivers frames on change: re-encode the last frame when a keyframe is due on a static screen.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in
            guard let self, let buf = self.lastBuffer else { return }
            let idle = Date().timeIntervalSince(self.lastEncode)
            if (self.encoder.keyframePending && idle > 0.05) || idle > 2 {
                self.encoder.requestKeyframe()
                self.encoder.encode(buf, pts: CMClockGetTime(CMClockGetHostTimeClock()))
                self.lastEncode = Date()
            }
        }
        t.resume(); timer = t
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        if Self.debug { logFrame(atts.first!, sb) }
        stats.captureFrame()
        // S11a: a pointer-only move re-composites windows with identical pixels: do not encode, send or arm repeats for it.
        let info = atts.first!
        let rects = (info[.dirtyRects] as? [Any])?.compactMap { ($0 as? NSValue)?.rectValue ?? ($0 as? CGRect) ?? CGRect(dictionaryRepresentation: $0 as! CFDictionary) }
        let content = (info[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let scale = (content?.width ?? 0) > 0 ? Double(CVPixelBufferGetWidth(pb)) / Double(content!.width) : 1
        let unchanged = !encoder.keyframePending && !frameChanged(pb, since: lastBuffer, dirtyRects: rects, scale: scale)
        if Self.debug { print("[capture-debug] -> \(unchanged ? "skipped (pixels identical)" : "encoded") \(lastBuffer.map { lumaDiffStats(pb, $0) }.map { "diffpx=\($0.count) maxdelta=\($0.maxDelta)" } ?? "")") }
        if unchanged {
            stats.skippedFrame()
            return
        }
        lastBuffer = pb
        lastEncode = Date()
        encoder.encode(pb, pts: CMSampleBufferGetPresentationTimeStamp(sb))
    }

    /// TD_CAPTURE_DEBUG=1 (diagnostics, S11a): per complete frame, the dirty rects (count / area %), contentRect and displayTime.
    private static let debug = ProcessInfo.processInfo.environment["TD_CAPTURE_DEBUG"] != nil
    private func logFrame(_ info: [SCStreamFrameInfo: Any], _ sb: CMSampleBuffer) {
        let rects = (info[.dirtyRects] as? [Any])?.compactMap { ($0 as? NSValue)?.rectValue ?? ($0 as? CGRect) ?? CGRect(dictionaryRepresentation: $0 as! CFDictionary) } ?? []
        let area = rects.reduce(0.0) { $0 + Double($1.width * $1.height) }
        let content = (info[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let t = (info[.displayTime] as? UInt64) ?? 0
        print("[capture-debug] rects " + rects.prefix(4).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }.joined(separator: " | "))
        print(String(format: "[capture-debug] dirtyRects=%d area=%.3f%% contentRect=%@ displayTime=%llu pts=%.4f",
                     rects.count, area / Double(CVPixelBufferGetWidth(CMSampleBufferGetImageBuffer(sb)!) * CVPixelBufferGetHeight(CMSampleBufferGetImageBuffer(sb)!)) * 100,
                     content.map { "\($0)" } ?? "nil", t, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { onFailure?(error) }

    func stop() { timer?.cancel(); stream?.stopCapture { _ in } }
}
