import Foundation
import CoreGraphics
import AppKit

/// Pointer position in stream pixels (S10): the HOTSPOT of the cursor; hidden when it is not on the virtual display.
struct CursorPosition: Equatable {
    var visible: Bool
    var x: UInt16
    var y: UInt16
}

/// Cursor image (S10): RGBA8, premultiplied alpha, 1 point = 1 pixel, hotspot in pixels from the top-left.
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

/// Renders a cursor at 1x (the virtual display is non-HiDPI, 1:1) to premultiplied RGBA. Nil if it cannot be drawn.
func renderCursor(_ c: NSCursor) -> CursorImage? {
    let img = c.image
    let w = Int(img.size.width.rounded(.up)), h = Int(img.size.height.rounded(.up))
    guard w > 0, h > 0, w <= Proto.maxCursorEdge, h <= Proto.maxCursorEdge else { return nil }
    var rect = CGRect(x: 0, y: 0, width: w, height: h)
    var cg: CGImage?
    // Prefer the real 1x bitmap; otherwise let AppKit pick a representation and scale it down.
    if let rep = img.representations.first(where: { $0.pixelsWide == w && $0.pixelsHigh == h }) as? NSBitmapImageRep { cg = rep.cgImage }
    if cg == nil { cg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil) }
    guard let cg, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = ctx.data else { return nil }
    ctx.interpolationQuality = .high
    ctx.draw(cg, in: rect)
    let bytes = [UInt8](UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w * h * 4))
    let hx = max(0, min(Int(c.hotSpot.x.rounded()), w - 1)), hy = max(0, min(Int(c.hotSpot.y.rounded()), h - 1))
    return CursorImage(width: w, height: h, hotX: hx, hotY: hy, rgba: bytes)
}

/// Tracks the Mac pointer (S10) and publishes position changes and cursor image changes to the server.
/// Position: polled at 240 Hz with CGEventCreate(nil) (no extra permission, unlike an event tap which needs Input
/// Monitoring). Image: NSCursor.currentSystem, polled at 30 Hz on the main queue only while the pointer is on the
/// virtual display (and immediately when it enters), compared by content.
final class CursorTracker {
    private let displayID: CGDirectDisplayID
    private let streamWidth: Int, streamHeight: Int
    private let server: Server
    private let stats: Stats
    private let posQueue = DispatchQueue(label: "td.cursor.pos", qos: .userInteractive)
    private var posTimer: DispatchSourceTimer?
    private var imageTimer: DispatchSourceTimer?
    private var last: CursorPosition?        // posQueue only
    private var lastImage: CursorImage?      // main queue only
    private var warnedFallback = false       // main queue only

    init(displayID: CGDirectDisplayID, streamWidth: Int, streamHeight: Int, server: Server, stats: Stats) {
        self.displayID = displayID; self.streamWidth = streamWidth; self.streamHeight = streamHeight
        self.server = server; self.stats = stats
    }

    func start() {
        DispatchQueue.main.async { [self] in checkImage() }   // so a client that connects first gets an image
        let p = DispatchSource.makeTimerSource(flags: .strict, queue: posQueue)
        p.schedule(deadline: .now(), repeating: .nanoseconds(4_166_667), leeway: .nanoseconds(0))
        p.setEventHandler { [weak self] in self?.pollPosition() }
        p.resume(); posTimer = p
        let i = DispatchSource.makeTimerSource(queue: .main)
        i.schedule(deadline: .now(), repeating: 1.0 / 30)
        i.setEventHandler { [weak self] in
            guard let self, self.last?.visible == true else { return }
            self.checkImage()
        }
        i.resume(); imageTimer = i
    }

    func stop() { posTimer?.cancel(); imageTimer?.cancel() }

    private func pollPosition() {
        guard let loc = CGEvent(source: nil)?.location else { return }
        let pos = cursorPosition(global: loc, bounds: CGDisplayBounds(displayID), streamWidth: streamWidth, streamHeight: streamHeight)
        guard pos != last else { return }
        let entered = pos.visible && last?.visible != true
        last = pos
        if entered { DispatchQueue.main.async { [self] in checkImage() } }   // image first, then the position that shows it
        server.publish(cursor: pos)
        stats.cursorPacket()
    }

    private func checkImage() {
        let img: CursorImage
        if let cur = NSCursor.currentSystem, let r = renderCursor(cur) { img = r }
        else {
            if !warnedFallback { warnedFallback = true; print("[cursor] system cursor not readable: using the built-in arrow") }
            img = fallbackArrow()
        }
        guard img != lastImage else { return }
        lastImage = img
        server.publish(cursor: img)
    }
}
