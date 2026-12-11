// render.swift svg out width height  -> transparent PNG rendered via AppKit's SVG support
import AppKit
let a = CommandLine.arguments
guard a.count == 5, let img = NSImage(contentsOf: URL(fileURLWithPath: a[1])) else { FileHandle.standardError.write("render: bad input\n".data(using: .utf8)!); exit(1) }
let w = Int(a[3])!, h = Int(a[4])!
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: w, height: h)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current?.imageInterpolation = .high
img.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
