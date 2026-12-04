import Foundation
import CoreGraphics
import AppKit

/// TD_SELFTEST=1: exercises the gesture state machine and coordinate mapping without posting any events.
func runSelfTest() -> Never {
    var failures = 0
    func check(_ name: String, _ got: [MouseAction], _ want: [MouseAction]) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)\n  got:  \(got)\n  want: \(want)") }
    }
    func t(_ a: TouchEvent.Action, _ idx: UInt8, _ n: UInt8, _ x: UInt16, _ y: UInt16) -> TouchEvent {
        TouchEvent(action: a, pointerIndex: idx, pointerCount: n, x: x, y: y)
    }
    func run(_ evs: [TouchEvent], _ m: inout GestureMachine) -> [MouseAction] {
        evs.flatMap { m.handle($0, streamWidth: 1280, streamHeight: 800) }
    }
    var now = 100.0                       // injected clock (seconds)
    func mk() -> GestureMachine { GestureMachine(clock: { now }, doubleClickInterval: { 0.5 }) }
    func D(_ x: Int, _ y: Int, _ c: Int = 1) -> MouseAction { .down(x: x, y: y, clicks: c) }
    func G(_ x: Int, _ y: Int, _ c: Int = 1) -> MouseAction { .dragged(x: x, y: y, clicks: c) }
    func U(_ x: Int, _ y: Int, _ c: Int = 1) -> MouseAction { .up(x: x, y: y, clicks: c) }
    func tap(_ x: UInt16, _ y: UInt16, _ m: inout GestureMachine) -> [MouseAction] {
        run([t(.down, 0, 1, x, y), t(.up, 0, 1, x, y)], &m)
    }
    var m = mk()
    check("tap = move, then down+up", tap(100, 200, &m), [.move(x: 100, y: 200), D(100, 200), U(100, 200)])
    m = mk()
    check("finger down alone only moves the pointer", run([t(.down, 0, 1, 50, 60)], &m), [.move(x: 50, y: 60)])
    check("  ...and no button is held", [m.buttonIsDown ? .scroll(dx: 1, dy: 1) : .scroll(dx: 0, dy: 0)], [.scroll(dx: 0, dy: 0)])
    m = mk()
    check("jitter within slop stays a tap at the touch-down point",
          run([t(.down, 0, 1, 100, 100), t(.move, 0, 1, 102, 100), t(.move, 0, 1, 101, 99), t(.up, 0, 1, 101, 99)], &m),
          [.move(x: 100, y: 100), D(100, 100), U(100, 100)])
    m = mk()
    check("drag: press at touch-down point when the finger moves, then dragged",
          run([t(.down, 0, 1, 10, 10), t(.move, 0, 1, 20, 30), t(.move, 0, 1, 40, 50), t(.up, 0, 1, 40, 50)], &m),
          [.move(x: 10, y: 10), D(10, 10), G(20, 30), G(40, 50), U(40, 50)])
    m = mk()
    check("two fingers before press: scroll, no button event at all",
          run([t(.down, 0, 1, 100, 100), t(.down, 1, 2, 200, 100),   // centroid (150,100)
               t(.move, 0, 2, 100, 120), t(.move, 1, 2, 200, 140), t(.up, 1, 2, 200, 140), t(.up, 0, 1, 100, 120)], &m),
          [.move(x: 100, y: 100), .move(x: 150, y: 100), .scroll(dx: 0, dy: 10), .scroll(dx: 0, dy: 20)])
    check("after scroll a new tap works", tap(5, 6, &m), [.move(x: 5, y: 6), D(5, 6), U(5, 6)])
    m = mk()
    check("horizontal natural scroll", Array(run([t(.down, 0, 1, 100, 100), t(.down, 1, 2, 200, 100), t(.move, 0, 2, 90, 100)], &m).suffix(1)),
          [.scroll(dx: -5, dy: 0)])
    m = mk()
    check("cancel releases a pressed button",
          run([t(.down, 0, 1, 7, 8), t(.move, 0, 1, 40, 40), t(.cancel, 0, 1, 40, 40)], &m),
          [.move(x: 7, y: 8), D(7, 8), G(40, 40), U(40, 40)])
    m = mk()
    check("cancel before press: nothing to release", run([t(.down, 0, 1, 7, 8), t(.cancel, 0, 1, 7, 8)], &m), [.move(x: 7, y: 8)])
    check("cancel when idle is a no-op", run([t(.cancel, 0, 1, 0, 0)], &m), [])
    m = mk()
    _ = run([t(.down, 0, 1, 7, 8), t(.move, 0, 1, 12, 13)], &m)
    check("disconnect releases a pressed button", m.reset(), [U(12, 13)])
    check("disconnect again is a no-op", m.reset(), [])
    m = mk()
    _ = run([t(.down, 0, 1, 1, 1), t(.down, 1, 2, 3, 1)], &m)
    check("cancel while scrolling stops scroll", run([t(.cancel, 0, 2, 1, 1), t(.move, 0, 2, 50, 50)], &m), [])
    m = mk()
    check("out-of-range input clamped", tap(5000, 5000, &m), [.move(x: 1279, y: 799), D(1279, 799), U(1279, 799)])

    // Double / triple click (S4): click state travels on down, dragged and up of that click.
    m = mk(); now = 100
    check("first tap = state 1", tap(300, 300, &m), [.move(x: 300, y: 300), D(300, 300), U(300, 300)])
    now = 100.3
    check("second tap within interval and 16px = state 2", tap(310, 308, &m), [.move(x: 310, y: 308), D(310, 308, 2), U(310, 308, 2)])
    now = 100.6
    check("third tap = state 3", tap(310, 308, &m), [.move(x: 310, y: 308), D(310, 308, 3), U(310, 308, 3)])
    now = 100.9
    check("fourth tap restarts at state 1", tap(310, 308, &m), [.move(x: 310, y: 308), D(310, 308), U(310, 308)])
    m = mk(); now = 100
    _ = tap(300, 300, &m); now = 100.6
    check("too slow second tap = state 1", tap(300, 300, &m), [.move(x: 300, y: 300), D(300, 300), U(300, 300)])
    m = mk(); now = 100
    _ = tap(300, 300, &m); now = 100.2
    check("too far second tap = state 1", tap(300, 317, &m), [.move(x: 300, y: 317), D(300, 317), U(300, 317)])
    m = mk(); now = 100
    _ = tap(300, 300, &m); now = 100.2
    check("exactly 16px away still counts", tap(300, 316, &m), [.move(x: 300, y: 316), D(300, 316, 2), U(300, 316, 2)])
    m = mk(); now = 100
    _ = tap(300, 300, &m); now = 100.2
    check("drag after a tap carries state 2 on down, dragged and up",
          run([t(.down, 0, 1, 300, 300), t(.move, 0, 1, 320, 300), t(.up, 0, 1, 330, 300)], &m),
          [.move(x: 300, y: 300), D(300, 300, 2), G(320, 300, 2), U(330, 300, 2)])
    now = 100.4
    check("a tap right after a drag is state 1", tap(330, 300, &m), [.move(x: 330, y: 300), D(330, 300), U(330, 300)])
    m = mk(); now = 100
    _ = tap(300, 300, &m); now = 100.2
    _ = run([t(.down, 0, 1, 300, 300), t(.down, 1, 2, 400, 300), t(.move, 0, 2, 300, 310), t(.up, 1, 2, 400, 300), t(.up, 0, 1, 300, 310)], &m)
    now = 100.3
    check("a scroll between two taps neither counts as a click nor resets the count", tap(300, 300, &m), [.move(x: 300, y: 300), D(300, 300, 2), U(300, 300, 2)])
    m = mk(); now = 100
    _ = tap(300, 300, &m); now = 100.2
    _ = run([t(.down, 0, 1, 300, 300), t(.move, 0, 1, 330, 300)], &m)
    check("disconnect mid-drag releases with its click state", m.reset(), [U(330, 300, 2)])

    // S4 invariants over random packets: never a double press, a drag/up without a press,
    // a move/scroll while pressed, or a point outside the stream; reset always releases.
    var fuzzFailures = 0
    for _ in 0..<5000 {
        var fm = mk(); var pressed = false
        for _ in 0..<Int.random(in: 1...30) {
            now += Double.random(in: 0...0.4)
            let e = t(TouchEvent.Action(rawValue: UInt8.random(in: 0...3))!, UInt8.random(in: 0...3), UInt8.random(in: 0...3),
                      UInt16.random(in: 0...UInt16.max), UInt16.random(in: 0...UInt16.max))
            for a in fm.handle(e, streamWidth: 1280, streamHeight: 800) {
                func inStream(_ x: Int, _ y: Int) -> Bool { (0..<1280).contains(x) && (0..<800).contains(y) }
                switch a {
                case .down(let x, let y, let c): if pressed || !(1...3).contains(c) || !inStream(x, y) { fuzzFailures += 1 }; pressed = true
                case .up(let x, let y, _): if !pressed || !inStream(x, y) { fuzzFailures += 1 }; pressed = false
                case .dragged(let x, let y, _): if !pressed || !inStream(x, y) { fuzzFailures += 1 }
                case .move, .scroll: if pressed { fuzzFailures += 1 }
                }
            }
        }
        if fm.reset().count != (pressed ? 1 : 0) || fm.buttonIsDown { fuzzFailures += 1 }
    }
    if fuzzFailures == 0 { print("PASS fuzz invariants (5000 random sequences)") }
    else { failures += 1; print("FAIL fuzz invariants: \(fuzzFailures) violations") }

    // Android sender semantics (MainActivity): a finger-up packet still counts the lifting finger.
    m = mk()
    check("android: first finger lifts first ends scroll cleanly",
          run([t(.down, 0, 1, 100, 100), t(.down, 1, 2, 300, 100), t(.move, 0, 2, 100, 150), t(.move, 1, 2, 300, 150),
               t(.up, 0, 2, 100, 150), t(.move, 0, 1, 300, 200), t(.up, 0, 1, 300, 200)], &m),
          [.move(x: 100, y: 100), .move(x: 200, y: 100), .scroll(dx: 0, dy: 25), .scroll(dx: 0, dy: 25)])
    now += 5
    check("android: tap after that scroll works", tap(5, 6, &m), [.move(x: 5, y: 6), D(5, 6), U(5, 6)])

    // MouseAction -> CGEvent translation (R3-003): pure descriptors, no events posted.
    let bd = CGRect(x: 1440, y: -200, width: 1280, height: 800)
    func desc(_ a: MouseAction) -> [EventDescriptor] { eventDescriptors(for: a, streamWidth: 1280, streamHeight: 800, bounds: bd) }
    func chkD(_ name: String, _ got: [EventDescriptor], _ want: [EventDescriptor]) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)\n  got:  \(got)\n  want: \(want)") }
    }
    let p0 = CGPoint(x: 1440 + 100, y: -200 + 200)
    chkD("descriptor move", desc(.move(x: 100, y: 200)), [.mouse(.mouseMoved, p0, clickState: 0)])
    chkD("descriptor down = move then press with click state", desc(D(100, 200, 2)),
         [.mouse(.mouseMoved, p0, clickState: 0), .mouse(.leftMouseDown, p0, clickState: 2)])
    chkD("descriptor dragged", desc(G(100, 200, 3)), [.mouse(.leftMouseDragged, p0, clickState: 3)])
    chkD("descriptor up", desc(U(100, 200, 2)), [.mouse(.leftMouseUp, p0, clickState: 2)])
    chkD("descriptor down clamps to display", desc(D(9999, 9999)),
         [.mouse(.mouseMoved, CGPoint(x: 2719, y: 599), clickState: 0), .mouse(.leftMouseDown, CGPoint(x: 2719, y: 599), clickState: 1)])
    // Quartz: positive wheel1 scrolls up (content moves down), positive wheel2 scrolls left (content moves right),
    // so fingers moving down/right (dy, dx > 0) -> positive wheel values = content follows the fingers.
    chkD("scroll: fingers down -> wheel1 positive", desc(.scroll(dx: 0, dy: 7)), [.scroll(wheel1: 7, wheel2: 0)])
    chkD("scroll: fingers up -> wheel1 negative", desc(.scroll(dx: 0, dy: -7)), [.scroll(wheel1: -7, wheel2: 0)])
    chkD("scroll: fingers right -> wheel2 positive", desc(.scroll(dx: 4, dy: 0)), [.scroll(wheel1: 0, wheel2: 4)])
    chkD("scroll: fingers left -> wheel2 negative", desc(.scroll(dx: -4, dy: 3)), [.scroll(wheel1: 3, wheel2: -4)])

    func chk2(_ name: String, _ got: String, _ want: String) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) got \(got) want \(want)") }
    }
    let b = CGRect(x: 1440, y: -200, width: 1280, height: 800)
    func pt(_ x: Int, _ y: Int) -> CGPoint { mapToDisplay(x: x, y: y, streamWidth: 1280, streamHeight: 800, bounds: b) }
    func chk(_ name: String, _ got: CGPoint, _ want: CGPoint) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) got \(got) want \(want)") }
    }
    chk("map top-left", pt(0, 0), CGPoint(x: 1440, y: -200))
    chk("map bottom-right", pt(1279, 799), CGPoint(x: 2719, y: 599))
    chk("map top-right", pt(1279, 0), CGPoint(x: 2719, y: -200))
    chk("map bottom-left", pt(0, 799), CGPoint(x: 1440, y: 599))
    chk("map center-ish", pt(640, 400), CGPoint(x: 2080, y: 200))
    chk("clamp high", pt(9999, 9999), CGPoint(x: 2719, y: 599))
    chk("clamp negative", pt(-5, -5), CGPoint(x: 1440, y: -200))
    chk("scaled bounds", mapToDisplay(x: 1279, y: 799, streamWidth: 1280, streamHeight: 800, bounds: CGRect(x: 0, y: 0, width: 640, height: 400)), CGPoint(x: 639, y: 399))
    // Session token (S3) and v2 client hello (S5).
    func chkB(_ name: String, _ got: Bool, _ want: Bool) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) got \(got) want \(want)") }
    }
    let tok = Array("0123456789abcdef0123456789abcdef".utf8)
    chkB("token: exact", Proto.tokenMatches(tok, expected: tok), true)
    var wrong = tok; wrong[31] ^= 1
    chkB("token: same length, wrong", Proto.tokenMatches(wrong, expected: tok), false)
    chkB("token: prefix of expected", Proto.tokenMatches(Array(tok[0..<16]), expected: tok), false)
    chkB("token: expected + extra byte", Proto.tokenMatches(tok + [0], expected: tok), false)
    chkB("token: expected + zero padding vs shorter expected", Proto.tokenMatches(tok, expected: Array(tok[0..<16])), false)
    chkB("token: empty given", Proto.tokenMatches([], expected: tok), false)
    func head(magic: String = "TDSP", version: UInt16 = 3, len: Int) -> [UInt8] {
        Array(magic.utf8) + [UInt8(version >> 8), UInt8(version & 0xff), 0x05, 0x00, 0x03, 0x20, UInt8(len)]
    }
    func hello(_ b: [UInt8]) -> String {
        switch Proto.parseClientHelloHead(b) {
        case .success(let (w, h, n)): return "ok \(w)x\(h) len \(n)"
        case .failure(let e): return "err \(e.rawValue)"
        }
    }
    chk2("hello: v3 ok", hello(head(len: 32)), "ok 1280x800 len 32")
    chk2("hello: v1 rejected", hello(head(version: 1, len: 32)), "err unsupported version")
    chk2("hello: v2 rejected", hello(head(version: 2, len: 32)), "err unsupported version")
    chk2("hello: v4 rejected", hello(head(version: 4, len: 32)), "err unsupported version")
    chk2("hello: host hello v3 bytes", Proto.hello(width: 1280, height: 800).map { String($0) }.joined(separator: ","), "84,68,83,80,0,3,5,0,3,32")
    chk2("hello: token length 0 rejected", hello(head(len: 0)), "err bad token length")
    chk2("hello: token length 65 rejected", hello(head(len: 65)), "err bad token length")
    chk2("hello: token length 64 ok", hello(head(len: 64)), "ok 1280x800 len 64")
    chk2("hello: token length 1 ok", hello(head(len: 1)), "ok 1280x800 len 1")
    chk2("hello: bad magic", hello(head(magic: "XDSP", len: 32)), "err bad magic")
    chk2("hello: short head", hello(Array(head(len: 32).dropLast())), "err bad magic")
    chk2("hello: long head", hello(head(len: 32) + [0]), "err bad magic")
    // S9: trailing access unit delimiter
    chk2("aud: delimiter bytes", H264.accessUnitDelimiter.map { String($0) }.joined(separator: ","), "0,0,0,1,9,240")
    // S9: static-screen flush planner
    var rp = RepeatPlanner(count: 2)
    chkB("repeat: idle before any frame", rp.timerFired(), false)
    rp.realFrame()
    chkB("repeat: armed after real frame", rp.armed, true)
    chkB("repeat: 1st fire", rp.timerFired(), true)
    chkB("repeat: still armed after 1st", rp.armed, true)
    chkB("repeat: 2nd fire", rp.timerFired(), true)
    chkB("repeat: disarmed after count", rp.armed, false)
    chkB("repeat: no 3rd fire", rp.timerFired(), false)
    rp.realFrame(); _ = rp.timerFired(); rp.realFrame()
    chkB("repeat: new real frame restarts the sequence (2 fires)", rp.timerFired() && rp.timerFired() && !rp.timerFired(), true)
    var rpk = RepeatPlanner(count: 2, keyCount: 5)
    rpk.realFrame(key: true)
    var nk = 0; while rpk.timerFired() { nk += 1 }
    chkB("repeat: keyframe gets keyCount repeats (5)", nk == 5, true)
    rpk.realFrame(key: false)
    nk = 0; while rpk.timerFired() { nk += 1 }
    chkB("repeat: delta frame gets count repeats (2)", nk == 2, true)
    var rp0 = RepeatPlanner(count: 0, keyCount: 8)
    rp0.realFrame(key: true)
    chkB("repeat: count 0 disables", rp0.armed || rp0.timerFired(), false)
    // S11a: unchanged-frame detection on NV12 buffers.
    func nv12(_ w: Int, _ h: Int, y: UInt8 = 50, c: UInt8 = 128) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        CVPixelBufferLockBaseAddress(pb!, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(pb!, 0), Int32(y), CVPixelBufferGetBytesPerRowOfPlane(pb!, 0) * h)
        memset(CVPixelBufferGetBaseAddressOfPlane(pb!, 1), Int32(c), CVPixelBufferGetBytesPerRowOfPlane(pb!, 1) * h / 2)
        CVPixelBufferUnlockBaseAddress(pb!, [])
        return pb!
    }
    func poke(_ pb: CVPixelBuffer, plane: Int, x: Int, y: Int, _ v: UInt8) {
        CVPixelBufferLockBaseAddress(pb, [])
        CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)[y * CVPixelBufferGetBytesPerRowOfPlane(pb, plane) + x] = v
        CVPixelBufferUnlockBaseAddress(pb, [])
    }
    let fa0 = nv12(64, 48), fb0 = nv12(64, 48)
    let win = [CGRect(x: 8, y: 8, width: 32, height: 16)]
    chkB("frame: identical image with dirty rects is unchanged", frameChanged(fb0, since: fa0, dirtyRects: win), false)
    chkB("frame: identical image without dirty rects is unchanged", frameChanged(fb0, since: fa0, dirtyRects: nil), false)
    chkB("frame: identical image with an empty rect list is unchanged", frameChanged(fb0, since: fa0, dirtyRects: []), false)
    chkB("frame: first frame (no previous) is a change", frameChanged(fb0, since: nil, dirtyRects: win), true)
    chkB("frame: different size is a change", frameChanged(nv12(32, 32), since: fa0, dirtyRects: nil), true)
    let fc0 = nv12(64, 48); poke(fc0, plane: 0, x: 20, y: 12, 200)
    chkB("frame: a luma change inside the dirty rect is a change", frameChanged(fc0, since: fa0, dirtyRects: win), true)
    chkB("frame: ...also with no rects (whole frame compared)", frameChanged(fc0, since: fa0, dirtyRects: nil), true)
    let fd0 = nv12(64, 48); poke(fd0, plane: 0, x: 60, y: 40, 200)
    chkB("frame: a change outside the dirty rects is ignored (rects are authoritative)", frameChanged(fd0, since: fa0, dirtyRects: win), false)
    let fe0 = nv12(64, 48); poke(fe0, plane: 1, x: 20, y: 6, 7)
    chkB("frame: a chroma change inside the dirty rect is a change", frameChanged(fe0, since: fa0, dirtyRects: win), true)
    let ff0 = nv12(64, 48); poke(ff0, plane: 0, x: 39, y: 23, 200)
    chkB("frame: change on the last pixel of the dirty rect is a change", frameChanged(ff0, since: fa0, dirtyRects: win), true)
    let fg0 = nv12(64, 48); poke(fg0, plane: 0, x: 40, y: 24, 200)
    chkB("frame: change just past the rect is ignored", frameChanged(fg0, since: fa0, dirtyRects: win), false)
    chkB("frame: rects scaled by the content scale", frameChanged(fc0, since: fa0, dirtyRects: [CGRect(x: 4, y: 4, width: 16, height: 8)], scale: 2), true)
    chkB("frame: rect beyond the buffer is clamped, not a crash", frameChanged(fc0, since: fa0, dirtyRects: [CGRect(x: 10, y: 10, width: 500, height: 500)]), true)
    let fh0 = nv12(64, 48); poke(fh0, plane: 0, x: 20, y: 12, 52)
    chkB("frame: a +2 luma difference (compositing noise) is unchanged", frameChanged(fh0, since: fa0, dirtyRects: win), false)
    let fi0 = nv12(64, 48); poke(fi0, plane: 0, x: 20, y: 12, 53)
    chkB("frame: a +3 luma difference is a change", frameChanged(fi0, since: fa0, dirtyRects: win), true)
    let fj0 = nv12(64, 48); poke(fj0, plane: 0, x: 20, y: 12, 47)
    chkB("frame: a -3 luma difference is a change", frameChanged(fj0, since: fa0, dirtyRects: win), true)
    let fk0 = nv12(64, 48); poke(fk0, plane: 1, x: 20, y: 6, 131)
    chkB("frame: a +3 chroma difference is a change", frameChanged(fk0, since: fa0, dirtyRects: win), true)
    let fl0 = nv12(64, 48); poke(fl0, plane: 1, x: 20, y: 6, 130)
    chkB("frame: a +2 chroma difference is unchanged", frameChanged(fl0, since: fa0, dirtyRects: win), false)
    chkB("frame: tolerance 0 is exact", frameChanged(fh0, since: fa0, dirtyRects: win, tolerance: 0), true)
    // S10: local pointer. Position mapping, visibility, packet encoding.
    let cb = CGRect(x: 1440, y: -200, width: 1280, height: 800)
    func cp(_ x: Double, _ y: Double, _ bounds: CGRect = cb, _ sw: Int = 1280, _ sh: Int = 800) -> String {
        let r = cursorPosition(global: CGPoint(x: x, y: y), bounds: bounds, streamWidth: sw, streamHeight: sh)
        return "\(r.visible) \(r.x),\(r.y)"
    }
    chk2("cursor: top-left hotspot", cp(1440, -200), "true 0,0")
    chk2("cursor: inside", cp(2080, 200), "true 640,400")
    chk2("cursor: fractional position floors", cp(1450.9, -189.2), "true 10,10")
    chk2("cursor: last pixel", cp(2719.5, 599.5), "true 1279,799")
    chk2("cursor: right edge is outside", cp(2720, 0), "false 0,0")
    chk2("cursor: bottom edge is outside", cp(2000, 600), "false 0,0")
    chk2("cursor: left of display", cp(1439.9, 0), "false 0,0")
    chk2("cursor: above display", cp(2000, -200.1), "false 0,0")
    chk2("cursor: on the main display", cp(100, 100), "false 0,0")
    chk2("cursor: scaled bounds map to stream pixels", cp(319.5, 199.5, CGRect(x: 0, y: 0, width: 640, height: 400)), "true 639,399")
    func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    chk2("cursor: position packet visible", hex(Proto.cursorPositionPacket(CursorPosition(visible: true, x: 0x0102, y: 0x0304))), "030101020304")
    chk2("cursor: position packet hidden", hex(Proto.cursorPositionPacket(CursorPosition(visible: false, x: 0, y: 0))), "030000000000")
    chk2("cursor: image packet", hex(Proto.cursorImagePacket(CursorImage(width: 2, height: 1, hotX: 1, hotY: 0, rgba: [1, 2, 3, 4, 5, 6, 7, 8]))),
         "04" + "0002" + "0001" + "0001" + "0000" + "00000008" + "0102030405060708")
    chk2("video flags: delta", String(Proto.videoFlags(key: false, isRepeat: false)), "0")
    chk2("video flags: key", String(Proto.videoFlags(key: true, isRepeat: false)), "1")
    chk2("video flags: repeat", String(Proto.videoFlags(key: false, isRepeat: true)), "2")
    chk2("video flags: key + repeat", String(Proto.videoFlags(key: true, isRepeat: true)), "3")
    let fa = fallbackArrow()
    chkB("cursor: fallback arrow is a well-formed image with an opaque tip at the hotspot",
         fa.width > 0 && fa.height > 0 && fa.rgba.count == fa.width * fa.height * 4 && (0..<fa.width).contains(fa.hotX) && (0..<fa.height).contains(fa.hotY)
         && fa.rgba[(fa.hotY * fa.width + fa.hotX) * 4 + 3] == 255, true)
    // S11c: image before the first visible position.
    func P(_ x: UInt16, _ y: UInt16) -> CursorPosition { CursorPosition(visible: true, x: x, y: y) }
    let hiddenPos = CursorPosition(visible: false, x: 0, y: 0)
    var eg = EnterGate()
    chk2("enter: the first position, even hidden, is published (a new client learns the state)", "\(eg.position(hiddenPos))", "\(EnterGate.Action.publish(hiddenPos))")
    chk2("enter: hidden -> hidden is unchanged", "\(eg.position(hiddenPos))", "\(EnterGate.Action.none)")
    chk2("enter: first visible position needs the image first", "\(eg.position(P(5, 6)))", "\(EnterGate.Action.imageThenPublish)")
    chk2("enter: positions while the image is pending are held", "\(eg.position(P(7, 8)))", "\(EnterGate.Action.hold)")
    chk2("enter: ...and the newest one goes out after the image", "\(String(describing: eg.imageReady()))", "\(String(describing: Optional(P(7, 8))))")
    chk2("enter: after the image, moves publish immediately", "\(eg.position(P(9, 9)))", "\(EnterGate.Action.publish(P(9, 9)))")
    chk2("enter: same position again is unchanged", "\(eg.position(P(9, 9)))", "\(EnterGate.Action.none)")
    chk2("enter: leaving publishes the hidden position", "\(eg.position(hiddenPos))", "\(EnterGate.Action.publish(hiddenPos))")
    chk2("enter: re-entering needs the image check again", "\(eg.position(P(1, 1)))", "\(EnterGate.Action.imageThenPublish)")
    _ = eg.position(hiddenPos)   // left while the check was in flight
    chk2("enter: leaving during the check publishes hidden after the image", "\(String(describing: eg.imageReady()))", "\(String(describing: Optional(hiddenPos)))")
    chk2("enter: nothing pending afterwards", "\(String(describing: eg.imageReady()))", "nil")
    eg.reset()
    chk2("enter: reset (client gone) forgets the state", "\(eg.position(P(1, 1)))", "\(EnterGate.Action.imageThenPublish)")
    // S11d: the render test uses a fixed cursor, so it never depends on the system cursor being readable.
    let tw = 6, th = 4
    let timg = NSImage(size: NSSize(width: tw, height: th), flipped: false) { r in
        NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill(); r.fill(); return true
    }
    if let rc = renderCursor(NSCursor(image: timg, hotSpot: NSPoint(x: 2, y: 1))) {
        let a = rc.rgba
        let premult = stride(from: 0, to: a.count, by: 4).allSatisfy { a[$0] <= a[$0 + 3] && a[$0 + 1] <= a[$0 + 3] && a[$0 + 2] <= a[$0 + 3] }
        chkB("cursor: fixed cursor renders 6x4 premultiplied RGBA with the hotspot",
             rc.width == tw && rc.height == th && a.count == tw * th * 4 && premult && rc.hotX == 2 && rc.hotY == 1, true)
        chkB("cursor: fixed cursor pixels are opaque red", stride(from: 0, to: a.count, by: 4).allSatisfy { a[$0] == 255 && a[$0 + 1] == 0 && a[$0 + 2] == 0 && a[$0 + 3] == 255 }, true)
    } else { chkB("cursor: fixed cursor renders (renderCursor returned nil in a bare process)", false, true) }
    chkB("cursor: oversized cursor is refused", renderCursor(NSCursor(image: NSImage(size: NSSize(width: Proto.maxCursorEdge + 1, height: 4)), hotSpot: .zero)) == nil, true)
    if let cur = NSCursor.currentSystem, let arrow = renderCursor(cur) {   // informational: depends on the session
        print("INFO cursor: current system cursor renders \(arrow.width)x\(arrow.height) hotspot \(arrow.hotX),\(arrow.hotY)")
    } else { print("INFO cursor: current system cursor not readable here (the host falls back to the built-in arrow); the fixed-cursor checks above still ran") }
    print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
    exit(failures == 0 ? 0 : 1)
}
