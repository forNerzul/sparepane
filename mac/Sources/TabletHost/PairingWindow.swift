import AppKit
import CoreImage

/// QR code of `text` (CIQRCodeGenerator, error correction M), scaled to whole-pixel modules with no smoothing and a quiet zone.
func makeQRImage(_ text: String, modulePixels: Int = 8) -> NSImage? {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("M", forKey: "inputCorrectionLevel")
    guard let out = f.outputImage else { return nil }
    let ctx = CIContext(options: [.useSoftwareRenderer: true])
    let scaled = out.transformed(by: CGAffineTransform(scaleX: CGFloat(modulePixels), y: CGFloat(modulePixels)))
    let quiet = CGFloat(modulePixels * 4)
    let padded = scaled.composited(over: CIImage(color: .white).cropped(to: scaled.extent.insetBy(dx: -quiet, dy: -quiet)))
    guard let cg = ctx.createCGImage(padded, from: padded.extent) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}

/// "Pair a tablet…": shows the QR of a fresh pairing URI and its remaining validity. The URI (it contains the single-use secret)
/// is only ever held in memory here and drawn as a QR; it is never printed or logged.
final class PairingWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let imageView = NSImageView()
    private let timeLabel = NSTextField(labelWithString: "")
    private let newCode = NSButton(title: "New code", target: nil, action: nil)
    private var timer: Timer?
    private var expires = Date.distantPast
    private let makeURI: () -> String
    private let lifetime: TimeInterval

    init(lifetime: TimeInterval, makeURI: @escaping () -> String) {
        self.makeURI = makeURI; self.lifetime = lifetime
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 470), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Pair a tablet"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let title = NSTextField(wrappingLabelWithString: "In the Sparepane app on the tablet, tap Pair and scan this code.\nOver USB the tablet is paired automatically.")
        title.alignment = .center
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setAccessibilityLabel("Pairing QR code")
        timeLabel.alignment = .center
        newCode.target = self; newCode.action = #selector(refresh)
        let stack = NSStackView(views: [title, imageView, timeLabel, newCode])
        stack.orientation = .vertical; stack.spacing = 12; stack.alignment = .centerX
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = NSView()
        window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
            title.widthAnchor.constraint(equalToConstant: 320),
            imageView.widthAnchor.constraint(equalToConstant: 300), imageView.heightAnchor.constraint(equalToConstant: 300),
        ])
        window.center()
    }

    var isVisible: Bool { window.isVisible }
    var remaining: TimeInterval { expires.timeIntervalSinceNow }
    var timeText: String { timeLabel.stringValue }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    /// Diagnostics (TD_APP_DEMO): renders the window content to a PNG without needing Screen Recording.
    func snapshotPNG(to path: String) {
        guard let v = window.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// Host stopped: the code would lead nowhere.
    func close() { window.close() }

    @objc private func refresh() {
        expires = Date().addingTimeInterval(lifetime)
        imageView.image = makeQRImage(makeURI())
        imageView.alphaValue = 1
        tick()
    }

    private func tick() {
        let left = remaining
        if left <= 0 {
            timeLabel.stringValue = "Code expired"
            imageView.alphaValue = 0.15   // an expired code must not look scannable
        } else {
            timeLabel.stringValue = "Valid for \(formatRemaining(left)), single use"
        }
    }

    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil; imageView.image = nil }
}
