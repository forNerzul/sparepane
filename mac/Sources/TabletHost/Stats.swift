import Foundation

struct StatsSnapshot: Equatable {
    var connected = false
    var captureFps = 0.0, sentFps = 0.0, droppedFrames = 0, cursorPerSec = 0.0
    var captureToEncodedMs = 0.0, encodedToSentMs = 0.0
    /// Host-side video latency: capture -> encoded -> queued/sent.
    var videoLatencyMs: Double { captureToEncodedMs + encodedToSentMs }
}

/// Periodic stats (S7): fps and average per-stage time, printed to stdout every ~2 s.
final class Stats {
    private let lock = NSLock()
    private var captured = 0, encoded = 0, sent = 0, dropped = 0, cursor = 0, skipped = 0
    private var captureToEncodedMs = 0.0, encodedToSentMs = 0.0
    private var timer: DispatchSourceTimer?
    private var last = Date()
    /// Menu bar app: receives every report; with `printReports = false` nothing is written to stdout.
    var onReport: ((StatsSnapshot) -> Void)?
    var printReports = true

    func start(clientProvider: @escaping () -> Bool) {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.report(connected: clientProvider()) }
        t.resume(); timer = t
    }

    func stop() { timer?.cancel(); timer = nil; onReport = nil }

    func captureFrame() { lock.lock(); captured += 1; lock.unlock() }
    func encodedFrame(captureToEncodedMs ms: Double) {
        lock.lock(); encoded += 1; captureToEncodedMs += ms; lock.unlock()
    }
    func sentFrame(encodedToSentMs ms: Double) {
        lock.lock(); sent += 1; encodedToSentMs += ms; lock.unlock()
    }
    func cursorPacket() { lock.lock(); cursor += 1; lock.unlock() }
    func skippedFrame() { lock.lock(); skipped += 1; lock.unlock() }
    func droppedFrame() { lock.lock(); dropped += 1; lock.unlock() }

    private func report(connected: Bool) {
        lock.lock()
        let now = Date(), dt = now.timeIntervalSince(last); last = now
        let c = captured, e = encoded, s = sent, d = dropped, cu = cursor, sk = skipped
        let ce = e > 0 ? captureToEncodedMs / Double(e) : 0
        let es = s > 0 ? encodedToSentMs / Double(s) : 0
        captured = 0; encoded = 0; sent = 0; dropped = 0; cursor = 0; skipped = 0; captureToEncodedMs = 0; encodedToSentMs = 0
        lock.unlock()
        onReport?(StatsSnapshot(connected: connected, captureFps: Double(c) / dt, sentFps: Double(s) / dt, droppedFrames: d,
                                cursorPerSec: Double(cu) / dt, captureToEncodedMs: ce, encodedToSentMs: es))
        guard printReports else { return }
        let f = { (n: Int) in String(format: "%.1f", Double(n) / dt) }
        print(String(format: "[stats] client=%@ capture=%@ fps unchanged=%@ fps encode=%@ fps sent=%@ fps dropped=%d cursor=%@ pos/s capture->encoded=%.2f ms encoded->sent=%.2f ms",
                     connected ? "yes" : "no", f(c), f(sk), f(e), f(s), d, f(cu), ce, es))
        fflush(stdout)
    }
}
