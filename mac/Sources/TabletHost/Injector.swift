import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

/// Turns touch packets into macOS mouse events on the virtual display (S4).
/// Driven only by packets from the loopback-only Server; owns no listener or IPC.
/// All state and posting happen on one serial queue so the network read path never blocks on event injection.
final class InputInjector {
    private let displayID: CGDirectDisplayID
    private let streamWidth: Int, streamHeight: Int
    private let queue = DispatchQueue(label: "td.input", qos: .userInteractive)
    // Double-click interval is re-read per tap so a System Settings change applies immediately.
    private var machine = GestureMachine(clock: { ProcessInfo.processInfo.systemUptime },
                                         doubleClickInterval: { NSEvent.doubleClickInterval })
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

    private func post(_ a: MouseAction) {
        // Bounds re-read on every use: the user may rearrange displays.
        let bounds = CGDisplayBounds(displayID)
        for d in eventDescriptors(for: a, streamWidth: streamWidth, streamHeight: streamHeight, bounds: bounds) { execute(d) }
    }

    /// Executes a descriptor; all decisions (types, points, click state, wheel values) were made by the pure translation.
    private func execute(_ d: EventDescriptor) {
        switch d {
        case .mouse(let type, let p, let clickState):
            guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
            if type != .mouseMoved { ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
            ev.post(tap: .cghidEventTap)
        case .scroll(let wheel1, let wheel2):
            let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: wheel1, wheel2: wheel2, wheel3: 0)
            ev?.post(tap: .cghidEventTap)
        }
    }
}
