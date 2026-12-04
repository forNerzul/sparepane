import Foundation

// S2 self-tests: virtual display mode and stream size decision for a client panel (pure).

func selfTestDisplayPlan() -> Int {
    var failures = 0
    func eq(_ name: String, _ got: DisplayPlan, _ want: DisplayPlan) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)\n  got:  \(got)\n  want: \(want)") }
    }
    func plan(_ w: Int, _ h: Int) -> DisplayPlan { DisplayPlanner.plan(panelWidth: w, panelHeight: h) }
    func p(_ lw: Int, _ lh: Int, _ hi: Bool, _ sw: Int, _ sh: Int) -> DisplayPlan {
        DisplayPlan(logicalWidth: lw, logicalHeight: lh, hiDPI: hi, streamWidth: sw, streamHeight: sh)
    }
    eq("plan: tablet 1280x800 stays 1:1 (non-HiDPI, stream = panel)", plan(1280, 800), p(1280, 800, false, 1280, 800))
    eq("plan: phone 2640x1080 -> HiDPI 1320x540, stream capped to long side 1920", plan(2640, 1080), p(1320, 540, true, 1920, 786))
    eq("plan: 2400x1080 phone -> HiDPI 1200x540, stream 1920x864", plan(2400, 1080), p(1200, 540, true, 1920, 864))
    eq("plan: 2560x1600 tablet -> HiDPI 1280x800, stream 1920x1200 (same aspect)", plan(2560, 1600), p(1280, 800, true, 1920, 1200))
    eq("plan: 1920x1200 is not capped: 1:1", plan(1920, 1200), p(1920, 1200, false, 1920, 1200))
    eq("plan: portrait report is swapped to landscape", plan(800, 1280), p(1280, 800, false, 1280, 800))
    eq("plan: odd sizes round down to even", plan(1281, 801), p(1280, 800, false, 1280, 800))
    eq("plan: zero size -> default 1280x800", plan(0, 0), p(1280, 800, false, 1280, 800))
    eq("plan: absurd size -> default 1280x800", plan(65535, 65535), p(1280, 800, false, 1280, 800))
    eq("plan: tiny size -> default 1280x800", plan(100, 50), p(1280, 800, false, 1280, 800))
    eq("plan: custom cap 1280 on a 2640x1080 panel", DisplayPlanner.plan(panelWidth: 2640, panelHeight: 1080, maxEncodedLongSide: 1280),
       p(1320, 540, true, 1280, 524))
    let ph = plan(2640, 1080)
    eq("plan: pixel size of the HiDPI phone mode is 2x logical", p(ph.pixelWidth, ph.pixelHeight, false, 0, 0), p(2640, 1080, false, 0, 0))
    let hp = plan(2640, 1080)
    func ok(_ n: String, _ got: Bool, _ want: Bool) { if got == want { print("PASS \(n)") } else { failures += 1; print("FAIL \(n)") } }
    ok("accepts: exact HiDPI mode", hp.accepts(width: 1320, height: 540, pixelWidth: 2640, pixelHeight: 1080), true)
    ok("accepts: default 800x500 mode rejected", hp.accepts(width: 800, height: 500, pixelWidth: 800, pixelHeight: 500), false)
    ok("accepts: 1:1 mode where HiDPI planned rejected", hp.accepts(width: 1320, height: 540, pixelWidth: 1320, pixelHeight: 540), false)
    func name(_ name: String, _ got: String, _ want: String) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) got \(got) want \(want)") }
    }
    // S3: menu bar icon per host phase
    name("icon: stopped", statusIconName(for: .stopped), "menubar-stopped")
    name("icon: failed shows stopped", statusIconName(for: .failed("x")), "menubar-stopped")
    name("icon: starting shows waiting", statusIconName(for: .starting), "menubar-waiting")
    name("icon: waiting", statusIconName(for: .waiting), "menubar-waiting")
    name("icon: connected over USB", statusIconName(for: .connected(.usb)), "menubar-connected")
    name("icon: connected over Wi-Fi", statusIconName(for: .connected(.wifi)), "menubar-connected")
    return failures
}
