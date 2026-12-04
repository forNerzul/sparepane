import Foundation
import CoreGraphics
import ApplicationServices

/// Turns touch packets into macOS mouse events on the virtual display (S4).
/// Driven only by packets from the loopback-only Server; owns no listener or IPC.
/// All state and posting happen on one serial queue so the network read path never blocks on event injection.
final class InputInjector {
    private let displayID: CGDirectDisplayID
    private let streamWidth: Int, streamHeight: Int
    private let queue = DispatchQueue(label: "td.input", qos: .userInteractive)
    private var machine = GestureMachine()
    private let source = CGEventSource(stateID: .hidSystemState)
    let trusted: Bool

    static let accessibilityHelp = """
    [input] Accessibility permission is missing: touch input will be IGNORED (video keeps streaming).
    Grant it in System Settings -> Privacy & Security -> Accessibility to the app that launched this
    binary (Terminal, iTerm, ...), then fully quit and relaunch that app and run again.
    """

    init(displayID: CGDirectDisplayID, streamWidth: Int, streamHeight: Int) {
        self.displayID = displayID; self.streamWidth = streamWidth; self.streamHeight = streamHeight
        trusted = AXIsProcessTrusted()
        if !trusted { print(Self.accessibilityHelp) } else { print("[input] Accessibility granted: touch input enabled") }
    }

    func handle(_ e: TouchEvent) {
        guard trusted else { return }
        queue.async { [self] in
            let actions = machine.handle(e, streamWidth: streamWidth, streamHeight: streamHeight)
            actions.forEach(post)
        }
    }

    /// Client disconnected / replaced: never leave the button stuck down.
    func releaseAll() {
        guard trusted else { return }
        queue.async { [self] in machine.reset().forEach(post) }
    }

    /// Process exit: release synchronously, because an async release is lost when exit() follows it.
    /// Must not be called from the input queue itself (it would deadlock).
    func releaseAllSync() {
        guard trusted else { return }
        queue.sync { [self] in machine.reset().forEach(post) }
    }

    private func point(_ x: Int, _ y: Int) -> CGPoint {
        // Bounds re-read on every use: the user may rearrange displays.
        mapToDisplay(x: x, y: y, streamWidth: streamWidth, streamHeight: streamHeight, bounds: CGDisplayBounds(displayID))
    }

    private func post(_ a: MouseAction) {
        switch a {
        case .down(let x, let y):
            let p = point(x, y)
            mouse(.mouseMoved, p)
            mouse(.leftMouseDown, p)
        case .dragged(let x, let y): mouse(.leftMouseDragged, point(x, y))
        case .up(let x, let y): mouse(.leftMouseUp, point(x, y))
        case .move(let x, let y): mouse(.mouseMoved, point(x, y))
        case .scroll(let dx, let dy):
            // Natural direction: positive wheel values move content down/right, i.e. follow the fingers.
            let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                             wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
            ev?.post(tap: .cghidEventTap)
        }
    }

    private func mouse(_ type: CGEventType, _ p: CGPoint) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        if type != .mouseMoved { ev.setIntegerValueField(.mouseEventClickState, value: 1) }
        ev.post(tap: .cghidEventTap)
    }
}
