import Foundation
import CoreVideo
import CoreGraphics

/// S11a: ScreenCaptureKit reports a `.complete` frame (with dirty rects) when the pointer merely moves over a window
/// (measured: the whole window rect is re-composited with identical pixels). Such a frame must not be encoded, sent
/// or arm the repeat flush. Decision: encode only if the pixels inside the dirty region really differ from the last
/// ENCODED frame, within `tolerance` (pixels outside the dirty rects are unchanged by definition).
/// Largest per-sample (luma or chroma) difference still treated as "same image". Measured: with a window under the
/// moving pointer SCK delivers frames whose sidebar/toolbar differ from the previous one by <= 2 levels of 255
/// (compositing noise, invisible). Comparing against the last ENCODED frame keeps the tablet within this bound.
let frameTolerance = 2

func frameChanged(_ new: CVPixelBuffer, since previous: CVPixelBuffer?, dirtyRects: [CGRect]?, scale: Double = 1, tolerance: Int = frameTolerance) -> Bool {
    guard let previous else { return true }
    let w = CVPixelBufferGetWidth(new), h = CVPixelBufferGetHeight(new)
    guard CVPixelBufferGetPixelFormatType(new) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
          CVPixelBufferGetPixelFormatType(previous) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
          CVPixelBufferGetWidth(previous) == w, CVPixelBufferGetHeight(previous) == h,
          CVPixelBufferGetPlaneCount(new) == 2, CVPixelBufferGetPlaneCount(previous) == 2 else { return true }
    // Region to compare: the union of the dirty rects (in buffer pixels, even-aligned for the half-size chroma plane),
    // or the whole frame when SCK gave none.
    var x0 = 0, y0 = 0, x1 = w, y1 = h
    if let rects = dirtyRects, !rects.isEmpty {
        let u = rects.reduce(CGRect.null) { $0.union($1) }
        x0 = max(0, Int((u.minX * scale).rounded(.down))) & ~1
        y0 = max(0, Int((u.minY * scale).rounded(.down))) & ~1
        x1 = min(w, (Int((u.maxX * scale).rounded(.up)) + 1) & ~1)
        y1 = min(h, (Int((u.maxY * scale).rounded(.up)) + 1) & ~1)
        if x1 <= x0 || y1 <= y0 { return false }   // an empty or off-frame region changes nothing
    }
    CVPixelBufferLockBaseAddress(new, .readOnly); CVPixelBufferLockBaseAddress(previous, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(new, .readOnly); CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
    // plane 0: luma, 1 byte/pixel; plane 1: interleaved CbCr, 2 bytes per 2x2 pixels
    for plane in 0..<2 {
        guard let a = CVPixelBufferGetBaseAddressOfPlane(new, plane), let b = CVPixelBufferGetBaseAddressOfPlane(previous, plane) else { return true }
        let sa = CVPixelBufferGetBytesPerRowOfPlane(new, plane), sb = CVPixelBufferGetBytesPerRowOfPlane(previous, plane)
        let (px0, px1, py0, py1) = plane == 0 ? (x0, x1, y0, y1) : (x0, x1, y0 / 2, y1 / 2)   // chroma: x bytes == pixels, rows halve
        for row in py0..<py1 {
            let ra = a + row * sa + px0, rb = b + row * sb + px0
            if memcmp(ra, rb, px1 - px0) == 0 { continue }
            if tolerance <= 0 { return true }
            let pa = ra.assumingMemoryBound(to: UInt8.self), pb = rb.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(px1 - px0) where abs(Int(pa[i]) - Int(pb[i])) > tolerance { return true }
        }
    }
    return false
}

/// Diagnostics (TD_CAPTURE_DEBUG): (differing luma pixels, max |delta|) over the whole frame.
func lumaDiffStats(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> (count: Int, maxDelta: Int) {
    guard CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) else { return (-1, -1) }
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    guard let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0), let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return (-1, -1) }
    let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0), sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var n = 0, m = 0
    for y in 0..<CVPixelBufferGetHeight(a) {
        let ra = pa.advanced(by: y * sa).assumingMemoryBound(to: UInt8.self), rb = pb.advanced(by: y * sb).assumingMemoryBound(to: UInt8.self)
        for x in 0..<CVPixelBufferGetWidth(a) where ra[x] != rb[x] { n += 1; m = max(m, abs(Int(ra[x]) - Int(rb[x]))) }
    }
    return (n, m)
}
