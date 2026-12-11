import Foundation

/// Virtual display / capture / encoder sizes for one client panel (S2). Pure: decided from the panel size in the client hello.
struct DisplayPlan: Equatable {
    /// Display size in points (what `CGDisplayBounds` reports and what the Mac lays windows out in).
    var logicalWidth: Int, logicalHeight: Int
    /// HiDPI mode: the framebuffer is 2x the logical size.
    var hiDPI: Bool
    /// Stream size: what ScreenCaptureKit scales the display to, what the encoder encodes and the host hello announces.
    var streamWidth: Int, streamHeight: Int
    var pixelWidth: Int { logicalWidth * (hiDPI ? 2 : 1) }
    var pixelHeight: Int { logicalHeight * (hiDPI ? 2 : 1) }
}

enum DisplayPlanner {
    static let defaultPanel = (width: 1280, height: 800)
    /// Longest encoded side the phones/tablets decode in hardware with margin (1080p-class, level 4.x).
    static let maxEncodedLongSide = 1920
    /// Panel sizes outside this range (per side) are not believable; the default is used.
    static let panelRange = 320...8192

    /// Rules: the panel is taken as landscape and rounded down to even sizes (4:2:0 video). A panel whose long side exceeds the
    /// encoded cap is dense: it gets a HiDPI mode (logical = panel / 2, so the UI keeps a usable size), otherwise the mode is 1:1.
    /// The stream is the framebuffer scaled down (same aspect) so its long side is at most `maxEncodedLongSide`.
    static func plan(panelWidth: Int, panelHeight: Int, maxEncodedLongSide: Int = maxEncodedLongSide) -> DisplayPlan {
        var w = panelWidth, h = panelHeight
        guard panelRange.contains(w), panelRange.contains(h) else { return plan(panelWidth: defaultPanel.width, panelHeight: defaultPanel.height, maxEncodedLongSide: maxEncodedLongSide) }
        if h > w { swap(&w, &h) }
        let hi = w > maxEncodedLongSide
        let lw = even(hi ? w / 2 : w), lh = even(hi ? h / 2 : h)
        let pw = hi ? lw * 2 : lw, ph = hi ? lh * 2 : lh
        var sw = pw, sh = ph
        if pw > maxEncodedLongSide {
            sw = even(maxEncodedLongSide)
            sh = max(2, 2 * Int((Double(ph) * Double(sw) / Double(pw) / 2).rounded()))
        }
        return DisplayPlan(logicalWidth: lw, logicalHeight: lh, hiDPI: hi, streamWidth: sw, streamHeight: sh)
    }

    private static func even(_ v: Int) -> Int { v & ~1 }
}
