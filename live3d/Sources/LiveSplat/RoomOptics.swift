import CoreImage
import CoreVideo
import os

// Restore contrast between two lens scales. The narrower Gaussian suppresses
// detail beyond the measured camera bandwidth. Local bounds prevent ringing.
private let detailKernel = CIKernel(source: """
float light(vec3 c) {return dot(c,vec3(0.2126,0.7152,0.0722));}
kernel vec4 roomLensDetail(sampler original, sampler core, sampler surround, float amount) {
    vec2 p=destCoord(); vec4 pixel=sample(original,samplerTransform(original,p));
    float y=light(pixel.rgb);
    float narrow=light(sample(core,samplerTransform(core,p)).rgb);
    float broad=light(sample(surround,samplerTransform(surround,p)).rgb);
    float low=y, high=y, outerLow=y, outerHigh=y;
    for (int i=0;i<8;i++) {
        float theta=0.78539816*float(i);
        vec2 offset=floor(vec2(cos(theta),sin(theta))+vec2(0.5));
        float a=light(sample(original,samplerTransform(original,p+offset)).rgb);
        float z=light(sample(original,samplerTransform(original,p+3.0*offset)).rgb);
        low=min(low,a);high=max(high,a);outerLow=min(outerLow,z);outerHigh=max(outerHigh,z);
    }
    float contrast=sqrt(max(outerHigh,0.0))-sqrt(max(outerLow,0.0));
    float midBand = smoothstep(0.045,0.125,contrast)*(narrow-broad);
    float outY=mix(y,clamp(narrow+1.25*midBand,low,high),amount);
    return vec4(pixel.rgb*(outY/max(y,0.00001)),pixel.a);
}
""")

func roomDetail(_ image: CIImage, amount: CGFloat, sigma: CGFloat) -> CIImage {
    guard amount>0, let k=detailKernel else {return image}
    let padded=image.clampedToExtent()
    return k.apply(extent:image.extent,roiCallback:{ _,r in r.insetBy(dx:-3,dy:-3) },
                   arguments:[padded,padded.applyingGaussianBlur(sigma:sigma),padded.applyingGaussianBlur(sigma:3*sigma),amount]) ?? image
}

// Adjust small texture variations within one material. A gradient on a blurred
// plate misses thin leaves and opposite sides of a narrow highlight.
private let textureKernel = CIKernel(source: """
kernel vec4 roomTexture(sampler base, float amount) {
    vec2 p = destCoord();
    vec4 center = sample(base, samplerTransform(base, p));
    vec3 low = center.rgb, high = center.rgb, sum = vec3(0.0);
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            vec2 offset = vec2(float(x), float(y));
            vec3 c = sample(base, samplerTransform(base, p + offset)).rgb;
            vec3 rim = sample(base, samplerTransform(base, p + 2.0 * offset)).rgb;
            low = min(low, min(c, rim));
            high = max(high, max(c, rim));
            sum += c * (x == 0 ? 2.0 : 1.0) * (y == 0 ? 2.0 : 1.0);
        }
    }
    vec3 span = sqrt(max(high, vec3(0.0))) - sqrt(max(low, vec3(0.0)));
    float weight = 1.0 - smoothstep(0.012, 0.040, max(span.r, max(span.g, span.b)));
    vec3 adjusted = center.rgb + weight * amount * (center.rgb - sum / 16.0);
    return vec4(clamp(adjusted, low, high), center.a);
}
""")

/// Positive amounts recover texture. At -1 the binomial average removes fine residual.
func roomTexture(_ image: CIImage, amount: Double) -> CIImage {
    guard amount != 0, let kernel = textureKernel else { return image }
    return kernel.apply(extent: image.extent, roiCallback: { _, rect in rect.insetBy(dx: -2, dy: -2) },
                        arguments: [image.clampedToExtent(), amount]) ?? image
}

/// Applied optics belong to the capture device. Samples awaiting confirmation
/// belong to the current run of frames.
struct CameraLensFit {
    private var cameraID: String?
    var softness = 0.0
    var detail = 0.0
    var sigma = 1.0
    var hasReading = false

    mutating func selectCamera(_ id: String) {
        if id != cameraID {
            self = CameraLensFit()
            cameraID = id
        }
        discardSamples()
    }

    mutating func clearGoal() {
        goal = nil
        discardSamples()
    }

    private var window: (start: Double, last: Double, low: Double, count: Int)?
    private(set) var goal: Double?

    /// When capture EXIF does not report focus/aperture, presenter features have
    /// a small intrinsic edge-width margin over crisp 3D surfaces at 1280x720.
    /// Subtract that margin in quadrature so blur rises continuously from zero instead of
    /// jumping across a hard 1 px cliff, while sharp cameras stay at the natural
    /// optical floor instead of 0 px.
    static let unmeasuredFloorSigma = 0.55
    static let unmeasuredStartSigma = 0.65

    /// Reference natural optical defocus (Gaussian sigma in display px at 1280x720)
    /// for a near-pinhole 3D room whose back wall sits 3.8 m behind a presenter at
    /// 0.65 m. Matches real laptop-webcam DoF (~0.52 px) plus mild lens MTF so the
    /// room never looks CGI-sharp or artificially blurred like portrait mode.
    static let naturalBaseSigma = 0.70
    static let referenceSubjectMetres = 0.65
    static let referenceWallMetres = 3.80

    /// Minimum optical background blur (Gaussian sigma in display pixels), scaled
    /// physically by thin-lens wall separation (1 - subject / wall) and camera zoom.
    static func naturalFloor(wallMetres: Double?, zoomScale: Double = 1.0) -> Double {
        let wall = wallMetres.flatMap { $0.isFinite && $0 > referenceSubjectMetres ? $0 : nil } ?? referenceWallMetres
        let refFactor = 1.0 - referenceSubjectMetres / referenceWallMetres
        let wallFactor = max(0.0, 1.0 - referenceSubjectMetres / wall) / refFactor
        let clampedZoom = min(max(zoomScale.isFinite ? zoomScale : 1.0, 1.0), 1.6)
        return max(0.45, naturalBaseSigma * wallFactor * clampedZoom)
    }

    /// Nyquist softness added when a low-resolution camera (e.g. 640x480 or zoomed 720p)
    /// is upscaled to display pixels. Zero on native >= 1080p cameras at 1x zoom.
    static func upscaleSigma(cameraSize: CGSize?, outputSize: CGSize = CGSize(width: 1280, height: 720),
                             zoomScale: Double = 1.0) -> Double {
        guard let s = cameraSize, s.width > 0, s.height > 0,
              outputSize.width > 0, outputSize.height > 0 else { return 0 }
        let baseScale = max(Double(outputSize.width / s.width), Double(outputSize.height / s.height))
        let z = min(max(zoomScale.isFinite ? zoomScale : 1.0, 1.0), 2.5)
        let effective = baseScale * z
        guard effective > 1.05 else { return 0 }
        let raw = min(1.6, 0.55 * sqrt(effective * effective - 1.0))
        return (raw * 20).rounded() / 20
    }

    /// Softness caused by webcam spatial/temporal denoising in dim or high-ISO rooms.
    /// Zero in normal indoor/daylight conditions; quantized to 0.05 px to avoid cache thrash.
    static func lowLightSigma(grainRMS: Double, lux: Double?, iso: Double?) -> Double {
        var extra = 0.0
        if grainRMS.isFinite, grainRMS > 1.8 {
            let t = min(1.0, (grainRMS - 1.8) / 3.7)
            extra = max(extra, 0.80 * t)
        }
        if let lux, lux.isFinite, lux >= 0, lux < 80 {
            let t = min(1.0, log2(80.0 / max(lux, 5.0)) / 3.0)
            extra = max(extra, 0.65 * t)
        }
        if let iso, iso.isFinite, iso > 400 {
            let t = min(1.0, log2(iso / 400.0) / 3.0)
            extra = max(extra, 0.65 * t)
        }
        return (extra * 20).rounded() / 20
    }

    /// Combine room wall depth-of-field with camera-plane softness (resolution upscaling,
    /// low-light denoising, and edge-measured softness) in quadrature. When `measuredBlur`
    /// already represents wall-plane defocus (EXIF `diskPixels` or shallow-DoF background),
    /// use `max` so real lens bokeh is never double-counted.
    static func combineBlur(dofFloor: Double,
                            cameraResolutionSigma: Double = 0,
                            lowLightSigma: Double = 0,
                            measuredBlur: Double = 0,
                            measuredIncludesWallDoF: Bool = false) -> Double {
        let floorPlane = hypot(max(0, cameraResolutionSigma), max(0, lowLightSigma))
        let wallDoF = max(0, dofFloor)
        let measured = max(0, measuredBlur)
        if measuredIncludesWallDoF {
            return max(hypot(wallDoF, floorPlane), measured)
        }
        return hypot(wallDoF, max(floorPlane, measured))
    }

    /// Maximum blur multiplier over `nativeOptics` allowed when `PersonSharpnessCeiling`
    /// detects a virtual room sharper than the webcam presenter. Lets crisp 1080p rooms
    /// settle around ~2.1-2.5 px (at 0.96-1.05 px natural DoF floor) instead of clamping
    /// at 1.50 px, while bounding contrast outliers and keeping DSLR `wall` bokeh untouched.
    static let maxCeilingMultiplier = 2.35

    /// A fitted wall plane is the complete optical measurement. Texture on a
    /// jacket must not add another defocus pass to a shallow-focus lens.
    /// Mean gradient also measures subject matter. A wide window frame can
    /// retain the same integrated contrast after several pixels of defocus.
    static func outputBlur(baseline: Double, lens: Double, matched: Double?, wall: Double?,
                           ceiling: Double? = nil, cameraResolutionSigma: Double = 0,
                           lowLightSigma: Double = 0) -> Double {
        let optical = max(baseline, wall ?? matched ?? lens)
        guard wall == nil, let ceiling, ceiling.isFinite, ceiling > optical else { return optical }
        // Apply the sharpness-ceiling cap to the native optical term before adding
        // the camera's resolution and low-light softness in quadrature.
        let cameraPlane = min(optical, hypot(cameraResolutionSigma, lowLightSigma))
        let nativeOptics = sqrt(max(0, optical * optical - cameraPlane * cameraPlane))
        let limit = hypot(nativeOptics * Self.maxCeilingMultiplier, cameraPlane)
        return min(ceiling, limit)
    }

    /// A defocus disk has per-axis sigma diameter/4. The measured edge
    /// widths use contrast/peak gradient (sqrt(2π) times Gaussian sigma).
    static func targetWidth(presenter: Double, disk: Double?) -> Double {
        hypot(presenter, (disk ?? 0) * sqrt(2 * .pi) / 4)
    }

    static func required(target: Double, source: Double, disk: Double?, pixelScale: Double = 1) -> Bool {
        let minimumSigma = unmeasuredStartSigma * pixelScale
        return disk == nil && target*target - source*source > 2 * .pi * minimumSigma * minimumSigma
    }

    static func blurTarget(target: Double, source: Double, disk: Double?, pixelScale: Double = 1) -> Double {
        guard disk == nil else { return target }
        let minimumSigma = unmeasuredFloorSigma * pixelScale
        let floorVariance = 2 * .pi * minimumSigma * minimumSigma
        return sqrt(max(source * source, target * target - floorVariance))
    }

    mutating func discardSamples() { window = nil }

    /// A moving face can briefly look softer. Use the sharpest of successive
    /// readings, so one blurred frame cannot raise the confirmed width.
    mutating func confirmedWidth(_ width: Double, at time: Double) -> Double? {
        guard let w = window, time > w.last, time - w.last <= 1 else {
            window = (time, time, width, 1)
            return nil
        }
        let low = min(w.low, width)
        if w.count + 1 >= 3, time - w.start >= 0.5 {
            window = nil
            return low
        }
        window = (w.start, time, low, w.count + 1)
        return nil
    }

    mutating func accept(radius: Double) {
        let bounded = max(0, radius)
        if let goal, abs(bounded-goal) < 0.05 { return }
        goal = bounded
    }

    func advance(_ current: Double, seconds: Double) -> Double {
        guard let goal else { return current }
        let next = current + (goal-current) * -expm1(-min(max(0,seconds),0.15)/0.55)
        return abs(next-goal) <= 0.005 ? goal : next
    }
}

// Compare the resolving width of real and rendered edges of similar contrast,
// in native display pixels. A thin matte contour is never an optical reference.
struct LensEdges {
    enum Region { case presenter(CGRect), renderedRoom }
    private var widths = [[Float]](repeating: [], count: 4)
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private final class LumaScratch {
        var rgba: [UInt32] = []
        var luma: [Float] = []
    }

    private static let scratchPool = OSAllocatedUnfairLock(initialState: [LumaScratch]())

    private static func withScratch<R>(_ body: (LumaScratch) -> R) -> R {
        let scratch = scratchPool.withLock { pool -> LumaScratch in
            pool.popLast() ?? LumaScratch()
        }
        defer {
            scratchPool.withLock { pool in
                if pool.count < 4 { pool.append(scratch) }
            }
        }
        return body(scratch)
    }

    @inline(__always)
    private static func convertPacked32RowToLuma(
        src: UnsafePointer<UInt32>, dst: UnsafeMutablePointer<Float>, count: Int,
        w0: UInt32, w1: UInt32, w2: UInt32
    ) {
        let scale = SIMD8<Float>(repeating: 1.0 / 256.0)
        let mask = SIMD8<UInt32>(repeating: 0xFF)
        let vw0 = SIMD8<UInt32>(repeating: w0)
        let vw1 = SIMD8<UInt32>(repeating: w1)
        let vw2 = SIMD8<UInt32>(repeating: w2)
        var i = 0
        let vecEnd = count & ~7
        while i < vecEnd {
            let px = UnsafeRawPointer(src + i).loadUnaligned(as: SIMD8<UInt32>.self)
            let c0 = px & mask
            let c1 = (px &>> 8) & mask
            let c2 = (px &>> 16) & mask
            let sum = c0 &* vw0 &+ c1 &* vw1 &+ c2 &* vw2
            let out = SIMD8<Float>(sum) * scale
            UnsafeMutableRawPointer(dst + i).storeBytes(of: out, as: SIMD8<Float>.self)
            i += 8
        }
        while i < count {
            let px = src[i]
            let c0 = px & 0xFF
            let c1 = (px >> 8) & 0xFF
            let c2 = (px >> 16) & 0xFF
            dst[i] = Float(c0 &* w0 &+ c1 &* w1 &+ c2 &* w2) * (1.0 / 256.0)
            i += 1
        }
    }

    private static func tryDirectPixelBufferLuma(
        _ image: CIImage, rx0: Int, ry0: Int, rw: Int, rh: Int, fullH: Int,
        displayWeights: Bool, dst: UnsafeMutablePointer<Float>
    ) -> Bool {
        guard let pb = image.pixelBuffer,
              let cs = image.colorSpace, cs == Self.srgb else { return false }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isBGRA = fmt == kCVPixelFormatType_32BGRA
        let isRGBA = fmt == kCVPixelFormatType_32RGBA
        guard isBGRA || isRGBA else { return false }
        let pbW = CVPixelBufferGetWidth(pb), pbH = CVPixelBufferGetHeight(pb)
        guard fullH == pbH,
              image.extent == CGRect(x: 0, y: 0, width: pbW, height: pbH),
              rx0 >= 0, ry0 >= 0, rx0 + rw <= pbW, ry0 + rh <= pbH else { return false }
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return false }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let wR: UInt32 = displayWeights ? 77 : 54
        let wG: UInt32 = displayWeights ? 150 : 183
        let wB: UInt32 = displayWeights ? 29 : 19
        let w0 = isBGRA ? wB : wR
        let w2 = isBGRA ? wR : wB
        // Verify opaque alpha on all sampled pixels? Only opaque sRGB BGRA/RGBA
        // buffers are guaranteed bit-identical without alpha premultiplication differences.
        for row in 0..<rh {
            let rowPtr = base.advanced(by: (ry0 + row) * bpr + rx0 * 4).assumingMemoryBound(to: UInt32.self)
            convertPacked32RowToLuma(src: rowPtr, dst: dst + row * rw, count: rw, w0: w0, w1: wG, w2: w2)
        }
        return true
    }

    private static func fillLuma(
        _ image: CIImage, rx0: Int, ry0: Int, rw: Int, rh: Int, fullH: Int,
        displayWeights: Bool, context: CIContext, scratch: LumaScratch,
        dst: UnsafeMutablePointer<Float>
    ) {
        let count = rw * rh
        guard count > 0 else { return }
        if tryDirectPixelBufferLuma(image, rx0: rx0, ry0: ry0, rw: rw, rh: rh, fullH: fullH,
                                    displayWeights: displayWeights, dst: dst) {
            return
        }
        if scratch.rgba.count < count {
            scratch.rgba = [UInt32](repeating: 0, count: count)
        }
        let wR: UInt32 = displayWeights ? 77 : 54
        let wG: UInt32 = displayWeights ? 150 : 183
        let wB: UInt32 = displayWeights ? 29 : 19
        scratch.rgba.withUnsafeMutableBufferPointer { rgbaBuf in
            guard let rgbaBase = rgbaBuf.baseAddress else { return }
            context.render(image, toBitmap: rgbaBase, rowBytes: 4 * rw,
                           bounds: CGRect(x: rx0, y: fullH - (ry0 + rh), width: rw, height: rh),
                           format: .RGBA8, colorSpace: Self.srgb)
            convertPacked32RowToLuma(src: rgbaBase, dst: dst, count: count, w0: wR, w1: wG, w2: wB)
        }
    }

    static func lumaMap(_ image: CIImage, displayWeights: Bool = false) -> [Float] {
        renderLuma(image, rx0: 0, ry0: 0, rw: Int(W), rh: Int(H), fullH: Int(H), displayWeights: displayWeights)
    }

    static func withLumaMap<R>(_ image: CIImage, displayWeights: Bool = false, _ body: (UnsafeBufferPointer<Float>) -> R) -> R {
        withRenderedLuma(image, rx0: 0, ry0: 0, rw: Int(W), rh: Int(H), fullH: Int(H), displayWeights: displayWeights, body)
    }

    static func renderLuma(_ image: CIImage, rx0: Int, ry0: Int, rw: Int, rh: Int, fullH: Int,
                           displayWeights: Bool = false, context: CIContext = ciContext) -> [Float] {
        let count = rw * rh
        guard count > 0 else { return [] }
        return withScratch { scratch in
            Array<Float>(unsafeUninitializedCapacity: count) { dstBuf, initializedCount in
                if let dstBase = dstBuf.baseAddress {
                    fillLuma(image, rx0: rx0, ry0: ry0, rw: rw, rh: rh, fullH: fullH,
                             displayWeights: displayWeights, context: context, scratch: scratch, dst: dstBase)
                }
                initializedCount = count
            }
        }
    }

    static func withRenderedLuma<R>(_ image: CIImage, rx0: Int, ry0: Int, rw: Int, rh: Int, fullH: Int,
                                    displayWeights: Bool = false, context: CIContext = ciContext,
                                    _ body: (UnsafeBufferPointer<Float>) -> R) -> R {
        let count = rw * rh
        guard count > 0 else { return body(UnsafeBufferPointer<Float>(start: nil, count: 0)) }
        return withScratch { scratch in
            if scratch.luma.count < count {
                scratch.luma = [Float](repeating: 0, count: count)
            }
            return scratch.luma.withUnsafeMutableBufferPointer { lumaBuf in
                if let dstBase = lumaBuf.baseAddress {
                    fillLuma(image, rx0: rx0, ry0: ry0, rw: rw, rh: rh, fullH: fullH,
                             displayWeights: displayWeights, context: context, scratch: scratch, dst: dstBase)
                }
                return body(UnsafeBufferPointer(start: lumaBuf.baseAddress, count: count))
            }
        }
    }

    init(luma: [Float], coverage: [Float]) {
        luma.withUnsafeBufferPointer { buf in
            scan(lum: buf, rx0: 0, ry0: 0, rw: Int(W), rh: Int(H), fullW: Int(W), fullH: Int(H),
                 coverage: coverage, presenter: false, face: nil, xLo: 10, xHi: Int(W) - 11, yLo: 10, yHi: Int(H) - 11)
        }
    }

    /// One read of the picture serves every region measured in it.
    static func luminance(_ image: CIImage) -> [Float] {
        lumaMap(image)
    }

    init(_ image: CIImage, coverage: [Float], region: Region, noiseRMS: Double = 0) {
        let w = Int(W), h = Int(H)
        let noise = noiseRMS.isFinite ? max(0, Float(noiseRMS)) : 0
        switch region {
        case .presenter(let box):
            // Include the hairline, collar and upper chest of the observed
            // face. The eroded mask below still excludes the silhouette.
            let face = CGRect(x: box.minX - 0.5 * box.width, y: box.minY - box.height,
                              width: 2 * box.width, height: 2.15 * box.height)
            let xLo = max(10, Int(floor(face.minX * W)))
            let xHi = min(w - 11, Int(ceil(face.maxX * W)))
            let yLo = max(10, Int(floor((1 - face.maxY) * H)))
            let yHi = min(h - 11, Int(ceil((1 - face.minY) * H)))
            guard xLo <= xHi, yLo <= yHi else { return }
            let rx0 = max(0, xLo - 7), rx1 = min(w, xHi + 8)
            let ry0 = max(0, yLo - 7), ry1 = min(h, yHi + 8)
            let rw = rx1 - rx0, rh = ry1 - ry0
            Self.withRenderedLuma(image, rx0: rx0, ry0: ry0, rw: rw, rh: rh, fullH: h) { lum in
                scan(lum: lum, rx0: rx0, ry0: ry0, rw: rw, rh: rh, fullW: w, fullH: h,
                     coverage: coverage, presenter: true, face: face, xLo: xLo, xHi: xHi, yLo: yLo, yHi: yHi, noiseRMS: noise)
            }
        case .renderedRoom:
            Self.withRenderedLuma(image, rx0: 0, ry0: 0, rw: w, rh: h, fullH: h) { lum in
                scan(lum: lum, rx0: 0, ry0: 0, rw: w, rh: h, fullW: w, fullH: h,
                     coverage: coverage, presenter: false, face: nil, xLo: 10, xHi: w - 11, yLo: 10, yHi: h - 11, noiseRMS: noise)
            }
        }
    }

    init(luminance lum: [Float], coverage: [Float], region: Region, noiseRMS: Double = 0,
         width: Int? = nil, height: Int? = nil, gridWidth: Int? = nil, gridHeight: Int? = nil) {
        let w = width ?? (Int(W) > 0 ? Int(W) : 1280)
        let h = height ?? (Int(H) > 0 ? Int(H) : 720)
        let gw = gridWidth ?? (GW > 0 ? GW : 64)
        let gh = gridHeight ?? (GH > 0 ? GH : 36)
        let noise = noiseRMS.isFinite ? max(0, Float(noiseRMS)) : 0
        lum.withUnsafeBufferPointer { buf in
            switch region {
            case .presenter(let box):
                let face = CGRect(x: box.minX - 0.5 * box.width, y: box.minY - box.height,
                                  width: 2 * box.width, height: 2.15 * box.height)
                let xLo = max(10, Int(floor(face.minX * CGFloat(w))))
                let xHi = min(w - 11, Int(ceil(face.maxX * CGFloat(w))))
                let yLo = max(10, Int(floor((1 - face.maxY) * CGFloat(h))))
                let yHi = min(h - 11, Int(ceil((1 - face.minY) * CGFloat(h))))
                guard xLo <= xHi, yLo <= yHi else { return }
                scan(lum: buf, rx0: 0, ry0: 0, rw: w, rh: h, fullW: w, fullH: h, gw: gw, gh: gh,
                     coverage: coverage, presenter: true, face: face, xLo: xLo, xHi: xHi, yLo: yLo, yHi: yHi, noiseRMS: noise)
            case .renderedRoom:
                scan(lum: buf, rx0: 0, ry0: 0, rw: w, rh: h, fullW: w, fullH: h, gw: gw, gh: gh,
                     coverage: coverage, presenter: false, face: nil, xLo: 10, xHi: w - 11, yLo: 10, yHi: h - 11, noiseRMS: noise)
            }
        }
    }

    private mutating func scan(lum L: UnsafeBufferPointer<Float>, rx0: Int, ry0: Int, rw: Int, rh: Int, fullW w: Int, fullH h: Int,
                               gw: Int = GW, gh: Int = GH,
                               coverage: [Float], presenter: Bool, face: CGRect?,
                               xLo: Int, xHi: Int, yLo: Int, yHi: Int, noiseRMS: Float = 0) {
        let stridePixels = presenter ? 2 : 3
        let remX = (xLo - 10) % stridePixels
        let startX = xLo <= 10 ? 10 : (remX == 0 ? xLo : xLo + stridePixels - remX)
        let remY = (yLo - 10) % stridePixels
        let startY = yLo <= 10 ? 10 : (remY == 0 ? yLo : yLo + stridePixels - remY)
        // On noisy low-light frames, average 5 pixels perpendicular to the scan direction
        // (cuts noise RMS by sqrt(5) with zero blur across vertical/horizontal edges,
        // preventing noise spikes from inflating peak gradient and making soft low-light
        // faces look falsely sharp) and relax shoulder/variation thresholds proportionally.
        let denoise = noiseRMS > 1.5
        let shoulderPad: Float = denoise ? min(10, 2.2 * (noiseRMS - 1.0)) : 0
        let variationPad: Float = denoise ? min(45, 6.0 * noiseRMS) : 0
        let gridW = gw > 0 ? gw : 64, gridH = gh > 0 ? gh : 36
        coverage.withUnsafeBufferPointer { cov in
            for y in stride(from: startY, through: yHi, by: stridePixels) {
                let my = y * gridH / h
                guard my > 0, my + 1 < gridH else { continue }
                let rowCell = my * gridW
                let localRow = (y - ry0) * rw - rx0
                let ny = 1 - CGFloat(y) / CGFloat(h)
                if presenter, let face, ny < face.minY || ny >= face.maxY { continue }
                for x in stride(from: startX, through: xHi, by: stridePixels) {
                    let mx = x * gridW / w
                    guard mx > 0, mx + 1 < gridW else { continue }
                    let cell = rowCell + mx
                    let mid = cov[4 * cell], left = cov[4 * (cell - 1)], right = cov[4 * (cell + 1)]
                    let up = cov[4 * (cell - gridW)], down = cov[4 * (cell + gridW)]
                    let inside = min(mid, left, right, up, down) > 0.97
                    guard inside == presenter else { continue }
                    if !inside && max(mid, left, right, up, down) > 0.025 { continue }
                    if inside, let face, !face.contains(CGPoint(x: CGFloat(x) / CGFloat(w), y: ny)) { continue }
                    let i = localRow + x
                    var step = 1
                    for _ in 0..<2 {
                        let perp = step == 1 ? rw : 1
                        @inline(__always) func sample(_ k: Int) -> Float {
                            let idx = i + k * step
                            if !denoise { return L[idx] }
                            return (L[idx - 2 * perp] + L[idx - perp] + L[idx] + L[idx + perp] + L[idx + 2 * perp]) * 0.2
                        }
                        let a = sample(-7), b = sample(-6), c = sample(-5)
                        let d = sample(5), e = sample(6), f = sample(7)
                        let contrast = abs((a + b + c - d - e - f) / 3)
                        let shoulderLimit = max(Float(6), min(Float(12), 0.12 * contrast)) + shoulderPad
                        if contrast >= 24, contrast < 150,
                           max(a, b, c) - min(a, b, c) < shoulderLimit,
                           max(d, e, f) - min(d, e, f) < shoulderLimit {
                            var peak: Float = 0, variation: Float = 0
                            var prev = sample(-7)
                            for j in -6...7 {
                                let cur = sample(j)
                                let change = abs(cur - prev)
                                peak = max(peak, change); variation += change
                                prev = cur
                            }
                            if peak > 0, variation < max(1.45 * contrast, contrast + 12) + variationPad {
                                let band = contrast < 40 ? 0 : contrast < 65 ? 1 : contrast < 100 ? 2 : 3
                                widths[band].append(contrast / peak)
                            }
                        }
                        step = rw
                    }
                }
            }
        }
    }

    // Both sides use the same lower decile for each contrast band. Soft skin
    // and gradual shading cannot turn the median into a lens measurement.
    static func resolvedWidth(_ widths: [Float]) -> Double {
        Double(widths.sorted()[widths.count / 10])
    }

    /// Skin has no hard edge, so a bare face reads wide however sharp the lens is. The real room behind the person is
    /// seen through the same lens: the sharper of the two readings is the most this camera is known to resolve.
    static func sharper(_ a: (camera: Double, room: Double)?, _ b: (camera: Double, room: Double)?) -> (camera: Double, room: Double)? {
        guard let a else { return b }
        guard let b else { return a }
        return a.camera <= b.camera ? a : b
    }

    /// Detect genuine shallow depth of field where the real background behind
    /// the presenter is markedly softer than the presenter's own resolved edges.
    static func isShallowBackground(onPerson: (camera: Double, room: Double)?,
                                    behind: (camera: Double, room: Double)?, pixelScale: Double = 1) -> Bool {
        guard let onPerson, let behind else { return false }
        return isResolvedPresenter(onPerson.camera, pixelScale: pixelScale)
            && behind.camera > max(onPerson.camera + 1.2 * pixelScale, onPerson.camera * 1.45)
    }

    /// The resolved-edge threshold is calibrated on a 1280x720 frame.
    static func isResolvedPresenter(_ width: Double, pixelScale: Double) -> Bool {
        width < 3.2 * pixelScale
    }

    /// Compare presenter and background edge widths to select the focus reading.
    static func cameraResolution(onPerson: (camera: Double, room: Double)?,
                                 behind: (camera: Double, room: Double)?,
                                 pixelScale: Double = 1) -> (camera: Double, room: Double)? {
        if isShallowBackground(onPerson: onPerson, behind: behind, pixelScale: pixelScale) {
            return behind
        }
        return sharper(onPerson, behind)
    }

    func match(_ plate: Self) -> (camera: Double, room: Double)? {
        var weight = 0, camera = 0.0, rendered = 0.0
        for i in widths.indices {
            let a = widths[i], b = plate.widths[i]
            let count = min(a.count,b.count)
            guard count >= 16 else { continue }
            weight += count
            camera += Self.resolvedWidth(a)*Double(count)
            rendered += Self.resolvedWidth(b)*Double(count)
        }
        if weight >= 24 { return (camera/Double(weight),rendered/Double(weight)) }
        return nil
    }
}

/// Measures live 3x3 Sobel gradient sharpness on the eroded presenter and face/head
/// regions against the rendered room across candidate Gaussian blur sigmas, computing
/// the minimum room blur so the virtual room never renders sharper than the person.
struct PersonSharpnessCeiling {
    /// Target room/head Sobel ratio sitting inside the natural photographic band
    /// (0.5 to 0.8), leaving generous margin below 1.0 across blinks and motion.
    static let targetRatio = 0.64
    /// Upper bound on room blur from the sharpness ceiling.
    static let maxCeilingBlur = 8.5

    struct PersonReading {
        let fullMean: Double
        let headMean: Double?
        let fullRMS: Double
        let headRMS: Double?
        let referenceMean: Double
        let referenceRMS: Double
    }

    struct RoomPoint {
        let blur: Double
        let mean: Double
        let rms: Double
    }

    struct RoomProfile {
        let points: [RoomPoint]

        /// Returns the smallest Gaussian blur sigma >= baselineFloor such that
        /// the rendered room's Sobel energy stays at or below targetRatio * person.
        /// Returns 0 when the room at baselineFloor is already softer than the target.
        func requiredBlur(for person: PersonReading,
                          baselineFloor: Double,
                          addedGrainRMS: Double = 0,
                          targetRatio: Double = PersonSharpnessCeiling.targetRatio) -> Double {
            guard !points.isEmpty, person.referenceMean > 1e-5 else { return 0 }
            let targetMean = targetRatio * person.referenceMean
            // Post-blur CMOS grain adds white-noise Sobel energy in quadrature.
            let grainSobel = max(0, addedGrainRMS) * 0.543
            func effectiveMean(_ p: RoomPoint) -> Double {
                grainSobel > 0 ? hypot(p.mean, grainSobel) : p.mean
            }
            let sorted = points.sorted { $0.blur < $1.blur }
            guard let first = sorted.first else { return 0 }
            if effectiveMean(first) <= targetMean { return 0 }

            var prev = first
            var prevMean = effectiveMean(first)
            for next in sorted.dropFirst() {
                let nextMean = effectiveMean(next)
                if nextMean <= targetMean {
                    let hi = log(max(prevMean, 1e-6))
                    let lo = log(max(nextMean, 1e-6))
                    let tgt = log(max(targetMean, 1e-6))
                    let denom = max(1e-9, hi - lo)
                    let frac = min(1.0, max(0.0, (hi - tgt) / denom))
                    let sigma = prev.blur + frac * (next.blur - prev.blur)
                    return min(PersonSharpnessCeiling.maxCeilingBlur, max(baselineFloor, sigma))
                }
                prev = next
                prevMean = nextMean
            }
            if sorted.count >= 2 {
                let a = sorted[sorted.count - 2], b = sorted[sorted.count - 1]
                let ma = effectiveMean(a), mb = effectiveMean(b)
                if ma > mb + 1e-5, mb > targetMean {
                    let slope = (log(ma) - log(mb)) / max(1e-6, b.blur - a.blur)
                    let extra = (log(mb) - log(max(targetMean, 1e-6))) / max(0.05, slope)
                    return min(PersonSharpnessCeiling.maxCeilingBlur, max(b.blur, b.blur + extra))
                }
            }
            return min(PersonSharpnessCeiling.maxCeilingBlur, prev.blur)
        }
    }

    /// Standard 5-point blur ladder used to profile a room plate once per room/state.
    static func ladderSigmas(floor: Double) -> [Double] {
        let s0 = max(0.45, floor)
        return [s0, max(s0 + 0.7, 1.4), max(s0 + 1.8, 2.6), max(s0 + 3.4, 4.2), max(s0 + 5.5, 6.4)]
    }

    /// Measure 3x3 Sobel mean and RMS on the eroded face/head region ONLY (never on clothes)
    /// using an sRGB luminance buffer [0..255] and the 64x36 coverage grid.
    /// Full-silhouette Sobel is still recorded for diagnostics and only used as a last-resort
    /// fallback if the head region has too few pixels.
    static func measurePerson(luma: [Float], width: Int, height: Int,
                              coverage: [Float], gridWidth: Int, gridHeight: Int,
                              faceBox: CGRect?, noiseRMS: Double = 0) -> PersonReading? {
        guard width >= 64, height >= 64, luma.count == width * height,
              gridWidth > 2, gridHeight > 2, coverage.count >= 4 * gridWidth * gridHeight else { return nil }
        // Find eroded presenter vertical span in grid cells so we always know the upper-head
        // band (top 42% of the eroded silhouette), both as a safe fallback when faceBox == nil
        // and to prevent close-up collar/beard boxes from inflating face sharpness.
        var minPersonGridY = gridHeight
        var maxPersonGridY = -1
        coverage.withUnsafeBufferPointer { cov in
            for my in 1..<(gridHeight - 1) {
                let rowCell = my * gridWidth
                for mx in 1..<(gridWidth - 1) {
                    let cell = rowCell + mx
                    if cov[4 * cell] <= 0.97 { continue }
                    let left = cov[4 * (cell - 1)], right = cov[4 * (cell + 1)]
                    let up = cov[4 * (cell - gridWidth)], down = cov[4 * (cell + gridWidth)]
                    if min(left, min(right, min(up, down))) > 0.97 {
                        if my < minPersonGridY { minPersonGridY = my }
                        if my > maxPersonGridY { maxPersonGridY = my }
                    }
                }
            }
        }
        let upperHeadMaxY: Int?
        if maxPersonGridY >= minPersonGridY {
            let topPx = Double(minPersonGridY) * Double(height) / Double(gridHeight)
            let botPx = Double(maxPersonGridY + 1) * Double(height) / Double(gridHeight)
            upperHeadMaxY = Int(topPx + 0.42 * max(1.0, botPx - topPx))
        } else {
            upperHeadMaxY = nil
        }

        // Trim Vision's loose square faceBox above the neck/collar (+18% from bottom)
        // and extend upward (+65%) to include the full forehead and crown, never clothes.
        let faceCrownRect: CGRect? = faceBox.map { box in
            CGRect(x: box.minX - 0.25 * box.width,
                   y: box.minY + 0.18 * box.height,
                   width: 1.50 * box.width,
                   height: 1.47 * box.height)
        }
        var fullSum = 0.0, fullSq = 0.0, fullCount = 0
        var faceSum = 0.0, faceSq = 0.0, faceCount = 0
        var upperSum = 0.0, upperSq = 0.0, upperCount = 0
        let stridePx = 2
        luma.withUnsafeBufferPointer { L in
            coverage.withUnsafeBufferPointer { cov in
                for y in stride(from: 2, to: height - 2, by: stridePx) {
                    let my = y * gridHeight / height
                    guard my > 0, my + 1 < gridHeight else { continue }
                    let rowCell = my * gridWidth
                    let row = y * width
                    let ny = 1.0 - CGFloat(y) / CGFloat(height)
                    let inFaceY = faceCrownRect.map { ny >= $0.minY && ny <= $0.maxY } ?? false
                    let inUpperY = upperHeadMaxY.map { y <= $0 } ?? false
                    for x in stride(from: 2, to: width - 2, by: stridePx) {
                        let mx = x * gridWidth / width
                        guard mx > 0, mx + 1 < gridWidth else { continue }
                        let cell = rowCell + mx
                        let mid = cov[4 * cell]
                        if mid <= 0.97 { continue }
                        let left = cov[4 * (cell - 1)], right = cov[4 * (cell + 1)]
                        let up = cov[4 * (cell - gridWidth)], down = cov[4 * (cell + gridWidth)]
                        if min(left, min(right, min(up, down))) <= 0.97 { continue }
                        let i = row + x
                        let gx = (-L[i - width - 1] + L[i - width + 1]
                                  - 2 * L[i - 1] + 2 * L[i + 1]
                                  - L[i + width - 1] + L[i + width + 1]) * 0.125
                        let gy = (-L[i - width - 1] - 2 * L[i - width] - L[i - width + 1]
                                  + L[i + width - 1] + 2 * L[i + width] + L[i + width + 1]) * 0.125
                        let mag = Double(hypot(gx, gy))
                        fullSum += mag
                        fullSq += mag * mag
                        fullCount += 1
                        if inFaceY, let fr = faceCrownRect {
                            let nx = CGFloat(x) / CGFloat(width)
                            if nx >= fr.minX && nx <= fr.maxX {
                                faceSum += mag
                                faceSq += mag * mag
                                faceCount += 1
                            }
                        }
                        if inUpperY {
                            upperSum += mag
                            upperSq += mag * mag
                            upperCount += 1
                        }
                    }
                }
            }
        }
        guard fullCount >= 120 else { return nil }
        let noise = noiseRMS.isFinite ? max(0, noiseRMS) : 0
        let noiseMeanSq = (0.543 * noise) * (0.543 * noise)
        let noiseRMSSq = (0.6124 * noise) * (0.6124 * noise)
        func cleanMean(_ raw: Double) -> Double { sqrt(max(0, raw * raw - noiseMeanSq)) }
        func cleanRMS(_ raw: Double) -> Double { sqrt(max(0, raw * raw - noiseRMSSq)) }

        let fullMean = cleanMean(fullSum / Double(fullCount))
        let fullRMS = cleanRMS(sqrt(fullSq / Double(fullCount)))
        let faceMean = faceCount >= 60 ? cleanMean(faceSum / Double(faceCount)) : nil
        let faceRMS = faceCount >= 60 ? cleanRMS(sqrt(faceSq / Double(faceCount))) : nil
        let upperMean = upperCount >= 60 ? cleanMean(upperSum / Double(upperCount)) : nil
        let upperRMS = upperCount >= 60 ? cleanRMS(sqrt(upperSq / Double(upperCount))) : nil

        // Reference sharpness is driven strictly by the face/head region, NEVER by clothing:
        // taking the softer of face-crown and upper-head protects against both close-up lower-face
        // beard/collar inflation and wide-shot shoulder bleed, while falling back cleanly to
        // upper-head when no face rectangle is detected.
        let headMean: Double?
        let headRMS: Double?
        switch (faceMean, upperMean) {
        case let (fm?, um?):
            headMean = min(fm, um)
        case let (fm?, nil):
            headMean = fm
        case let (nil, um?):
            headMean = um
        case (nil, nil):
            headMean = nil
        }
        switch (faceRMS, upperRMS) {
        case let (fr?, ur?):
            headRMS = min(fr, ur)
        case let (fr?, nil):
            headRMS = fr
        case let (nil, ur?):
            headRMS = ur
        case (nil, nil):
            headRMS = nil
        }

        // Reference sharpness combines the strict face/head measurement with full-silhouette
        // Sobel via min(fullMean, headMean): textured clothing (ribbed sweaters, stripes) can
        // NEVER raise the sharpness ceiling above the true face/head, while smooth solid clothing
        // still keeps both room/head <= 1.0 and room/person <= 1.0 across dim and bright webcams.
        let refMean = (headMean.flatMap { $0 > 1e-4 ? min(fullMean, $0) : nil }) ?? fullMean
        let refRMS = (headRMS.flatMap { $0 > 1e-4 ? min(fullRMS, $0) : nil }) ?? fullRMS
        return PersonReading(fullMean: fullMean, headMean: headMean, fullRMS: fullRMS, headRMS: headRMS,
                             referenceMean: refMean, referenceRMS: refRMS)
    }

    /// Measure 3x3 Sobel mean and RMS inside the eroded rendered room background.
    static func measureRoom(luma: [Float], width: Int, height: Int,
                            coverage: [Float], gridWidth: Int, gridHeight: Int) -> (mean: Double, rms: Double)? {
        guard width >= 64, height >= 64, luma.count == width * height,
              gridWidth > 2, gridHeight > 2, coverage.count >= 4 * gridWidth * gridHeight else { return nil }
        var sum = 0.0, sq = 0.0, count = 0
        let stridePx = 2
        luma.withUnsafeBufferPointer { L in
            coverage.withUnsafeBufferPointer { cov in
                for y in stride(from: 2, to: height - 2, by: stridePx) {
                    let my = y * gridHeight / height
                    guard my > 0, my + 1 < gridHeight else { continue }
                    let rowCell = my * gridWidth
                    let row = y * width
                    for x in stride(from: 2, to: width - 2, by: stridePx) {
                        let mx = x * gridWidth / width
                        guard mx > 0, mx + 1 < gridWidth else { continue }
                        let cell = rowCell + mx
                        let mid = cov[4 * cell]
                        if mid > 0.025 { continue }
                        let left = cov[4 * (cell - 1)], right = cov[4 * (cell + 1)]
                        let up = cov[4 * (cell - gridWidth)], down = cov[4 * (cell + gridWidth)]
                        if max(left, max(right, max(up, down))) > 0.025 { continue }
                        let i = row + x
                        let gx = (-L[i - width - 1] + L[i - width + 1]
                                  - 2 * L[i - 1] + 2 * L[i + 1]
                                  - L[i + width - 1] + L[i + width + 1]) * 0.125
                        let gy = (-L[i - width - 1] - 2 * L[i - width] - L[i - width + 1]
                                  + L[i + width - 1] + 2 * L[i + width] + L[i + width + 1]) * 0.125
                        let mag = Double(hypot(gx, gy))
                        sum += mag
                        sq += mag * mag
                        count += 1
                    }
                }
            }
        }
        guard count >= 120 else { return nil }
        return (sum / Double(count), sqrt(sq / Double(count)))
    }

    struct Tracker {
        private var personHistory: [PersonReading] = []
        private var targetHistory: [Double] = []
        private(set) var applied: Double?
        private(set) var goal: Double?
        private(set) var lastPersonMean: Double?
        private(set) var lastHeadMean: Double?
        private var age = 0.0

        var hasReading: Bool { applied != nil }
        var isActive: Bool { (applied ?? 0) > 0 }

        mutating func reset() {
            self = Tracker()
        }

        mutating func keepPersonHistoryForRoomSwitch() {
            targetHistory.removeAll()
            goal = nil
            applied = nil
        }

        mutating func observe(person: PersonReading,
                              profile: RoomProfile,
                              baselineFloor: Double,
                              dofFloor: Double,
                              cameraResolutionSigma: Double,
                              lowLightSigma: Double,
                              addedGrainRMS: Double,
                              roomChanged: Bool = false) {
            lastPersonMean = person.fullMean
            lastHeadMean = person.headMean
            personHistory.append(person)
            if personHistory.count > 11 { personHistory.removeFirst() }

            func combine(_ reading: PersonReading) -> Double {
                let rawTotal = profile.requiredBlur(for: reading, baselineFloor: baselineFloor, addedGrainRMS: addedGrainRMS)
                guard rawTotal > dofFloor else { return 0 }
                let extra = sqrt(max(0, rawTotal * rawTotal - dofFloor * dofFloor))
                return CameraLensFit.combineBlur(dofFloor: dofFloor,
                                                 cameraResolutionSigma: cameraResolutionSigma,
                                                 lowLightSigma: lowLightSigma,
                                                 measuredBlur: extra,
                                                 measuredIncludesWallDoF: false)
            }

            let combined = combine(person)
            targetHistory.append(combined)
            if targetHistory.count > 11 { targetHistory.removeFirst() }

            if applied == nil || roomChanged {
                let initial: Double
                if roomChanged, personHistory.count >= 3 {
                    let sortedRefs = personHistory.map(\.referenceMean).sorted()
                    let ref = sortedRefs[sortedRefs.count / 2]
                    let synth = PersonReading(fullMean: ref, headMean: nil, fullRMS: person.fullRMS, headRMS: nil,
                                              referenceMean: ref, referenceRMS: person.referenceRMS)
                    initial = combine(synth)
                } else {
                    initial = combined
                }
                goal = initial
                applied = initial
                return
            }

            let sorted = targetHistory.sorted()
            let idx = min(sorted.count - 1, (sorted.count * 3) / 5)
            let desired = sorted[idx]
            if let currentGoal = goal, abs(desired - currentGoal) < 0.12 { return }
            goal = desired
        }

        mutating func advance(seconds: Double) {
            let dt = min(0.15, max(0, seconds))
            age += dt
            guard let goal, let current = applied else { return }
            let acquiring = age < 1.5
            let increasing = goal > current
            let tau = acquiring ? 0.25 : (increasing ? 0.65 : 1.35)
            let rate = acquiring ? 1.8 : (increasing ? 0.85 : 0.35)
            let rawStep = (goal - current) * -expm1(-dt / tau)
            let bounded = min(rate * dt, max(-rate * dt, rawStep))
            let next = current + bounded
            applied = abs(next - goal) <= 0.005 ? goal : next
        }
    }
}
