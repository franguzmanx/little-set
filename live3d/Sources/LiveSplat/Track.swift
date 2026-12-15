// Where the head is in each frame, and how to carry a picture made from an older frame to where the head is now.
//
// Why: the shape of the face (depth, or normals) takes 20 to 40 ms to work out, so it is always made from a frame that is one to
// four frames old. Laid over the newest frame as it is, the old outline of the head lands across the moving face and shows as
// bands. So every shape picture is stamped with the head position of the frame it came from, and is moved to the head's position
// in the frame it is used on.
import CoreImage
import CoreVideo

struct HeadPose {
    var c = CGPoint.zero        // middle of the head, in frame pixels (y up)
    var w: CGFloat = 0          // mean width of the head, in pixels
    var band: CGFloat = 0       // height of the strip it was measured on: two poses compare only when this is the same
    var ok = false

    /// The move that carries a picture from the frame with pose `a` to the frame with pose `b`, and how far the head went (in head widths).
    static func move(from a: HeadPose?, to b: HeadPose?) -> (t: CGAffineTransform, far: CGFloat) {
        guard let a, let b, a.ok, b.ok, a.band == b.band, a.w > 1, b.w > 1 else { return (.identity, 0) }
        let s = min(max(b.w / a.w, 0.8), 1.25), d = hypot(b.c.x - a.c.x, b.c.y - a.c.y)
        // still head: no move at all, so a held pose never makes the shading swim
        if d < 1.5, abs(s - 1) < 0.012 { return (.identity, 0) }
        return (CGAffineTransform(translationX: b.c.x, y: b.c.y).scaledBy(x: s, y: s).translatedBy(x: -a.c.x, y: -a.c.y), d / a.w + abs(s - 1) * 2)
    }
}

/// Head pose from the person matte alone (under 1 ms): the top strip of the silhouette, as tall as a head.
/// Every step is a soft sum, so the result moves smoothly with the matte, without pixel steps.
final class HeadTracker {
    private let gw = 128, gh = 72
    private var px: [UInt8]
    private var faceW: CGFloat = 0
    init() { px = [UInt8](repeating: 0, count: 128 * 72) }

    /// faceWidth: the face as a part of the frame width (from calibration). Kept until it changes by more than 15 %.
    func pose(mask: CIImage, faceWidth: CGFloat) -> HeadPose {
        if faceW == 0 || abs(faceWidth / faceW - 1) > 0.15 { faceW = faceWidth }
        let ext = CGRect(x: 0, y: 0, width: W, height: H), cell = W / CGFloat(gw)
        let small = mask.cropped(to: ext).clampedToExtent().applyingGaussianBlur(sigma: 4).transformed(by: CGAffineTransform(scaleX: 1 / cell, y: 1 / cell))
        ciContext.render(small, toBitmap: &px, rowBytes: gw, bounds: CGRect(x: 0, y: 0, width: gw, height: gh), format: .R8, colorSpace: nil)
        var mass = [CGFloat](repeating: 0, count: gh), mx = [CGFloat](repeating: 0, count: gh), all: CGFloat = 0
        for y in 0..<gh {                      // row 0 is the top of the picture
            var m = 0, x1 = 0
            for x in 0..<gw { let v = Int(px[y * gw + x]); m += v; x1 += v * x }
            mass[y] = CGFloat(m) / 255; mx[y] = CGFloat(x1) / 255 + mass[y] * 0.5; all += mass[y]
        }
        let hb = (1.5 * faceW * W / cell).rounded()
        guard all > 40, hb >= 4 else { return HeadPose() }
        // the top of the head: where the silhouette has gathered three cells of area, counted from above
        var acc: CGFloat = 0, top: CGFloat = -1
        for y in 0..<gh { if acc + mass[y] >= 3 { top = CGFloat(y) + (3 - acc) / max(mass[y], 1e-3); break }; acc += mass[y] }
        guard top >= 0 else { return HeadPose() }
        var M: CGFloat = 0, sx: CGFloat = 0, sy: CGFloat = 0
        for y in max(Int(top) - 1, 0)..<min(Int(top + hb) + 2, gh) {
            let yc = CGFloat(y) + 0.5, k = min(max(yc - top + 0.5, 0), 1) * min(max(top + hb - yc + 0.5, 0), 1)
            M += k * mass[y]; sx += k * mx[y]; sy += k * mass[y] * yc
        }
        guard M > 8 else { return HeadPose() }
        return HeadPose(c: CGPoint(x: sx / M * cell, y: H - sy / M * cell), w: M / hb * cell, band: hb, ok: true)
    }
}

/// Buffers for results that another queue may still be reading. Each result gets its own buffer and gives it back when nobody holds it:
/// nothing is ever drawn into a buffer that a frame in progress still shows.
final class BufPool {
    private var pool: CVPixelBufferPool?
    init(_ w: Int, _ h: Int, _ format: OSType = kCVPixelFormatType_64RGBAHalf) {
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }
    func make() -> CVPixelBuffer? {
        var b: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b) == kCVReturnSuccess else { return nil }
        return b
    }
    /// Draw the image into a fresh buffer and give it back as an image that owns that buffer.
    func keep(_ im: CIImage, _ bounds: CGRect, _ space: CGColorSpace?, context: CIContext? = nil) -> CIImage? {
        guard let b = make() else { return nil }
        (context ?? ciContext).render(im, to: b, bounds: bounds, colorSpace: space)
        return CIImage(cvPixelBuffer: b, options: [.colorSpace: space ?? NSNull()])
    }
    /// Return any unused pooled IOSurfaces back to the OS immediately.
    func flush() {
        if let pool { CVPixelBufferPoolFlush(pool, .excessBuffers) }
    }
}

func smooth(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat { let t = min(max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t) }
