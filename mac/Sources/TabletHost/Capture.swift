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
        stats.captureFrame()
        lastBuffer = pb
        lastEncode = Date()
        encoder.encode(pb, pts: CMSampleBufferGetPresentationTimeStamp(sb))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { onFailure?(error) }

    func stop() { timer?.cancel(); stream?.stopCapture { _ in } }
}
