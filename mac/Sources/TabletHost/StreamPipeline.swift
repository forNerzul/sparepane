import Foundation
import CoreGraphics

/// Everything that depends on the client's panel size (S2): virtual display, encoder, capture (or the synthetic source), input
/// injector and pointer tracker. Shared by the CLI host (main.swift) and the menu bar app (HostRuntime). `configure(plan:)` builds
/// it for a plan and rebuilds it when the plan changes (tablet -> phone); an identical plan is a no-op, so the tablet's reconnects
/// keep the same display. `configure`/`stop` run on a dedicated serial queue (never the main queue: the display callbacks and the
/// capture setup need main to stay free); the Server's connection threads reach it through `Server.onClientPanel`, bounded wait.
final class StreamPipeline {
    enum Source { case capture, synthetic, none }

    private let server: Server
    private let stats: Stats
    private let source: Source
    /// Capture failed to start (`started == false`) or stopped later; called on the main thread.
    var onCaptureFailure: ((Error, _ started: Bool) -> Void)?

    private let lock = NSLock()   // guards the objects the Server's threads read (encoder, injector, cursor)
    private var _encoder: Encoder?, _injector: InputInjector?, _cursor: CursorTracker?
    private var display: VirtualDisplay?
    private var capture: Capture?
    private var synthetic: SyntheticSource?
    private let queue = DispatchQueue(label: "sparepane.pipeline")
    private var generation = 0
    private var stopped = false
    private(set) var plan: DisplayPlan?
    private var lastPanel: ClientPanel?
    private var hidpiMode: HiDPIMode
    var displayID: CGDirectDisplayID? { display?.displayID }

    init(server: Server, stats: Stats, source: Source, hidpiMode: HiDPIMode = .auto) {
        self.server = server; self.stats = stats; self.source = source; self.hidpiMode = hidpiMode
    }

    private var encoder: Encoder? { lock.lock(); defer { lock.unlock() }; return _encoder }
    private var injector: InputInjector? { lock.lock(); defer { lock.unlock() }; return _injector }
    private var cursor: CursorTracker? { lock.lock(); defer { lock.unlock() }; return _cursor }

    /// Wires the Server's callbacks to whatever the current pipeline is (they never hold a stale encoder/injector).
    func install() {
        server.onKeyframeRequest = { [weak self] in self?.encoder?.requestKeyframe() }
        server.onTouch = { [weak self] in self?.injector?.handle($0) }
        server.onClientPanel = { [weak self] panel in
            guard let self else { return nil }
            var result: (UInt16, UInt16)?
            let done = DispatchSemaphore(value: 0)
            self.queue.async { result = self.reconfigure(panel: panel); done.signal() }
            guard done.wait(timeout: .now() + 20) == .success else { print("[display] reconfiguration timed out"); return nil }
            return result
        }
    }

    /// Pipeline queue: the stream size for this client's panel, nil if the display could not be built.
    private func reconfigure(panel: ClientPanel) -> (UInt16, UInt16)? {
        guard !stopped else { return nil }
        lastPanel = panel
        let p = DisplayPlanner.plan(panel: panel, mode: hidpiMode)
        do { try build(plan: p) } catch {
            print("[display] cannot configure for panel \(panel.width)x\(panel.height): \(error.localizedDescription)")
            if self.plan == nil { server.dropCurrent() }   // the old pipeline is gone: do not leave its client frozen
            return nil
        }
        return (UInt16(p.streamWidth), UInt16(p.streamHeight))
    }

    /// Changes the HiDPI mode (any thread; runs on the pipeline queue). When a client is connected and the plan for its panel changes,
    /// the client is dropped; its reconnect rebuilds the pipeline and receives the new host hello size. Without a client the next
    /// connection simply uses the new mode.
    func setHiDPIMode(_ mode: HiDPIMode) {
        queue.async { [self] in
            guard !stopped, mode != hidpiMode else { return }
            hidpiMode = mode
            guard server.hasClient, let panel = lastPanel else { return }
            let p = DisplayPlanner.plan(panel: panel, mode: mode)
            guard p != plan else { return }
            // Drop only: the reconnect goes through Server.panelLock -> reconfigure, which rebuilds for the new mode. Rebuilding here would
            // swap the encoder under the connected client (frames of the new size before its hello) outside that lock.
            print("[display] HiDPI \(mode.rawValue): reconnecting the client to apply it")
            server.dropCurrent()
        }
    }

    /// Builds (or rebuilds) display, encoder, capture, injector and pointer tracker for `plan`.
    func configure(plan p: DisplayPlan) throws { try queue.sync { try build(plan: p) } }

    private func build(plan p: DisplayPlan) throws {
        if p == plan, display != nil { return }
        let rebuilding = plan != nil
        teardown()
        if rebuilding { Self.waitUntilGone(display: oldID) }
        guard let d = VirtualDisplay(plan: p) else { throw RuntimeError("could not create the virtual display") }
        let enc: Encoder
        do { enc = try Encoder(width: p.streamWidth, height: p.streamHeight, stats: stats) } catch { throw RuntimeError("encoder: \(error)") }
        let server = self.server
        enc.onConfig = { server.publish(config: $0) }
        enc.onFrame = { isKey, isRepeat, pts, data in server.publish(frame: data, isKey: isKey, isRepeat: isRepeat, pts: pts) }
        let inj = InputInjector(displayID: d.displayID, streamWidth: p.streamWidth, streamHeight: p.streamHeight)
        let cur = CursorTracker(displayID: d.displayID, streamWidth: p.streamWidth, streamHeight: p.streamHeight, server: server)
        cur.prime()
        if server.hasClient { cur.wake() }
        lock.lock(); _encoder = enc; _injector = inj; _cursor = cur; lock.unlock()
        display = d; plan = p
        generation += 1
        let gen = generation
        print("[display] \(p.hiDPI ? "HiDPI " : "")\(p.logicalWidth)x\(p.logicalHeight) points (\(p.pixelWidth)x\(p.pixelHeight) px), stream \(p.streamWidth)x\(p.streamHeight), id \(d.displayID) bounds \(CGDisplayBounds(d.displayID))")
        switch source {
        case .none: break
        case .synthetic:
            let s = SyntheticSource(); s.start(encoder: enc, stats: stats, width: p.streamWidth, height: p.streamHeight); synthetic = s
        case .capture:
            let c = Capture(encoder: enc, stats: stats)
            capture = c
            c.onFailure = { [weak self] err in DispatchQueue.main.async { if self?.generation == gen { self?.onCaptureFailure?(err, false) } } }
            let id = d.displayID
            Task { @MainActor [weak self] in
                do { try await c.start(displayID: id, width: p.streamWidth, height: p.streamHeight) } catch {
                    if self?.generation == gen { self?.onCaptureFailure?(error, true) } else { c.stop() }
                    return
                }
                if self?.generation != gen { c.stop() } else { print("[capture] started \(p.streamWidth)x\(p.streamHeight)") }
            }
        }
    }

    private var oldID: CGDirectDisplayID = 0

    private func teardown() {
        generation += 1
        oldID = display?.displayID ?? 0
        plan = nil
        injector?.releaseAllSync()   // never leave the mouse button down
        cursor?.stop()
        capture?.onFailure = nil; capture?.stop()
        synthetic?.stop()
        if let e = encoder { e.onFrame = nil; e.onConfig = nil; e.stop() }   // no stale-size frame may reach the Server afterwards
        lock.lock(); _encoder = nil; _injector = nil; _cursor = nil; lock.unlock()
        capture = nil; synthetic = nil
        display = nil
    }

    /// The old virtual display is removed asynchronously by the system; wait (bounded) so the next one does not clash with it.
    private static func waitUntilGone(display id: CGDirectDisplayID) {
        guard id != 0 else { return }
        for _ in 0..<30 {
            var ids = [CGDirectDisplayID](repeating: 0, count: 32); var n: UInt32 = 0
            CGGetOnlineDisplayList(32, &ids, &n)
            if !ids.prefix(Int(n)).contains(id) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        print("[display] warning: previous virtual display \(id) is still online")
    }

    func wakeCursor() { cursor?.wake() }
    func releaseInput() { injector?.releaseAll() }
    func releaseInputSync() { injector?.releaseAllSync() }

    func stop() {
        queue.sync { stopped = true; teardown() }
    }
}
