import Foundation

// S2 self-tests: virtual display mode and stream size decision for a client panel (pure).

func selfTestDisplayPlan() -> Int {
    var failures = 0
    func eq(_ name: String, _ got: DisplayPlan, _ want: DisplayPlan) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)\n  got:  \(got)\n  want: \(want)") }
    }
    func plan(_ w: Int, _ h: Int) -> DisplayPlan { DisplayPlanner.plan(panelWidth: w, panelHeight: h) }
    func p(_ lw: Int, _ lh: Int, _ hi: Bool, _ sw: Int, _ sh: Int) -> DisplayPlan {
        let mm = DisplayPlanner.estimatedSizeMM(logicalWidth: lw, logicalHeight: lh)
        return DisplayPlan(logicalWidth: lw, logicalHeight: lh, hiDPI: hi, streamWidth: sw, streamHeight: sh, widthMM: mm.width, heightMM: mm.height)
    }
    func name(_ name: String, _ got: String, _ want: String) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) got \(got) want \(want)") }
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
    // S1/S2: HiDPI modes and real physical size
    let fire = ClientPanel(width: 1280, height: 800, widthMM: 172.0, heightMM: 108.0)
    func q(_ lw: Int, _ lh: Int, _ hi: Bool, _ sw: Int, _ sh: Int, _ wmm: Double, _ hmm: Double) -> DisplayPlan {
        DisplayPlan(logicalWidth: lw, logicalHeight: lh, hiDPI: hi, streamWidth: sw, streamHeight: sh, widthMM: wmm, heightMM: hmm)
    }
    eq("mode on: Fire HD 8 -> MacBook density 860x538 pt, 1720x1076 px, stream 1280x800", DisplayPlanner.plan(panel: fire, mode: .on),
       q(860, 538, true, 1280, 800, 172.0, 108.0))
    eq("mode off: Fire HD 8 -> 1:1 1280x800, real mm carried", DisplayPlanner.plan(panel: fire, mode: .off), q(1280, 800, false, 1280, 800, 172.0, 108.0))
    eq("mode auto: Fire HD 8 -> 1:1 1280x800, real mm carried", DisplayPlanner.plan(panel: fire), q(1280, 800, false, 1280, 800, 172.0, 108.0))
    let onFire = DisplayPlanner.plan(panel: fire, mode: .on)
    eq("mode on: pixel size is 2x logical", p(onFire.pixelWidth, onFire.pixelHeight, false, 0, 0), p(1720, 1076, false, 0, 0))
    let unknown = ClientPanel(width: 1280, height: 800)
    eq("mode on: unknown mm uses the estimate (217.5 mm / 1280 px -> 1088x680 pt)", DisplayPlanner.plan(panel: unknown, mode: .on),
       q(1088, 680, true, 1280, 800, 217.5, 135.9375))
    eq("estimate when unknown equals the old VirtualDisplay formula", plan(1280, 800), q(1280, 800, false, 1280, 800, 217.5, 135.9375))
    eq("estimate keeps 127 pt/inch on the HiDPI phone", plan(2640, 1080), q(1320, 540, true, 1920, 786, 1320.0 / 1280 * 217.5, 1320.0 / 1280 * 217.5 * 540 / 1320))
    eq("mode on: tiny physical size clamps to 640 pt wide (keeps aspect)", DisplayPlanner.plan(panel: ClientPanel(width: 1280, height: 800, widthMM: 50, heightMM: 31.25), mode: .on),
       q(640, 400, true, 1280, 800, 50, 31.25))
    eq("mode on: huge physical size clamps to the panel width", DisplayPlanner.plan(panel: ClientPanel(width: 1280, height: 800, widthMM: 600, heightMM: 375), mode: .on),
       q(1280, 800, true, 1280, 800, 600, 375))
    eq("mode off: 2640x1080 phone -> logical = panel, stream capped 1920x786, same estimated mm as auto", DisplayPlanner.plan(panel: ClientPanel(width: 2640, height: 1080), mode: .off),
       q(2640, 1080, false, 1920, 786, 1320.0 / 1280 * 217.5, 1320.0 / 1280 * 217.5 * 540 / 1320))
    eq("mode on: 2640x1080 phone with real mm 250x102 -> 1250x510 pt, stream capped", DisplayPlanner.plan(panel: ClientPanel(width: 2640, height: 1080, widthMM: 250, heightMM: 102), mode: .on),
       q(1250, 510, true, 1920, 786, 250, 102))
    name("HiDPIMode parses auto/on/off", ["auto", "on", "off"].compactMap { HiDPIMode(rawValue: $0)?.rawValue }.joined(separator: ","), "auto,on,off")
    name("TD_HIDPI unset", "\(HiDPIMode.fromEnv(nil))", "(mode: nil, warning: nil)")
    name("TD_HIDPI=on", HiDPIMode.fromEnv("on").mode?.rawValue ?? "nil", "on")
    name("TD_HIDPI invalid -> auto with a warning", "\(HiDPIMode.fromEnv("maybe").mode?.rawValue ?? "nil") \(HiDPIMode.fromEnv("maybe").warning != nil)", "auto true")
    name("HiDPIMode rejects junk", HiDPIMode(rawValue: "yes") == nil ? "nil" : "some", "nil")
    let ph = plan(2640, 1080)
    eq("plan: pixel size of the HiDPI phone mode is 2x logical", p(ph.pixelWidth, ph.pixelHeight, false, 0, 0), p(2640, 1080, false, 0, 0))
    let hp = plan(2640, 1080)
    func ok(_ n: String, _ got: Bool, _ want: Bool) { if got == want { print("PASS \(n)") } else { failures += 1; print("FAIL \(n)") } }
    ok("accepts: exact HiDPI mode", hp.accepts(width: 1320, height: 540, pixelWidth: 2640, pixelHeight: 1080), true)
    ok("accepts: default 800x500 mode rejected", hp.accepts(width: 800, height: 500, pixelWidth: 800, pixelHeight: 500), false)
    ok("accepts: 1:1 mode where HiDPI planned rejected", hp.accepts(width: 1320, height: 540, pixelWidth: 1320, pixelHeight: 540), false)
    // S3: menu bar icon per host phase
    name("icon: stopped", statusIconName(for: .stopped), "menubar-stopped")
    name("icon: failed shows stopped", statusIconName(for: .failed("x")), "menubar-stopped")
    name("icon: starting shows waiting", statusIconName(for: .starting), "menubar-waiting")
    name("icon: waiting", statusIconName(for: .waiting), "menubar-waiting")
    name("icon: connected over USB", statusIconName(for: .connected(.usb)), "menubar-connected")
    name("icon: connected over Wi-Fi", statusIconName(for: .connected(.wifi)), "menubar-connected")
    return failures
}
