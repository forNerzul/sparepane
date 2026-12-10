import Foundation

/// Virtual display / capture / encoder sizes for one client panel (S2). Pure: decided from the panel size in the client hello.
struct DisplayPlan: Equatable {
    /// Display size in points (what `CGDisplayBounds` reports and what the Mac lays windows out in).
    var logicalWidth: Int, logicalHeight: Int
    /// HiDPI mode: the framebuffer is 2x the logical size.
    var hiDPI: Bool
    /// Stream size: what ScreenCaptureKit scales the display to, what the encoder encodes and the host hello announces.
    var streamWidth: Int, streamHeight: Int
    /// Physical size in mm (landscape): the tablet's real size when the hello carried it, otherwise the estimate.
    var widthMM: Double = 0, heightMM: Double = 0
    var pixelWidth: Int { logicalWidth * (hiDPI ? 2 : 1) }
    var pixelHeight: Int { logicalHeight * (hiDPI ? 2 : 1) }
}

enum DisplayPlanner {
    static let defaultPanel = (width: 1280, height: 800)
    /// Longest encoded side the phones/tablets decode in hardware with margin (1080p-class, level 4.x).
    static let maxEncodedLongSide = 1920
    /// Panel sizes outside this range (per side) are not believable; the default is used.
    static let panelRange = 320...8192

    /// Points per inch of a MacBook screen: what HiDPI "on" aims for, so a point measures the same as on the Mac.
    static let macPointsPerInch = 127.0
    static let minOnLogicalWidth = 640

    /// Physical size when the panel did not report one: 217.5 mm per 1280 logical points (a ~10.1" tablet at 1:1), height by aspect.
    static func estimatedSizeMM(logicalWidth: Int, logicalHeight: Int) -> (width: Double, height: Double) {
        let w = Double(logicalWidth) / 1280 * 217.5
        return (w, w * Double(logicalHeight) / Double(logicalWidth))
    }

    /// Same as `plan(panel:mode:)` with `.auto` and an unknown physical size.
    static func plan(panelWidth: Int, panelHeight: Int, maxEncodedLongSide: Int = maxEncodedLongSide) -> DisplayPlan {
        plan(panel: ClientPanel(width: panelWidth, height: panelHeight), mode: .auto, maxEncodedLongSide: maxEncodedLongSide)
    }

    /// Rules: the panel is taken as landscape and rounded down to even sizes (4:2:0 video).
    /// - auto: a panel whose long side exceeds the encoded cap is dense: HiDPI (logical = panel / 2), otherwise 1:1.
    /// - off: always 1:1 (logical = panel).
    /// - on: HiDPI at `macPointsPerInch` from the physical width (clamped to 640 points...panel width); framebuffer = 2x logical.
    /// The stream is the panel (auto: the framebuffer) scaled down (same aspect) so its long side is at most `maxEncodedLongSide`.
    static func plan(panel: ClientPanel, mode: HiDPIMode = .auto, maxEncodedLongSide: Int = maxEncodedLongSide) -> DisplayPlan {
        var w = panel.width, h = panel.height
        guard panelRange.contains(w), panelRange.contains(h) else {
            return plan(panel: ClientPanel(width: defaultPanel.width, height: defaultPanel.height), mode: mode, maxEncodedLongSide: maxEncodedLongSide)
        }
        if h > w { swap(&w, &h) }
        w = even(w); h = even(h)
        // Physical size: the tablet's own, else the estimate for the panel as "auto" would lay it out (independent of the mode).
        let dense = w > maxEncodedLongSide
        let size: (Double, Double)
        if let mw = panel.widthMM, let mh = panel.heightMM, mw > 0, mh > 0 { size = (mw, mh) } else {
            let e = estimatedSizeMM(logicalWidth: even(dense ? w / 2 : w), logicalHeight: even(dense ? h / 2 : h)); size = (e.width, e.height)
        }
        var lw = w, lh = h, hi = false
        var sw = w, sh = h
        switch mode {
        case .off: break
        case .auto:
            if dense { hi = true; lw = even(w / 2); lh = even(h / 2); sw = lw * 2; sh = lh * 2 }
        case .on:
            let want = even(Int((size.0 / 25.4 * macPointsPerInch).rounded()))
            lw = min(max(want, minOnLogicalWidth), w)
            lh = even(Int((Double(lw) * Double(h) / Double(w)).rounded()))
            hi = true
        }
        if sw > maxEncodedLongSide {
            let pw = sw, ph = sh
            sw = even(maxEncodedLongSide)
            sh = max(2, 2 * Int((Double(ph) * Double(sw) / Double(pw) / 2).rounded()))
        }
        return DisplayPlan(logicalWidth: lw, logicalHeight: lh, hiDPI: hi, streamWidth: sw, streamHeight: sh, widthMM: size.0, heightMM: size.1)
    }

    private static func even(_ v: Int) -> Int { v & ~1 }
}

/// HiDPI setting (menu bar "HiDPI", `TD_HIDPI`).
enum HiDPIMode: String {
    case auto, on, off

    /// `TD_HIDPI` value: nil when unset; an invalid value is a warning and `.auto`.
    static func fromEnv(_ value: String?) -> (mode: HiDPIMode?, warning: String?) {
        guard let value else { return (nil, nil) }
        if let m = HiDPIMode(rawValue: value) { return (m, nil) }
        return (.auto, "warning: TD_HIDPI=\(value) is not auto|on|off; using auto")
    }
}
