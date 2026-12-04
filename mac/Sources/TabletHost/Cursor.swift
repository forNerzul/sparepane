import Foundation
import CoreGraphics
import AppKit

/// Pointer position in stream pixels (S10): the HOTSPOT of the cursor; hidden when it is not on the virtual display.
struct CursorPosition: Equatable {
    var visible: Bool
    var x: UInt16
    var y: UInt16
}

/// Cursor image (S10): RGBA8, premultiplied alpha, in stream pixels (scaled by stream pixels per display point, S2), hotspot in pixels from the top-left.
struct CursorImage: Equatable {
    var width: Int, height: Int, hotX: Int, hotY: Int
    var rgba: [UInt8]
}

/// Maps the global pointer location (the hotspot, Quartz points, y down) to stream pixels. Visible only inside
/// `bounds` (half-open: the right/bottom edge belongs to the next display); hidden is always (0, 0) so that
/// hidden -> hidden is "unchanged".
func cursorPosition(global: CGPoint, bounds: CGRect, streamWidth: Int, streamHeight: Int) -> CursorPosition {
    guard bounds.width > 0, bounds.height > 0, bounds.contains(global) else { return CursorPosition(visible: false, x: 0, y: 0) }
    let x = Int(((global.x - bounds.minX) * Double(streamWidth) / bounds.width).rounded(.down))
    let y = Int(((global.y - bounds.minY) * Double(streamHeight) / bounds.height).rounded(.down))
    return CursorPosition(visible: true, x: UInt16(max(0, min(x, streamWidth - 1))), y: UInt16(max(0, min(y, streamHeight - 1))))
}

/// Built-in arrow, used when the system cursor cannot be read. Opaque tip at the hotspot (0, 0).
func fallbackArrow() -> CursorImage {
    let w = 12, h = 19
    var px = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<16 {
        for x in 0...min(y, 10) {
            let edge = x == 0 || x == y || x == 10 || y == 15
            let v: UInt8 = edge ? 0 : 255
            let i = (y * w + x) * 4
            px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = 255
        }
    }
    return CursorImage(width: w, height: h, hotX: 0, hotY: 0, rgba: px)
}

/// Renders a cursor to premultiplied RGBA. `scale` = stream pixels per display point: 1 when the stream is the 1:1 display (the
/// tablet), otherwise (HiDPI / downscaled stream, S2) the cursor is scaled so it keeps its size relative to the content.
/// Nil if it cannot be drawn.
func renderCursor(_ c: NSCursor, scale: Double = 1) -> CursorImage? {
    let img = c.image
    let pw = Int(img.size.width.rounded(.up)), ph = Int(img.size.height.rounded(.up))
    let k = scale.isFinite && scale > 0 ? scale : 1
    let w = Int((Double(pw) * k).rounded(.up)), h = Int((Double(ph) * k).rounded(.up))
    guard pw > 0, ph > 0, w > 0, h > 0, w <= Proto.maxCursorEdge, h <= Proto.maxCursorEdge else { return nil }
    var rect = CGRect(x: 0, y: 0, width: w, height: h)
    var cg: CGImage?
    // Prefer the real 1x bitmap; otherwise let AppKit pick a representation and scale it.
    if k == 1, let rep = img.representations.first(where: { $0.pixelsWide == w && $0.pixelsHigh == h }) as? NSBitmapImageRep { cg = rep.cgImage }
    if cg == nil { cg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil) }
    guard let cg, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = ctx.data else { return nil }
    ctx.interpolationQuality = .high
    ctx.draw(cg, in: rect)
    let bytes = [UInt8](UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w * h * 4))
    let hx = max(0, min(Int((c.hotSpot.x * k).rounded()), w - 1)), hy = max(0, min(Int((c.hotSpot.y * k).rounded()), h - 1))
    return CursorImage(width: w, height: h, hotX: hx, hotY: hy, rgba: bytes)
}

/// Orders what the tablet sees when the pointer enters the virtual display (S11c): the cursor image must be
/// published before the first visible position. Pure state machine, confined to one queue by its owner.
struct EnterGate {
    enum Action: Equatable {
        case none                      // unchanged: nothing to do
        case publish(CursorPosition)   // publish this position now
        case imageThenPublish          // check/publish the cursor image first, then call imageReady()
        case hold                      // an image check is in flight: the newest position goes out after it
    }
    private(set) var last: CursorPosition?
    private(set) var awaitingImage = false
    mutating func position(_ p: CursorPosition) -> Action {
        if p == last { return .none }
        let wasVisible = last?.visible == true
        last = p
        if awaitingImage { return .hold }   // (the very first position, even hidden, is published: a new client learns the state)
        if p.visible && !wasVisible { awaitingImage = true; return .imageThenPublish }
        return .publish(p)
    }
    /// The image check finished: the newest position to publish (nil if no check was pending).
    mutating func imageReady() -> CursorPosition? {
        guard awaitingImage else { return nil }
        awaitingImage = false
        return last
    }
    /// No client: forget everything, so a reconnect starts with an image check.
    mutating func reset() { last = nil; awaitingImage = false }
}

/// Tracks the Mac pointer (S10) and publishes position changes and cursor image changes to the server.
/// Position: polled at 240 Hz with CGEventCreate(nil) (no extra permission, unlike an event tap which needs Input
/// Monitoring), ONLY while a client is connected (S11b): `wake()` (client connected) starts the timers and a tick
/// about once a second stops them when the client is gone; no timer runs while idle. Image: NSCursor.currentSystem,
/// polled at 30 Hz on the main queue only while the pointer is on the virtual display, compared by content.
/// Everything position-related lives on `posQueue` (S11d, R3-002); the main queue only sees `onDisplay` (locked).
/// On entering the display the image is checked on the main queue and published BEFORE the first visible
/// position (S11c, EnterGate).
final class CursorTracker {
    private let displayID: CGDirectDisplayID
    private let streamWidth: Int, streamHeight: Int
    private let server: Server
    private let posQueue = DispatchQueue(label: "td.cursor.pos", qos: .userInteractive)
    private static let hz = 240
    private var posTimer: DispatchSourceTimer?     // posQueue only
    private var imageTimer: DispatchSourceTimer?   // posQueue only
    private var gate = EnterGate()                 // posQueue only
    private var ticks = 0                          // posQueue only
    private let flagLock = NSLock()
    private var onDisplayFlag = false              // written on posQueue, read on main: guarded by flagLock
    private var lastImage: CursorImage?            // main queue only
    private var warnedFallback = false             // main queue only

    init(displayID: CGDirectDisplayID, streamWidth: Int, streamHeight: Int, server: Server) {
        self.displayID = displayID; self.streamWidth = streamWidth; self.streamHeight = streamHeight
        self.server = server
    }

    private var onDisplay: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return onDisplayFlag }
        set { flagLock.lock(); onDisplayFlag = newValue; flagLock.unlock() }
    }

    /// Once at startup (main queue): renders the current cursor so that the very first client gets an image right after the hello.
    func prime() { DispatchQueue.main.async { [self] in checkImage() } }

    /// A client connected (any thread): start polling if it is not running.
    func wake() {
        posQueue.async { [self] in
            guard posTimer == nil else { return }
            gate.reset(); ticks = 0
            let p = DispatchSource.makeTimerSource(queue: posQueue)   // not .strict: let the system coalesce a little
            p.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / Self.hz), leeway: .milliseconds(1))
            p.setEventHandler { [weak self] in self?.tick() }
            p.resume(); posTimer = p
            let i = DispatchSource.makeTimerSource(queue: .main)
            i.schedule(deadline: .now(), repeating: 1.0 / 30, leeway: .milliseconds(10))
            i.setEventHandler { [weak self] in
                guard let self, self.onDisplay else { return }
                self.checkImage()
            }
            i.resume(); imageTimer = i
        }
    }

    func stop() { posQueue.async { [self] in idle() } }

    private func idle() {   // posQueue
        posTimer?.cancel(); posTimer = nil
        imageTimer?.cancel(); imageTimer = nil
        onDisplay = false
    }

    private func tick() {   // posQueue
        ticks += 1
        if ticks % Self.hz == 0 && !server.hasClient { idle(); return }   // checked ~1/s so the 240 Hz path stays lock-free
        guard let loc = CGEvent(source: nil)?.location else { return }
        let pos = cursorPosition(global: loc, bounds: CGDisplayBounds(displayID), streamWidth: streamWidth, streamHeight: streamHeight)
        switch gate.position(pos) {
        case .none: break
        case .hold: onDisplay = pos.visible
        case .publish(let p): onDisplay = p.visible; server.publish(cursor: p)
        case .imageThenPublish:
            onDisplay = true
            DispatchQueue.main.async { [self] in
                checkImage()   // publishes the image (if it changed) before we get to publish the position
                posQueue.async { [self] in if let p = gate.imageReady() { onDisplay = p.visible; server.publish(cursor: p) } }
            }
        }
    }

    private func checkImage() {   // main queue
        let img: CursorImage
        let b = CGDisplayBounds(displayID)
        let pointScale = b.width > 0 ? Double(streamWidth) / b.width : 1
        if let cur = NSCursor.currentSystem, let r = renderCursor(cur, scale: pointScale) { img = r }
        else {
            if !warnedFallback { warnedFallback = true; print("[cursor] system cursor not readable: using the built-in arrow") }
            img = fallbackArrow()
        }
        guard img != lastImage else { return }
        lastImage = img
        server.publish(cursor: img)
    }
}
