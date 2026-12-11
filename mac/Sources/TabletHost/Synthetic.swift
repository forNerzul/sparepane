import Foundation
import CoreVideo
import CoreMedia

/// Diagnostics only (TD_SYNTHETIC=1): feeds the encoder a moving test pattern at 60 fps so the
/// encode + network path can be verified without Screen Recording permission.
final class SyntheticSource {
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "td.synthetic")
    private var n = 0

    func start(encoder: Encoder, stats: Stats, width: Int, height: Int) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / 60)
        t.setEventHandler { [self] in
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            guard let pb else { return }
            CVPixelBufferLockBaseAddress(pb, [])
            memset(CVPixelBufferGetBaseAddressOfPlane(pb, 0), Int32(16 + (n * 3) % 200), CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * height)
            memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * height / 2)
            CVPixelBufferUnlockBaseAddress(pb, [])
            n += 1
            stats.captureFrame()
            encoder.encode(pb, pts: CMClockGetTime(CMClockGetHostTimeClock()))
        }
        t.resume(); timer = t
    }

    func stop() { timer?.cancel(); timer = nil }
}
