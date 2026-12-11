import Foundation
import CVirtualDisplay

/// Virtual display @ 60 Hz in the mode of a `DisplayPlan` (S1, S2): 1:1 (non-HiDPI) or HiDPI (framebuffer 2x the logical size).
/// Exists only while this object (and process) lives; release it before creating the display for another client.
final class VirtualDisplay {
    let plan: DisplayPlan
    private let display: CGVirtualDisplay
    var displayID: CGDirectDisplayID { display.displayID }

    init?(plan: DisplayPlan = DisplayPlanner.plan(panelWidth: DisplayPlanner.defaultPanel.width, panelHeight: DisplayPlanner.defaultPanel.height)) {
        self.plan = plan
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue(label: "sparepane.display")   // never main: the mode switch polls without servicing it
        desc.name = "Sparepane"
        desc.maxPixelsWide = UInt32(plan.pixelWidth)
        desc.maxPixelsHigh = UInt32(plan.pixelHeight)
        // Physical size: ~10.1" tablet (217.5 mm wide) at 1:1; HiDPI panels are denser, so keep the same ~127 dpi per logical point.
        let mmWide = Double(plan.logicalWidth) / 1280 * 217.5
        desc.sizeInMillimeters = CGSize(width: mmWide, height: mmWide * Double(plan.logicalHeight) / Double(plan.logicalWidth))
        desc.vendorID = 0x7464   // "td"
        desc.productID = 0x0001
        desc.serialNum = 0x0001
        desc.terminationHandler = { _, _ in }
        let d = CGVirtualDisplay(descriptor: desc)
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = plan.hiDPI ? 1 : 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(plan.logicalWidth), height: UInt32(plan.logicalHeight), refreshRate: 60)]
        guard d.apply(settings), d.displayID != 0 else { return nil }
        display = d
        guard Self.selectMode(d.displayID, plan) else { return nil }   // never announce a plan the display does not have
    }

    /// The OS may bring the display up in a smaller default mode (800x500); force the planned mode @ 60 Hz.
    private static func selectMode(_ id: CGDirectDisplayID, _ plan: DisplayPlan) -> Bool {
        let (lw, lh, pw, ph) = (plan.logicalWidth, plan.logicalHeight, plan.pixelWidth, plan.pixelHeight)
        for _ in 0..<30 {
            // Some displays (every one after the first in this process) report no current mode at all although they are up in the planned
            // size; then the bounds are the only evidence. A mode that is reported must match the plan exactly.
            let cur = CGDisplayCopyDisplayMode(id)
            if CGDisplayBounds(id).size == CGSize(width: lw, height: lh),
               cur.map({ plan.accepts(width: $0.width, height: $0.height, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight) }) ?? true { return true }
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode],
               let m = modes.first(where: { $0.pixelWidth == pw && $0.pixelHeight == ph && $0.width == lw && $0.height == lh }) {
                var cfg: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&cfg) == .success, let cfg {
                    CGConfigureDisplayWithDisplayMode(cfg, id, m, nil)
                    CGCompleteDisplayConfiguration(cfg, .forSession)
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let cur = CGDisplayCopyDisplayMode(id).map { "\($0.width)x\($0.height) (\($0.pixelWidth)x\($0.pixelHeight) px)" } ?? "none"
        print("[host] could not switch the virtual display to \(lw)x\(lh) (\(pw)x\(ph) px) (current mode \(cur))")
        return false
    }
}

extension DisplayPlan {
    /// Plan vs actual mode: accepted only when the display really is in the planned logical and pixel size.
    func accepts(width: Int, height: Int, pixelWidth pw: Int, pixelHeight ph: Int) -> Bool {
        width == logicalWidth && height == logicalHeight && pw == pixelWidth && ph == pixelHeight
    }
}
