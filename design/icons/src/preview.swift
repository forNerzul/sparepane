// preview.swift <icons dir> <out.png>  -> composes the approval sheet from generated assets
import AppKit
let dir = CommandLine.arguments[1], out = CommandLine.arguments[2]
func img(_ p: String) -> NSImage { NSImage(contentsOfFile: dir + "/" + p)! }
let W = 1400, H = 960
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx
ctx.imageInterpolation = .high
func fill(_ r: NSRect, _ c: NSColor) { c.setFill(); NSBezierPath(rect: r).fill() }
func txt(_ s: String, _ x: CGFloat, _ y: CGFloat, _ c: NSColor = .black, _ size: CGFloat = 15, bold: Bool = false) {
  s.draw(at: NSPoint(x: x, y: CGFloat(H) - y - size - 2), withAttributes: [.font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size), .foregroundColor: c])
}
func put(_ i: NSImage, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, tint: NSColor? = nil, clip: NSBezierPath? = nil) {
  let r = NSRect(x: x, y: CGFloat(H) - y - h, width: w, height: h)
  NSGraphicsContext.saveGraphicsState()
  if let c = clip { var t = AffineTransform(); t.translate(x: r.minX, y: r.minY); let p = c.copy() as! NSBezierPath; p.transform(using: t); p.addClip() }
  if let t = tint {
    let tmp = NSImage(size: r.size); tmp.lockFocus()
    i.draw(in: NSRect(origin: .zero, size: r.size)); t.setFill(); NSRect(origin: .zero, size: r.size).fill(using: .sourceAtop); tmp.unlockFocus()
    tmp.draw(in: r)
  } else { i.draw(in: r) }
  NSGraphicsContext.restoreGraphicsState()
}
fill(NSRect(x: 0, y: 0, width: W, height: H), NSColor(white: 0.5, alpha: 1))
fill(NSRect(x: 0, y: 0, width: 700, height: CGFloat(H)), NSColor(white: 0.96, alpha: 1))
fill(NSRect(x: 700, y: 0, width: 700, height: CGFloat(H)), NSColor(white: 0.10, alpha: 1))
let L = NSColor.black, D = NSColor.white
// Section 1: app icon
for (ox, fg) in [(CGFloat(0), L), (700, D)] {
  txt("App icon (macOS) 1024 → 128 → 32", ox + 30, 20, fg, 17, bold: true)
  put(img("sparepane.png"), ox + 30, 55, 400, 400)
  put(img("sparepane.png"), ox + 460, 55, 128, 128)
  put(img("sparepane.png"), ox + 460, 205, 32, 32)
  txt("128 px", ox + 600, 120, fg); txt("32 px", ox + 505, 213, fg)
}
// Section 2: menu bar
let states = [("stopped", "detenida"), ("waiting", "esperando"), ("connected", "conectada")]
for (ox, bg, fg) in [(CGFloat(0), NSColor(white: 0.93, alpha: 1), L), (700, NSColor(white: 0.16, alpha: 1), D)] {
  txt("Menu bar template icons (real size @2x, and 4× zoom)", ox + 30, 490, fg == L ? L : D, 17, bold: true)
  fill(NSRect(x: ox, y: CGFloat(H) - 585, width: 700, height: 52), bg)
  var x = ox + 40
  for (s, es) in states {
    let i = img("menubar/menubar-\(s)@2x.png")
    put(i, x, 513 + 17, 26, 18, tint: fg)
    txt(es, x + 32, 521 + 18, fg, 13)
    x += 150
    put(i, ox + 40 + CGFloat(states.firstIndex { $0.0 == s }!) * 200, 600, 104, 72, tint: fg)
    txt(es, ox + 40 + CGFloat(states.firstIndex { $0.0 == s }!) * 200, 676, fg, 13)
  }
}
// Section 3: Android
let masks: [(String, (NSRect) -> NSBezierPath)] = [
  ("circle", { NSBezierPath(ovalIn: $0) }),
  ("squircle", { NSBezierPath(roundedRect: $0, xRadius: $0.width * 0.34, yRadius: $0.width * 0.34) }),
  ("rounded square", { NSBezierPath(roundedRect: $0, xRadius: $0.width * 0.18, yRadius: $0.width * 0.18) })]
txt("Android adaptive icon (masks) and themed monochrome (Android 13+)", 30, 720, L, 17, bold: true)
let fgI = img("android/preview/ic_launcher_foreground_432.png"), bgI = img("android/preview/ic_launcher_background_432.png"), moI = img("android/preview/ic_launcher_monochrome_432.png")
let S: CGFloat = 150
func tile(_ x: CGFloat, _ y: CGFloat, _ m: (NSRect) -> NSBezierPath, themed: Bool) {
  let r = NSRect(x: x, y: CGFloat(H) - y - S, width: S, height: S)
  let full = S * 108 / 72
  let fr = NSRect(x: r.midX - full / 2, y: r.midY - full / 2, width: full, height: full)
  NSGraphicsContext.saveGraphicsState()
  m(r).addClip()
  if themed {
    NSColor(red: 0.80, green: 0.86, blue: 1.0, alpha: 1).setFill(); r.fill()
    let tmp = NSImage(size: fr.size); tmp.lockFocus()
    moI.draw(in: NSRect(origin: .zero, size: fr.size)); NSColor(red: 0.10, green: 0.15, blue: 0.38, alpha: 1).setFill()
    NSRect(origin: .zero, size: fr.size).fill(using: .sourceAtop); tmp.unlockFocus(); tmp.draw(in: fr)
  } else { bgI.draw(in: fr); fgI.draw(in: fr) }
  NSGraphicsContext.restoreGraphicsState()
}
for (k, m) in masks.enumerated() {
  let x = 30 + CGFloat(k) * 190
  tile(x, 760, m.1, themed: false)
  txt(m.0, x + 30, 920, L, 13)
}
for (k, m) in masks.prefix(2).enumerated() {
  let x = 740 + CGFloat(k) * 190
  tile(x, 760, m.1, themed: true)
  txt("themed · " + m.0, x + 20, 920, D, 13)
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
