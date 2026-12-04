import Foundation
import CVirtualDisplay

/// 1280x800 @ 60 Hz non-HiDPI virtual display (S1). Exists only while this object (and process) lives.
final class VirtualDisplay {
    static let width = 1280, height = 800
    private let display: CGVirtualDisplay
    var displayID: CGDirectDisplayID { display.displayID }

    init?() {
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue.main
        desc.name = "Sparepane"
        desc.maxPixelsWide = UInt32(Self.width)
        desc.maxPixelsHigh = UInt32(Self.height)
        // ~10.1" 16:10 panel: 217.5 x 135.9 mm
        desc.sizeInMillimeters = CGSize(width: 217.5, height: 135.9)
        desc.vendorID = 0x7464   // "td"
        desc.productID = 0x0001
        desc.serialNum = 0x0001
        desc.terminationHandler = { _, _ in }
        let d = CGVirtualDisplay(descriptor: desc)
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(Self.width), height: UInt32(Self.height), refreshRate: 60)]
        guard d.apply(settings), d.displayID != 0 else { return nil }
        display = d
        Self.selectMode(d.displayID)
    }

    /// The OS may bring the display up in a smaller default mode (800x500); force 1280x800 @ 60 Hz.
    private static func selectMode(_ id: CGDirectDisplayID) {
        for _ in 0..<30 {
            if let cur = CGDisplayCopyDisplayMode(id), cur.pixelWidth == width, cur.pixelHeight == height { return }
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode],
               let m = modes.first(where: { $0.pixelWidth == width && $0.pixelHeight == height && $0.width == width }) {
                var cfg: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&cfg) == .success, let cfg {
                    CGConfigureDisplayWithDisplayMode(cfg, id, m, nil)
                    CGCompleteDisplayConfiguration(cfg, .forSession)
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))   // keep the main queue/run loop serviced (the display callbacks use it)
        }
        let cur = CGDisplayCopyDisplayMode(id).map { "\($0.pixelWidth)x\($0.pixelHeight)" } ?? "none"
        print("[host] warning: could not switch the virtual display to \(width)x\(height) (current mode \(cur))")
    }
}
