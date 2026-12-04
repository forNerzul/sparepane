import Foundation
import CoreGraphics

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
    var m = GestureMachine()
    check("tap", run([t(.down, 0, 1, 100, 200), t(.up, 0, 1, 100, 200)], &m), [.down(x: 100, y: 200), .up(x: 100, y: 200)])
    m = GestureMachine()
    check("drag", run([t(.down, 0, 1, 10, 10), t(.move, 0, 1, 20, 30), t(.move, 0, 1, 40, 50), t(.up, 0, 1, 40, 50)], &m),
          [.down(x: 10, y: 10), .dragged(x: 20, y: 30), .dragged(x: 40, y: 50), .up(x: 40, y: 50)])
    m = GestureMachine()
    check("second finger mid-drag -> release then scroll",
          run([t(.down, 0, 1, 100, 100), t(.move, 0, 1, 110, 100),
               t(.down, 1, 2, 210, 100),                    // centroid (160,100)
               t(.move, 0, 2, 110, 120), t(.move, 1, 2, 210, 140)], &m),
          [.down(x: 100, y: 100), .dragged(x: 110, y: 100), .up(x: 110, y: 100), .move(x: 160, y: 100),
           .scroll(dx: 0, dy: 10), .scroll(dx: 0, dy: 20)])
    check("scroll ends on up, no button event", run([t(.up, 1, 2, 210, 140), t(.up, 0, 1, 110, 120)], &m), [])
    check("after scroll a new tap works", run([t(.down, 0, 1, 5, 6), t(.up, 0, 1, 5, 6)], &m), [.down(x: 5, y: 6), .up(x: 5, y: 6)])
    m = GestureMachine()
    check("horizontal natural scroll", Array(run([t(.down, 0, 1, 100, 100), t(.down, 1, 2, 200, 100), t(.move, 0, 2, 90, 100)], &m).suffix(1)),
          [.scroll(dx: -5, dy: 0)])
    m = GestureMachine()
    check("cancel releases button", run([t(.down, 0, 1, 7, 8), t(.move, 0, 1, 9, 9), t(.cancel, 0, 1, 9, 9)], &m),
          [.down(x: 7, y: 8), .dragged(x: 9, y: 9), .up(x: 9, y: 9)])
    check("cancel when idle is a no-op", run([t(.cancel, 0, 1, 0, 0)], &m), [])
    m = GestureMachine()
    _ = run([t(.down, 0, 1, 7, 8), t(.move, 0, 1, 12, 13)], &m)
    check("disconnect releases button", m.reset(), [.up(x: 12, y: 13)])
    check("disconnect again is a no-op", m.reset(), [])
    m = GestureMachine()
    _ = run([t(.down, 0, 1, 1, 1), t(.down, 1, 2, 3, 1)], &m)
    check("cancel while scrolling stops scroll", run([t(.cancel, 0, 2, 1, 1), t(.move, 0, 2, 50, 50)], &m), [])
    m = GestureMachine()
    check("out-of-range input clamped", run([t(.down, 0, 1, 5000, 5000), t(.up, 0, 1, 5000, 5000)], &m),
          [.down(x: 1279, y: 799), .up(x: 1279, y: 799)])

    // S4 invariants over random packets: never a double press, a drag/up without a press,
    // a move/scroll while pressed, or a point outside the stream; reset always releases.
    var fuzzFailures = 0
    for _ in 0..<5000 {
        var fm = GestureMachine(); var pressed = false
        for _ in 0..<Int.random(in: 1...30) {
            let e = t(TouchEvent.Action(rawValue: UInt8.random(in: 0...3))!, UInt8.random(in: 0...3), UInt8.random(in: 0...3),
                      UInt16.random(in: 0...UInt16.max), UInt16.random(in: 0...UInt16.max))
            for a in fm.handle(e, streamWidth: 1280, streamHeight: 800) {
                func inStream(_ x: Int, _ y: Int) -> Bool { (0..<1280).contains(x) && (0..<800).contains(y) }
                switch a {
                case .down(let x, let y): if pressed || !inStream(x, y) { fuzzFailures += 1 }; pressed = true
                case .up(let x, let y): if !pressed || !inStream(x, y) { fuzzFailures += 1 }; pressed = false
                case .dragged(let x, let y): if !pressed || !inStream(x, y) { fuzzFailures += 1 }
                case .move, .scroll: if pressed { fuzzFailures += 1 }
                }
            }
        }
        if fm.reset().count != (pressed ? 1 : 0) || fm.buttonIsDown { fuzzFailures += 1 }
    }
    if fuzzFailures == 0 { print("PASS fuzz invariants (5000 random sequences)") }
    else { failures += 1; print("FAIL fuzz invariants: \(fuzzFailures) violations") }

    // Android sender semantics (MainActivity): a finger-up packet still counts the lifting finger.
    m = GestureMachine()
    check("android: first finger lifts first ends scroll cleanly",
          run([t(.down, 0, 1, 100, 100), t(.down, 1, 2, 300, 100), t(.move, 0, 2, 100, 150), t(.move, 1, 2, 300, 150),
               t(.up, 0, 2, 100, 150), t(.move, 0, 1, 300, 200), t(.up, 0, 1, 300, 200)], &m),
          [.down(x: 100, y: 100), .up(x: 100, y: 100), .move(x: 200, y: 100), .scroll(dx: 0, dy: 25), .scroll(dx: 0, dy: 25)])
    check("android: tap after that scroll works", run([t(.down, 0, 1, 5, 6), t(.up, 0, 1, 5, 6)], &m),
          [.down(x: 5, y: 6), .up(x: 5, y: 6)])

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
    print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
    exit(failures == 0 ? 0 : 1)
}
