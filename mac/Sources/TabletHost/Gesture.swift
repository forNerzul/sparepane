import Foundation
import CoreGraphics

/// Abstract mouse actions produced by the gesture state machine (S4). Points are in stream pixels.
enum MouseAction: Equatable {
    case down(x: Int, y: Int)
    case dragged(x: Int, y: Int)
    case up(x: Int, y: Int)
    case move(x: Int, y: Int)
    case scroll(dx: Int, dy: Int)   // pixel units, natural direction (content follows the fingers)
}

/// Pure state machine: touch packets -> mouse actions. No side effects, so it is testable without posting events.
struct GestureMachine {
    private enum State { case idle, single, scrolling, ignoring }
    private var state = State.idle
    private var pos: [(x: Double, y: Double)?] = [nil, nil]
    private var last = (x: 0, y: 0)          // last point reported while the button is down
    private var lastCentroid = (x: 0.0, y: 0.0)
    private var remainder = (x: 0.0, y: 0.0)

    var buttonIsDown: Bool { state == .single }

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
                state = .single; last = (x, y)
                out.append(.down(x: x, y: y))
            } else if state == .single || state == .idle {
                out += releaseIfDown()
                beginScroll(&out)
            }
        case .move:
            pos[i] = (Double(x), Double(y))
            switch state {
            case .single:
                if e.pointerCount >= 2 { out += releaseIfDown(); beginScroll(&out) }
                else { last = (x, y); out.append(.dragged(x: x, y: y)) }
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
            case .single:
                out.append(.up(x: x, y: y)); state = .idle; pos = [nil, nil]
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
        guard state == .single else { return [] }
        state = .idle
        return [.up(x: last.x, y: last.y)]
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
