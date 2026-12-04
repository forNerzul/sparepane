import Foundation
import CoreGraphics

/// Abstract mouse actions produced by the gesture state machine (S4). Points are in stream pixels.
enum MouseAction: Equatable {
    case down(x: Int, y: Int, clicks: Int)
    case dragged(x: Int, y: Int, clicks: Int)
    case up(x: Int, y: Int, clicks: Int)
    case move(x: Int, y: Int)
    case scroll(dx: Int, dy: Int)   // pixel units, natural direction (content follows the fingers)
}

/// Pure state machine: touch packets -> mouse actions. No side effects and no wall clock of its own
/// (time comes from the injected `clock`), so it is testable without posting events.
///
/// One finger: touch-down only moves the pointer ("pending"). The left button is pressed when that finger moves
/// more than `slop` stream px (then `dragged` follows, the press happening at the touch-down point) or lifts (tap).
/// A second finger arriving while pending (or pressed) means scroll; while pending that produces no button event.
struct GestureMachine {
    /// Movement of up to this many stream px (Euclidean) from the touch-down point is still a tap (finger jitter).
    static let slop = 2.0
    /// A tap within this many stream px of the previous tap can continue a multi-click.
    static let doubleClickDistance = 16.0

    private enum State { case idle, pending, pressed, scrolling, ignoring }
    private var state = State.idle
    private var pos: [(x: Double, y: Double)?] = [nil, nil]
    private var anchor = (x: 0, y: 0)         // touch-down point of the pending/pressed single finger
    private var last = (x: 0, y: 0)           // last point reported while the button is down
    private var clicks = 1                    // click state of the pending/pressed touch
    private var wasDrag = false
    private var downTime = 0.0
    private var lastTap: (time: Double, x: Int, y: Int, clicks: Int)?
    private var lastCentroid = (x: 0.0, y: 0.0)
    private var remainder = (x: 0.0, y: 0.0)
    private let clock: () -> Double
    private let doubleClickInterval: () -> Double

    init(clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         doubleClickInterval: @escaping () -> Double = { 0.5 }) {
        self.clock = clock; self.doubleClickInterval = doubleClickInterval
    }

    var buttonIsDown: Bool { state == .pressed }

    mutating func handle(_ e: TouchEvent, streamWidth: Int, streamHeight: Int) -> [MouseAction] {
        let i = Int(e.pointerIndex)
        guard i < 2 else { return [] }
        let x = min(max(Int(e.x), 0), max(streamWidth - 1, 0)), y = min(max(Int(e.y), 0), max(streamHeight - 1, 0))
        var out: [MouseAction] = []
        switch e.action {
        case .cancel:
            return reset()
        case .down:
            pos[i] = (Double(x), Double(y))
            if e.pointerCount <= 1 {
                // A new gesture; if a button was somehow still held (lost up), release it first.
                out += releaseIfDown()
                pos[1 - i] = nil
                state = .pending; anchor = (x, y); last = (x, y); wasDrag = false
                downTime = clock()
                clicks = nextClickCount(x, y, at: downTime)
                out.append(.move(x: x, y: y))
            } else if state == .pending || state == .pressed || state == .idle {
                out += releaseIfDown()
                beginScroll(&out)
            }
        case .move:
            pos[i] = (Double(x), Double(y))
            switch state {
            case .pending, .pressed:
                if e.pointerCount >= 2 { out += releaseIfDown(); beginScroll(&out); break }
                if state == .pending {
                    let d = hypot(Double(x - anchor.x), Double(y - anchor.y))
                    if d <= Self.slop { break }
                    // Press now, at the touch-down point, then drag from there.
                    state = .pressed; wasDrag = true; lastTap = nil
                    out.append(.down(x: anchor.x, y: anchor.y, clicks: clicks))
                }
                last = (x, y); out.append(.dragged(x: x, y: y, clicks: clicks))
            case .scrolling:
                guard let c = centroid() else { break }
                remainder.x += c.x - lastCentroid.x; remainder.y += c.y - lastCentroid.y
                lastCentroid = c
                let dx = Int(remainder.x.rounded(.towardZero)), dy = Int(remainder.y.rounded(.towardZero))
                remainder.x -= Double(dx); remainder.y -= Double(dy)
                if dx != 0 || dy != 0 { out.append(.scroll(dx: dx, dy: dy)) }
            case .idle, .ignoring: break
            }
        case .up:
            switch state {
            case .pending:
                // Tap: press and release at the touch-down point.
                out.append(.down(x: anchor.x, y: anchor.y, clicks: clicks))
                out.append(.up(x: anchor.x, y: anchor.y, clicks: clicks))
                lastTap = (downTime, anchor.x, anchor.y, clicks)
                state = .idle; pos = [nil, nil]
            case .pressed:
                out.append(.up(x: x, y: y, clicks: clicks)); state = .idle; pos = [nil, nil]
            case .scrolling, .ignoring:
                // Any finger leaving ends the scroll; wait for all fingers up before a new gesture.
                pos[i] = nil
                state = e.pointerCount <= 1 ? .idle : .ignoring
                if state == .idle { pos = [nil, nil] }
            case .idle: pos = [nil, nil]
            }
        }
        return out
    }

    /// Cancel / client disconnect: release anything held, stop scrolling.
    mutating func reset() -> [MouseAction] {
        let out = releaseIfDown()
        state = .idle; pos = [nil, nil]; remainder = (0, 0)
        return out
    }

    private mutating func releaseIfDown() -> [MouseAction] {
        guard state == .pressed else { return [] }
        state = .idle
        return [.up(x: last.x, y: last.y, clicks: clicks)]
    }

    /// Click state for a touch-down at (x, y): continues the previous tap's count (max 3, then back to 1)
    /// when it came within the double-click interval and `doubleClickDistance`.
    private func nextClickCount(_ x: Int, _ y: Int, at t: Double) -> Int {
        guard let p = lastTap, t - p.time <= doubleClickInterval(), t >= p.time,
              hypot(Double(x - p.x), Double(y - p.y)) <= Self.doubleClickDistance, p.clicks < 3 else { return 1 }
        return p.clicks + 1
    }

    private func centroid() -> (x: Double, y: Double)? {
        let pts = pos.compactMap { $0 }
        guard !pts.isEmpty else { return nil }
        return (pts.map(\.x).reduce(0, +) / Double(pts.count), pts.map(\.y).reduce(0, +) / Double(pts.count))
    }

    private mutating func beginScroll(_ out: inout [MouseAction]) {
        guard let c = centroid() else { state = .ignoring; return }
        state = .scrolling; lastCentroid = c; remainder = (0, 0)
        out.append(.move(x: Int(c.x.rounded()), y: Int(c.y.rounded())))
    }
}

/// Stream pixels -> global display coordinates, clamped to the display bounds (re-read by the caller at use time).
func mapToDisplay(x: Int, y: Int, streamWidth: Int, streamHeight: Int, bounds: CGRect) -> CGPoint {
    func axis(_ v: Int, _ n: Int, _ origin: CGFloat, _ extent: CGFloat) -> CGFloat {
        let c = CGFloat(min(max(v, 0), max(n - 1, 0)))
        let span = max(extent - 1, 0)
        let off = n > 1 ? c * span / CGFloat(n - 1) : 0
        return origin + min(max(off, 0), span)
    }
    return CGPoint(x: axis(x, streamWidth, bounds.minX, bounds.width), y: axis(y, streamHeight, bounds.minY, bounds.height))
}

/// What the injector must post for one action. Pure, so the translation is asserted in the self-test.
enum EventDescriptor: Equatable {
    case mouse(CGEventType, CGPoint, clickState: Int)   // clickState 0 for plain moves (field not set)
    case scroll(wheel1: Int32, wheel2: Int32)           // pixel units, vertical then horizontal
}

func eventDescriptors(for a: MouseAction, streamWidth: Int, streamHeight: Int, bounds: CGRect) -> [EventDescriptor] {
    func p(_ x: Int, _ y: Int) -> CGPoint { mapToDisplay(x: x, y: y, streamWidth: streamWidth, streamHeight: streamHeight, bounds: bounds) }
    func wheel(_ v: Int) -> Int32 { Int32(min(max(v, Int(Int32.min)), Int(Int32.max))) }
    switch a {
    case .move(let x, let y): return [.mouse(.mouseMoved, p(x, y), clickState: 0)]
    case .down(let x, let y, let c): return [.mouse(.mouseMoved, p(x, y), clickState: 0), .mouse(.leftMouseDown, p(x, y), clickState: c)]
    case .dragged(let x, let y, let c): return [.mouse(.leftMouseDragged, p(x, y), clickState: c)]
    case .up(let x, let y, let c): return [.mouse(.leftMouseUp, p(x, y), clickState: c)]
    case .scroll(let dx, let dy):
        // CGEvent scroll wheel (pixel units): positive wheel1 = scroll up, i.e. content moves DOWN; positive wheel2 =
        // scroll left, i.e. content moves RIGHT. Fingers moving down/right (dy/dx > 0) must drag the content with
        // them (natural scrolling), so the wheel values equal dy/dx unchanged: no sign flip.
        // Caveat: synthetic events are assumed not to be re-inverted by the system "natural scrolling" setting.
        return [.scroll(wheel1: wheel(dy), wheel2: wheel(dx))]
    }
}
