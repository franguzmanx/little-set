// Measure noise power from independent, settled exposures at one reported camera
// gain. Generate native-pixel grain; never put captured scene texture in the room.
import CoreImage
import simd

struct CameraGrain {
    #if LS_PREVIEW_26
    static let tracksTexture = true
    static let robustShadows = true
    private static let shadowTrial: String? = "paired"
    static let smoothShadows = true
    private static let colorTrial: String? = "common"
    static let accountForRounding = true
    static let traceTexture = false
    #else
    private static let experiment = CommandLine.arguments.contains("--headless")
        ? ProcessInfo.processInfo.environment["LS_TEST_SERIE24_TEXTURE"] : nil
    static let tracksTexture = experiment == "follow" || experiment == "both"
    static let robustShadows = experiment == "shadow" || experiment == "both"
    private static let shadowTrial = robustShadows ? ProcessInfo.processInfo.environment["LS_TEST_SERIE25_SHADOW"] : nil
    static let smoothShadows = shadowTrial == "floor" || shadowTrial == "paired"
    private static let colorTrial = shadowTrial == "paired" ? ProcessInfo.processInfo.environment["LS_TEST_SERIE26_COLOR"] : nil
    static let accountForRounding = robustShadows && ProcessInfo.processInfo.environment["LS_TEST_SERIE24_ROUNDING"] == "1"
    static let traceTexture = experiment != nil && ProcessInfo.processInfo.environment["LS_TRACE_SERIE24"] == "1"
    #endif
    private var texture = TextureChange()

    struct TextureChange {
        private var brightReference: Float?
        private var previous = SIMD2<Float>(repeating: 1)
        private var target = SIMD2<Float>(repeating: 1)
        private var age = 0.0
        private(set) var scale = SIMD2<Float>(repeating: 1)
        private var shadowReference: Float?
        private var shadowPrevious: Float = 1
        private var shadowTarget: Float = 1
        private var shadowAge = 0.0
        private(set) var shadowScale: Float = 1

        mutating func observe(_ sample: SIMD2<Float>, atlas: SIMD3<Float>) {
            guard sample.min() > 0, min(atlas.y, atlas.z) > 0 else { return }
            age = 0
            // Compare the bright band to its own settled wall sample. The
            // atlas also includes highlights beyond the meter's upper limit.
            let established = brightReference != nil
            let reference = brightReference ?? min(atlas.z, sample.y)
            brightReference = reference
            let ratio = SIMD2(sample.x / atlas.y, sample.y / reference)
            // Smaller rises require two frames. Both tones must jump together
            // from a known quiet exposure for an immediate response.
            let abruptRise = established && previous.max() <= 1.1 && ratio.min() > 1.25
            let rise = abruptRise ? ratio.min() : min(ratio.min(), previous.min())
            let mid = max(ratio.x, previous.x)
            target.x = mid < 0.9 ? max(0.75, mid) : 1
            target.y = 1
            if rise > 1.15 {
                target.x = min(1.6, rise)
                target.y = min(1.6, abruptRise ? ratio.y : min(ratio.y, previous.y))
            } else if scale.y > 1.15 && ratio.max() <= 1.1 {
                // Both bands returned to baseline together. Do not carry a
                // fraction of the bright exposure into the first quiet frame.
                target.x = min(1, max(0.75, ratio.x))
                scale = target
            }
            previous = ratio
        }

        mutating func observeShadow(_ sample: Float, atlas: SIMD3<Float>, exposureRamp: Bool = false) {
            guard sample > 0, atlas.x > 0 else { return }
            shadowAge = 0
            let established: Bool
            let reference: Float
            if let existing = shadowReference {
                established = true
                reference = existing
            } else if !exposureRamp {
                established = false
                reference = sample
                shadowReference = sample
            } else {
                established = true
                reference = atlas.x
            }
            let ratio = sample / reference
            let abruptRise = established && shadowPrevious <= 1.1 && ratio > 1.25
            let rise = abruptRise ? ratio : min(ratio, shadowPrevious)
            let threshold: Float = exposureRamp ? 1.05 : 1.12
            let release: Float = exposureRamp ? 1.04 : 1.10
            if rise > threshold {
                shadowTarget = min(1.6, rise)
            } else if shadowScale > threshold && ratio <= release {
                shadowTarget = 1
                shadowScale = 1
            } else {
                shadowTarget = 1
            }
            shadowPrevious = ratio
        }

        mutating func prepareRecalibration() {
            brightReference = nil
            previous = SIMD2(repeating: 1)
            target = SIMD2(repeating: 1)
            age = 0
            scale = SIMD2(repeating: 1)
        }

        mutating func atlasDidUpdate() {
            shadowReference = nil
        }

        mutating func advance(seconds: Double) {
            age += seconds
            if age > 0.4 {
                target = SIMD2(repeating: 1)
                previous = target
                brightReference = nil
            }
            // Release the temporary boost with the exposure that ends it.
            // Ordinary fluctuations in flat patches still average over time.
            let transitioning = abs(target.y - scale.y) > 0.2
            let tau = transitioning ? 0.016 : 0.10
            scale += (target - scale) * Float(-expm1(-seconds / tau))

            shadowAge += seconds
            if shadowAge > 0.4 {
                shadowTarget = 1
                shadowPrevious = 1
                shadowReference = nil
            }
            let shadowTransitioning = abs(shadowTarget - shadowScale) > 0.05
            let shadowTau = shadowTransitioning ? 0.025 : 0.08
            shadowScale += (shadowTarget - shadowScale) * Float(-expm1(-seconds / shadowTau))
        }
    }

    mutating func observeBackground(_ sample: SIMD2<Float>) {
        guard calibrated, !confirmOnStable else { return }
        texture.observe(sample, atlas: previousBands + blendStep * (measuredBands - previousBands))
    }

    mutating func observeBackgroundShadow(_ sample: Float, exposureRamp: Bool = false) {
        guard hasCalibration, (!confirmOnStable || exposureRamp) else { return }
        texture.observeShadow(sample, atlas: previousBands + blendStep * (measuredBands - previousBands),
                              exposureRamp: exposureRamp)
    }

    private var outputScales: SIMD4<Float> {
        var result = bandScales
        result.x *= texture.shadowScale
        result.y *= texture.scale.x
        result.z *= texture.scale.y
        return result
    }

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
    private static let side = 128
    private static let sampleBounds = CGRect(x: 0, y: 0, width: 640, height: 360)
    // One native 8x8 patch centred on each of the 80x45 matte cells.
    // Scale the spacing, never the pixels used to estimate sensor noise.
    private static let sampleKernel = CIWarpKernel(source: """
    kernel vec2 patches(vec2 pitch, vec2 origin) {
        vec2 p = destCoord();
        vec2 center = floor((floor(p / 8.0) + 0.5) * pitch);
        return origin + center + mod(p, 8.0) - 4.0;
    }
    """)
    private static let quiet = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, colorSpace: linear)!)
        .cropped(to: CGRect(x: 0, y: 0, width: side, height: side * 3))
    struct Atlas {
        let old, current: CIImage
        let phase: SIMD2<Float>
        let blend, vignette: Float
        let deepScales: SIMD2<Float>
        var amplitudeScale: Float = 1
        var bandScales = SIMD4<Float>(repeating: 1)
        var shoulderEnd: Float = 232
    }
    private(set) var atlas: Atlas?
    var amplitudeScale: Float = 1
    private var bandScales = SIMD4<Float>(repeating: 1)
    var appliedRMS: Float { rms * amplitudeScale }
    var needsFirstPair: Bool { !hasCalibration }
    private var oldRMS: Float = 0, targetRMS: Float = 0
    private var quietestBand: Float = 0
    private var previousBands = SIMD3<Float>.zero
    private var measuredBands = SIMD3<Float>.zero
    private var previousSupportedBands = SIMD3<Double>(repeating: -1)
    private var supportedBands = SIMD3<Double>(repeating: -1)
    private var previousShoulder: Float = 232, targetShoulder: Float = 232
    private var shoulderEnd: Float { previousShoulder + (targetShoulder - previousShoulder) * blendStep }
    private var oldHighlights: Float = 0, targetHighlights: Float = 0
    var sensorBands: SIMD3<Double>? {
        guard hasCalibration, calibrated, !confirmOnStable else { return nil }
        return SIMD3<Double>(previousBands + blendStep * (measuredBands - previousBands))
    }
    private var currentSupportedBands: SIMD3<Double> {
        var result = SIMD3<Double>(repeating: -1)
        let t = Double(blendStep)
        for band in 0..<3 {
            let a = previousSupportedBands[band], b = supportedBands[band]
            if a >= 0 && b >= 0 {
                result[band] = a + t * (b - a)
            } else if b >= 0 {
                result[band] = b
            } else if a >= 0 && t < 1 {
                result[band] = a
            }
        }
        return result
    }
    var measuredSensorBands: SIMD3<Double>? {
        guard hasCalibration else { return nil }
        let bands = currentSupportedBands
        return (bands.x >= 0 || bands.y >= 0 || bands.z >= 0) ? bands : nil
    }

    // Bracket the camera residual even when the room exposes mostly the
    // quietest band. Do not invert signals below one quantization noise RMS.
    var referencePeak: Double {
        let quantization = 1/sqrt(12.0)
        let quiet = max(quantization, Double(quietestBand))
        let highPassGain = 0.872 // RMS gain of identity minus a unit-sigma Gaussian.
        return max(2, 2*Double(rms)*Double(rms)/(quiet*highPassGain))
    }
    private var oldChroma = SIMD2<Float>.zero, targetChroma = SIMD2<Float>.zero
    var rms: Float { oldRMS + (targetRMS - oldRMS) * blendStep }
    var chromaRMS: SIMD2<Float> { oldChroma + (targetChroma - oldChroma) * blendStep }
    var source: String { hasCalibration ? "settled-flat-pairs" : "neutral" }

    private struct Sample { let rgb: [UInt8]; let coverage: [UInt8] }
    private struct Estimate {
        let shadowCorrelation: Float
        let luma: SIMD4<Float>
        let chroma: SIMD2<Float>
        let supported: SIMD3<Float>
        let highlights: Float?
        let highlightLevel: Float
    }
    private var previous: Sample?
    private var backgroundOnlyPair = false
    private var next = 0
    private var gain: Double?
    private var lastEstimate: Int?
    private var estimates: [Estimate] = []
    private var calibrated = false
    private var hasCalibration = false
    private var backgroundOnlyCalibration = false
    private var confirmOnStable = false
    var activeAtlasID: ObjectIdentifier? { hasCalibration ? ObjectIdentifier(current) : nil }
    var settledAtlasID: ObjectIdentifier? { blendStep == 1 ? activeAtlasID : nil }
    private var current = quiet
    private var previousAtlas = quiet
    private var deepScale: Float = 0
    private var previousDeepScale: Float = 0
    private var blendStep: Float = 1
    private var lastPhase = CIVector(x: 0, y: 0)

    static func deepNoiseScale(measured: [Float], atlasRMS: Float) -> Float {
        guard measured.count >= 12, atlasRMS > 0 else { return 0 }
        return min(1, median(measured) / atlasRMS)
    }

    // A large temporal residual does not make a textured surface flat.
    // Scale the range cap with measured temporal noise up to 24 codes so dim
    // low-light webcams calibrate while textured walls (range >= 24) are rejected.
    static func flat(range: Float, temporalRMS: Float) -> Bool {
        let cap = min(Float(24), max(Float(12), 5.5 * temporalRMS + 3))
        return range < cap && temporalRMS.isFinite && temporalRMS >= 0 && temporalRMS <= range / sqrt(2)
    }

    // Unit-sigma Gaussian truncated at two pixels. The gain converts its
    // spatial residual to the equivalent white noise RMS used by the atlas.
    private static let patchGaussian = SIMD3<Float>(0.40261995, 0.24420135, 0.054488685)
    private static let patchWhiteGain: Float = {
        let w = patchGaussian, sumSquares = w.x*w.x + 2*(w.y*w.y + w.z*w.z)
        return sqrt(1 - 2*w.x*w.x + sumSquares*sumSquares)
    }()

    static func patchNoise(_ luma: [Float], scratch: inout [SIMD4<Float>], provisional: Bool = false) -> Float? {
        let w = patchGaussian
        for y in 0..<8 {
            let i = y*8
            let a = luma[i], b = luma[i+1], c = luma[i+2], d = luma[i+3]
            let e = luma[i+4], f = luma[i+5], g = luma[i+6], h = luma[i+7]
            scratch[y] = w.x * SIMD4(c,d,e,f) + w.y * SIMD4(b+d,c+e,d+f,e+g) + w.z * SIMD4(a+e,b+f,c+g,d+h)
        }
        var sum = SIMD4<Float>.zero, power = SIMD4<Float>.zero
        var low = Float.infinity, high = -Float.infinity
        for y in 2..<6 {
            let smooth = w.x*scratch[y] + w.y*(scratch[y-1] + scratch[y+1]) + w.z*(scratch[y-2] + scratch[y+2])
            let i = y*8 + 2
            let residual = SIMD4(luma[i],luma[i+1],luma[i+2],luma[i+3]) - smooth
            low = min(low, smooth.min()); high = max(high, smooth.max())
            sum += residual
            power += residual*residual
        }
        // The four-pixel core of an unsettled pair needs a stricter gradient
        // limit, about one display code at the same slope as six per 24 px.
        let mean = sum.sum()/16
        let spatial = sqrt(max(0, power.sum()/16 - mean*mean))
        let flatness: Float = provisional ? 1 : 2
        guard high - low <= flatness*max(1, spatial) else { return nil }
        return spatial / patchWhiteGain
    }

    /// Fill unmeasured midtone/highlight bands from neighbouring measured bands
    /// so a room lacking flat patches at one brightness does not drop to zero grain.
    /// Deep shadows (w, <= 16/255) remain conservative and stay 0 when unmeasured.
    /// Zero is a valid reading on a denoised surface. Only nil means missing.
    static func fillMissingBands(_ bands: [Float?]) -> SIMD4<Float> {
        let low = bands[0] ?? bands[1] ?? bands[2] ?? 0
        let high = bands[2] ?? bands[1] ?? low
        return SIMD4(low, bands[1] ?? (low + high) / 2, high, bands[3] ?? 0)
    }

    /// Box-Muller Gaussian unit-RMS noise (matches real CMOS sensor distribution
    /// instead of flat-topped uniform noise).
    private static func unitNoise(count: Int, random: inout SeededGenerator) -> [Float] {
        var samples = [Float]()
        samples.reserveCapacity(count)
        while samples.count < count {
            let u1 = max(Float(1e-6), Float(random.next() >> 40) / 16_777_216)
            let u2 = Float(random.next() >> 40) / 16_777_216
            let r = sqrt(-2 * log(u1))
            let theta = 2 * Float.pi * u2
            samples.append(min(4, max(-4, r * cos(theta))))
            if samples.count < count {
                samples.append(min(4, max(-4, r * sin(theta))))
            }
        }
        let n = Float(samples.count), mean = samples.reduce(0, +) / n
        let power = sqrt(samples.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / n)
        guard power > 0 else { return [Float](repeating: 0, count: count) }
        return samples.map { ($0 - mean) / power }
    }

    // The same independent unit patterns serve every fitted amplitude and frame.
    // Only their phase changes as the camera runs.
    private static let patterns: [(y:[Float], cr:[Float], cb:[Float])] = {
        var seed = SeededGenerator(0x38d175)
        let n = side * side
        return (0..<3).map { _ in
            (unitNoise(count:n, random:&seed), unitNoise(count:n, random:&seed), unitNoise(count:n, random:&seed))
        }
    }()

    private static func noise(_ amplitudes: SIMD4<Float>, chroma: SIMD2<Float>, shadowCorrelation: Float) -> CIImage {
        // A fixed, unit-RMS pattern. Independent phases vary per output frame.
        let count = side * side
        let peakLuma = max(amplitudes.x, max(amplitudes.y, amplitudes.z))
        var values = [SIMD4<Float>]()
        values.reserveCapacity(3 * count)
        for band in [2, 1, 0] {
            let amp = amplitudes[band]
            let (yNoise, crNoise, cbNoise) = patterns[2-band]
            let bandChroma = peakLuma > 0 ? chroma * (amp / peakLuma) : chroma
            let crAmp = bandChroma.x
            let cbAmp = bandChroma.y
            // Both color differences contain the same green sample. Mix
            // their unit patterns symmetrically without changing luminance.
            let rho = band == 0 ? shadowCorrelation : 0
            let common = sqrt(1 + rho)
            let difference: Float = colorTrial == "common" ? 1 : sqrt(1 - rho)
            let direct = (common + difference) / 2
            let cross = (common - difference) / 2
            for i in 0..<count {
                let y = yNoise[i] * amp
                // Zero-luminance chroma perturbation preserves exact luma RMS while
                // reproducing real CMOS sensor R/B colour noise.
                let cr = (direct * crNoise[i] + cross * cbNoise[i]) * crAmp
                let cb = (direct * cbNoise[i] + cross * crNoise[i]) * cbAmp
                let dg = -(0.2126 * cr + 0.0722 * cb)
                let dr = dg + cr
                let db = dg + cb
                values.append(SIMD4(0.5 + (y + dr) / 32,
                                    0.5 + (y + dg) / 32,
                                    0.5 + (y + db) / 32, 1))
            }
        }
        return values.withUnsafeBytes { buffer in
            CIImage(bitmapData: Data(buffer), bytesPerRow: side*16, size: CGSize(width: side, height: 3*side),
                    format: .RGBAf, colorSpace: linear)
        }
    }

    private func sample(_ frame: CIImage, _ people: CIImage, context: CIContext) -> Sample? {
        let bounds = Self.sampleBounds
        let pitch = CIVector(x: frame.extent.width / 80, y: frame.extent.height / 45)
        let origin = CIVector(x: frame.extent.minX, y: frame.extent.minY)
        guard let small = Self.sampleKernel?.apply(extent: bounds, roiCallback: { _,_ in frame.extent },
                                                   image: frame, arguments: [pitch, origin]) else { return nil }
        var rgb = [UInt8](repeating: 0, count: 640*360*4)
        context.render(small, toBitmap: &rgb, rowBytes: 640*4, bounds: bounds, format: .RGBA8, colorSpace: Self.srgb)
        let maskSize = CGRect(x:0,y:0,width:80,height:45)
        let mask = people.transformed(by: CGAffineTransform(translationX: -people.extent.minX, y: -people.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: maskSize.width / people.extent.width,
                                               y: maskSize.height / people.extent.height))
        var coverage = [UInt8](repeating:0,count:80*45)
        context.render(mask, toBitmap:&coverage, rowBytes:80, bounds:maskSize, format:.L8, colorSpace:nil)
        return Sample(rgb: rgb, coverage: coverage)
    }

    private static func reading(_ a: Sample, _ b: Sample, backgroundOnly: Bool) -> Estimate? {
        var bands = [[Float]](repeating: [], count: 4)
        var foregroundBands = bands
        var backgroundBands = bands
        var highlightPower: Float = 0, highlightLevel: Float = 0, highlightCount = 0
        var crReadings = [Float](), cbReadings = [Float]()
        var correlations = [Float]()
        var la = [Float](repeating: 0, count: 64), lb = [Float](repeating: 0, count: 64)
        var rga = [Float](repeating: 0, count: 64), rgb = [Float](repeating: 0, count: 64)
        var bga = [Float](repeating: 0, count: 64), bgb = [Float](repeating: 0, count: 64)
        var scratch = [SIMD4<Float>](repeating: .zero, count: 8)
        for row in 0..<45 {
            for col in 0..<80 {
                let cell = row*80+col
                let clear = max(a.coverage[cell], b.coverage[cell]) < 4
                let foreground = min(a.coverage[cell], b.coverage[cell]) > 250
                guard clear || (!backgroundOnly && foreground) else { continue }
                var lo: Float = 255, hi: Float = 0, level: Float = 0
                var sum: Float = 0, sum2: Float = 0, quarters = SIMD4<Float>.zero
                var rgSum: Float = 0, rgSum2: Float = 0, bgSum: Float = 0, bgSum2: Float = 0
                var crossSum: Float = 0
                for y in 0..<8 {
                    for x in 0..<8 {
                        let idx = y * 8 + x
                        let i = 4*((8*row+y)*640 + 8*col+x)
                        let ar = Float(a.rgb[i]), ag = Float(a.rgb[i+1]), ab = Float(a.rgb[i+2])
                        let br = Float(b.rgb[i]), bg = Float(b.rgb[i+1]), bb = Float(b.rgb[i+2])
                        let p = 0.2126*ar + 0.7152*ag + 0.0722*ab
                        let q = 0.2126*br + 0.7152*bg + 0.0722*bb
                        let delta = p - q
                        la[idx] = p; lb[idx] = q
                        if !backgroundOnly {
                            let dRGa = ar - ag, dRGb = br - bg, dRG = dRGa - dRGb
                            let dBGa = ab - ag, dBGb = bb - bg, dBG = dBGa - dBGb
                            rga[idx] = dRGa; rgb[idx] = dRGb
                            bga[idx] = dBGa; bgb[idx] = dBGb
                            rgSum += dRG; rgSum2 += dRG * dRG
                            bgSum += dBG; bgSum2 += dBG * dBG
                            if colorTrial != nil { crossSum += dRG * dBG }
                        }
                        lo = min(lo,p,q); hi = max(hi,p,q); level += (p+q)/128
                        sum += delta; sum2 += delta*delta
                        quarters[(y/4)*2+x/4] += delta/16
                    }
                }
                let mean = sum/64
                let rms = sqrt(max(0, sum2/64 - mean*mean)/2)
                guard level > 0, level < 245, flat(range: hi-lo, temporalRMS: rms),
                      abs(mean) <= max(0.5, rms/2),
                      simd_abs(quarters-SIMD4(repeating:mean)).max() <= max(0.75, rms) else { continue }
                let band = level <= 16 ? 3 : level < 96 ? 0 : level < 144 ? 1 : 2
                var background: Float?
                if clear, let first = patchNoise(la, scratch: &scratch, provisional: backgroundOnly),
                   let second = patchNoise(lb, scratch: &scratch, provisional: backgroundOnly) {
                    let spatial = sqrt((first*first + second*second)*0.5)
                    background = spatial
                    backgroundBands[band].append(spatial)
                    if level >= 224 {
                        // Pool equal-area residual power across short patches.
                        // The median RMS of each core misses bright codec blocks
                        // with near-zero residuals alongside noisier neighbors.
                        highlightPower += spatial*spatial
                        highlightLevel += level
                        highlightCount += 1
                    }
                }
                // The camera can retain correlated noise after temporal NR.
                // Keep the pair's motion and exposure checks, and match its spatial RMS.
                var lapY: Float = 0, lapRG: Float = 0, lapBG: Float = 0
                for y in 1..<7 where background == nil || !backgroundOnly {
                    let ro = y * 8
                    for x in 1..<7 {
                        let k = ro + x
                        if background == nil {
                            let ya = la[k] - 0.25*(la[k-1]+la[k+1]+la[k-8]+la[k+8])
                            let yb = lb[k] - 0.25*(lb[k-1]+lb[k+1]+lb[k-8]+lb[k+8])
                            lapY += ya*ya + yb*yb
                        }
                        if !backgroundOnly {
                            let ra = rga[k] - 0.25*(rga[k-1]+rga[k+1]+rga[k-8]+rga[k+8])
                            let rb = rgb[k] - 0.25*(rgb[k-1]+rgb[k+1]+rgb[k-8]+rgb[k+8])
                            lapRG += ra*ra + rb*rb
                            let ba = bga[k] - 0.25*(bga[k-1]+bga[k+1]+bga[k-8]+bga[k+8])
                            let bb = bgb[k] - 0.25*(bgb[k-1]+bgb[k+1]+bgb[k-8]+bgb[k+8])
                            lapBG += ba*ba + bb*bb
                        }
                    }
                }
                let spatialY = sqrt(lapY / (72 * 1.25))
                // Motion in a smooth gradient can raise the temporal reading
                // without any matching high-frequency sensor detail.
                let effectiveY = background ?? min(max(rms, spatialY), 2 * rms, 1.5 * spatialY)
                bands[band].append(effectiveY)
                if foreground {
                    foregroundBands[band].append(effectiveY)
                }
                if !backgroundOnly && band != 3 {
                    let rgMean = rgSum / 64, bgMean = bgSum / 64
                    let rgTemp = sqrt(max(0, rgSum2/64 - rgMean*rgMean)/2)
                    let bgTemp = sqrt(max(0, bgSum2/64 - bgMean*bgMean)/2)
                    if colorTrial != nil, band == 0, background != nil, rgTemp > 0, bgTemp > 0 {
                        correlations.append((crossSum/64 - rgMean*bgMean) / (2*rgTemp*bgTemp))
                    }
                    let rgSpatial = sqrt(lapRG / (72 * 1.25))
                    let bgSpatial = sqrt(lapBG / (72 * 1.25))
                    crReadings.append(min(min(max(rgTemp, rgSpatial), 2.0 * rgTemp), 1.25 * effectiveY))
                    cbReadings.append(min(min(max(bgTemp, bgSpatial), 2.0 * bgTemp), 1.25 * effectiveY))
                }
            }
        }
        let nonDeepCount = bands[0].count + bands[1].count + bands[2].count
        guard nonDeepCount >= 18 else { return nil }
        // At the same displayed brightness, the ISP may denoise a face and a
        // distant wall differently. Prefer independently verified background.
        var raw = [Float?](repeating: nil, count: 4)
        for band in 0..<4 {
            let minimum = band == 3 ? 12 : 8
            guard bands[band].count >= minimum else { continue }
            let field = median(bands[band])
            // Moving fabric can pass the flatness test. Bound a presenter
            // outlier by the same exposure band across the sensor.
            if backgroundBands[band].count >= minimum {
                let observed = median(backgroundBands[band])
                // The median of paired, mean-subtracted 4x4 cores has a
                // different gain from the full-field Gaussian residual.
                let pairedShadow = band == 0 && shadowTrial == "paired"
                raw[band] = pairedShadow ? observed * patchWhiteGain / 0.853 : observed
            } else if foregroundBands[band].count >= minimum {
                raw[band] = min(median(foregroundBands[band]), 1.5 * field + 0.35)
            } else {
                raw[band] = field
            }
        }
        // Busy real rooms can split flat patches across brightness bands without
        // reaching 8 in any single band. Pool verified non-deep patches as fallback.
        let supported = SIMD3(raw[0] ?? -1, raw[1] ?? -1, raw[2] ?? -1)
        if raw[0] == nil && raw[1] == nil && raw[2] == nil {
            let pooled = median(bands[0] + bands[1] + bands[2])
            for band in 0..<3 { raw[band] = pooled }
        }
        let luma = fillMissingBands(raw)
        let chroma = SIMD2(crReadings.count >= 8 ? median(crReadings) : 0,
                           cbReadings.count >= 8 ? median(cbReadings) : 0)
        let correlation = correlations.count >= 12 ? max(0, min(0.5, median(correlations))) : 0
        return Estimate(shadowCorrelation: correlation, luma: luma, chroma: chroma, supported: supported,
                        highlights: highlightCount >= 8 ? sqrt(highlightPower/Float(highlightCount)) : nil,
                        highlightLevel: highlightCount >= 8 ? highlightLevel / Float(highlightCount) : 232)
    }

    mutating func interruptPair() { previous = nil; estimates.removeAll(); lastEstimate = nil }
    /// Keep the active grain smooth while recalibrating in the background (zoom,
    /// AE jump, or room switch) so grain never flashes to 0.00.
    mutating func recalibrate(at frame: Int) {
        calibrated = false
        if hasCalibration {
            texture.prepareRecalibration()
        } else {
            texture = TextureChange()
        }
        interruptPair()
        next = frame
    }
    mutating func refit(at frame: Int) { recalibrate(at: frame) }
    /// Rebase frame counters when handing calibration over to a newly created Stage (calls = 0).
    mutating func rebaseFrame(to frame: Int = 0) {
        next = frame
        interruptPair()
    }

    private mutating func measure(camera: CIImage, people: CIImage, frame: Int, valid: Bool,
                                  backgroundOnly: Bool, reportedGain: Double?, context: CIContext) {
        guard valid else { interruptPair(); return }
        if backgroundOnlyPair != backgroundOnly {
            interruptPair()
            backgroundOnlyPair = backgroundOnly
        }
        if let reportedGain, reportedGain.isFinite, reportedGain > 0 {
            if let gain {
                let deltaEV = abs(log2(reportedGain / gain))
                if deltaEV > 1.0 / 6 {
                    // Keep active grain smooth while recalibrating in the background.
                    self.gain = reportedGain
                    recalibrate(at: frame)
                }
            } else {
                gain = reportedGain
                if hasCalibration { recalibrate(at: frame) }
            }
        }
        guard !calibrated, blendStep == 1, frame >= next, let now = sample(camera, people, context:context) else { return }
        guard let first = previous else { previous = now; next = frame+1; return }
        previous = nil
        next = frame + (backgroundOnly ? 3 : 1)
        guard first.rgb != now.rgb, let observed = Self.reading(now, first, backgroundOnly: backgroundOnly) else {
            if !backgroundOnly { previous = now }
            return
        }
        if let lastEstimate, frame - lastEstimate > 8 { estimates.removeAll() }
        lastEstimate = frame
        estimates.append(observed)
        if estimates.count > 3 { estimates.removeFirst() }
        guard estimates.count == 3 else { return }
        var consensus = [Float?](repeating: nil, count: 4)
        for band in 0..<4 {
            let values = estimates.map { $0.luma[band] }.sorted()
            guard values[2]-values[0] <= max(0.25, 0.2*values[1]) else { continue }
            consensus[band] = values[1]
        }
        let accepted = Self.fillMissingBands(consensus)
        var acceptedChroma = SIMD2<Float>.zero
        for c in 0..<2 {
            let values = estimates.map { $0.chroma[c] }.sorted()
            guard values[2]-values[0] <= max(0.25, 0.25*values[1]) else { continue }
            acceptedChroma[c] = values[1]
        }
        // An empty consensus means insufficient evidence. Keep sampling with
        // the previous atlas until a non-deep band is independently confirmed.
        let peak = max(accepted.x, accepted.y, accepted.z)
        guard peak > 0 else { return }
        let measuredHighlights = estimates.compactMap(\.highlights).sorted()
        previousShoulder = shoulderEnd
        targetShoulder = 232
        oldHighlights = targetHighlights
        targetHighlights = accepted.z
        if measuredHighlights.count == 3 {
            let middle = measuredHighlights[1]
            if measuredHighlights[2] - measuredHighlights[0] <= max(0.25, 0.2*middle) {
                targetHighlights = min(accepted.z, middle)
                // Provisional patches can cluster near white. Reach their noise
                // floor at the level we sampled, keeping the transition width.
                if backgroundOnly {
                    targetShoulder = max(232, estimates.map(\.highlightLevel).sorted()[1])
                }
            }
        }
        previousSupportedBands = currentSupportedBands
        supportedBands = SIMD3(repeating: -1)
        for band in 0..<3 where consensus[band] != nil {
            let measured = estimates.allSatisfy { $0.supported[band] >= 0 }
            if measured { supportedBands[band] = Double(accepted[band]) }
        }
        previousBands += blendStep * (measuredBands - previousBands)
        measuredBands = SIMD3(accepted.x, accepted.y, accepted.z)
        texture.atlasDidUpdate()
        oldRMS = rms
        oldChroma = chromaRMS
        let correlation = median(estimates.map(\.shadowCorrelation))
        if Self.traceTexture { print("color26", frame, correlation) }
        let nextAtlas = Self.noise(accepted, chroma: acceptedChroma, shadowCorrelation: correlation)
        let nextDeep = accepted.x > 0 ? min(1, accepted.w / accepted.x) : 0
        if hasCalibration {
            previousAtlas = current
            previousDeepScale = deepScale
            blendStep = 0
        } else {
            previousAtlas = Self.quiet
            previousDeepScale = 0
            blendStep = 1
        }
        current = nextAtlas
        quietestBand = min(accepted.x, accepted.y, accepted.z)
        targetRMS = peak
        targetChroma = acceptedChroma
        deepScale = nextDeep
        calibrated = true
        hasCalibration = true
        backgroundOnlyCalibration = backgroundOnly
    }

    mutating func apply(to room: CIImage, camera: CIImage, people: CIImage, frame: Int, vignette: CGFloat,
                        protectToe: Bool, valid: Bool, reportedGain: Double?, seconds: Double = 1.0 / 30, captureAtlas: Bool = false, context: CIContext = ciContext,
                        settled: Bool = true, targetAmplitude: Double? = nil, provisionalBackground: Bool = false,
                        bandLimits: SIMD3<Double>? = nil, shadowRestoreTau: Double = 0.25) -> CIImage {
        // A local opening pair is already usable. Confirm it against fully
        // settled exposures while continuing to show the calibrated atlas.
        if valid && settled && confirmOnStable {
            recalibrate(at: frame)
            confirmOnStable = false
        }
        // A moving global exposure can still leave stationary, flat patches.
        // Until the normal gate opens, use only independently verified background luma.
        let first = !hasCalibration
        let provisional = first && provisionalBackground && !valid
        measure(camera: camera, people: people, frame: frame, valid: valid || provisional,
                backgroundOnly: provisional, reportedGain: reportedGain, context: context)
        if valid, blendStep < 1 { blendStep = min(1, blendStep + Float(min(0.15, max(0, seconds)))) }
        if first && hasCalibration { confirmOnStable = !settled }
        if let targetAmplitude, rms > 0 { amplitudeScale = min(1, Float(targetAmplitude) / rms) }
        let applied = Double(appliedRMS)
        if let bandLimits, applied > 0 {
            let dt = min(0.15, max(0, seconds))
            let defaultShare = Float(-expm1(-dt / 0.25))
            for band in 0..<3 {
                // A measured transfer can restore detail lost to the room-wide fit.
                var ceiling = applied
                if band == 0 && bandLimits.x.isFinite { ceiling = Double(rms) }
                // Restore at most half the gap in stops. Leave the room fit
                // alone when the missing variance fits in one 8-bit rounding step.
                if band == 2 && bandLimits.z.isFinite {
                    let sensor = Double(rms)
                    let aboveRounding = sqrt(max(0, sensor * sensor - 1.0 / 12.0))
                    ceiling = max(applied, min(aboveRounding, sqrt(applied * sensor)))
                }
                let scale = Float(min(ceiling, bandLimits[band]) / applied)
                let share = (band == 0 && bandLimits.x.isFinite && scale > bandScales[0] && shadowRestoreTau != 0.25)
                    ? Float(-expm1(-dt / shadowRestoreTau)) : defaultShare
                bandScales[band] = min(scale, bandScales[band] + share * (scale - bandScales[band]))
            }
        } else {
            bandScales = SIMD4(repeating: 1)
        }
        // Above the brightest atlas sample, use its independently measured
        // shoulder. Interpolating the caps with their atlases avoids a flash.
        let bright = amplitudeScale * (previousBands.z + blendStep*(measuredBands.z - previousBands.z))
        let highlight = oldHighlights + blendStep*(targetHighlights - oldHighlights)
        bandScales.w = bright > 0 ? min(1, highlight/bright) : 1
        if Self.tracksTexture {
            texture.advance(seconds: min(0.15, max(0, seconds)))
        }
        if Self.traceTexture {
            print("texture24", frame, measuredBands, amplitudeScale, outputScales, texture.scale)
        }
        let phase = CIVector(x: CGFloat(Self.pick(0..<Self.side)), y: CGFloat(Self.pick(0..<Self.side)))
        lastPhase = phase
        let mix = CGFloat(blendStep)
        let scales = protectToe ? SIMD2<Float>(previousDeepScale, deepScale) : SIMD2<Float>(repeating: 1)
        if captureAtlas { atlas = Atlas(old: previousAtlas, current: current, phase: SIMD2(Float(phase.x), Float(phase.y)), blend: Float(mix), vignette: Float(vignette), deepScales: scales, amplitudeScale: amplitudeScale, bandScales: outputScales, shoulderEnd: shoulderEnd) }
        return applyOnly(to: room, vignette: vignette, protectToe: protectToe, applyBandLimits: true)
    }

    /// Apply the current grain atlas (same per-frame phase) to another layer such as foreground plates.
    func applyOnly(to image: CIImage, vignette: CGFloat, protectToe: Bool,
                   foreground: Bool = false, applyBandLimits: Bool = false) -> CIImage {
        if foreground && backgroundOnlyCalibration { return image }
        let mix = CGFloat(blendStep)
        let scales = protectToe ? SIMD2<Float>(previousDeepScale, deepScale) : SIMD2<Float>(repeating: 1)
        let bandScales = applyBandLimits ? outputScales : SIMD4<Float>(repeating: 1)
        let bounds = current.extent
        return Self.finish?.apply(extent: image.extent, roiCallback: { i, r in i == 0 ? r : bounds },
                                  arguments: [image, previousAtlas, current, lastPhase, mix, vignette,
                                              CIVector(x: image.extent.midX, y: image.extent.midY),
                                              CIVector(x: CGFloat(scales.x), y: CGFloat(scales.y)), amplitudeScale,
                                              CIVector(x: CGFloat(bandScales.x), y: CGFloat(bandScales.y),
                                                       z: CGFloat(bandScales.z), w: CGFloat(bandScales.w)), shoulderEnd]) ?? image
    }


    /// Replays only: GRAIN_SEED=<integer> makes the grain atlas and its per-frame phase repeat exactly, so two replays
    /// of the same clip can be compared code for code. Without it the grain is random, as in the live app.
    private static var seeded:SeededGenerator?=ProcessInfo.processInfo.environment["GRAIN_SEED"].flatMap{UInt64($0)}.map(SeededGenerator.init)
    private static func pick(_ range:Range<Int>) -> Int {
        guard seeded != nil else {return Int.random(in:range)}
        return Int.random(in:range,using:&seeded!)
    }

    private static let finish=CIKernel(source:"""
    vec3 grain(sampler pattern,vec2 p,float level) {
        float band=clamp((level-0.28)/0.22,0.0,2.0);
        vec2 at=p+vec2(0.0,128.0*floor(band));
        vec3 a=sample(pattern,samplerTransform(pattern,at)).rgb-0.5;
        vec3 b=sample(pattern,samplerTransform(pattern,p+vec2(0.0,128.0*min(2.0,floor(band)+1.0)))).rgb-0.5;
        float f=fract(band);
        return mix(a,b,f)*inversesqrt((1.0-f)*(1.0-f)+f*f);
    }
    kernel vec4 cameraGrain(sampler base,sampler old,sampler current,vec2 phase,float blend,float vignette,vec2 center,vec2 deepScales,float amplitudeScale,vec4 bandScales,float shoulderEnd) {
        vec4 pixel=sample(base,samplerCoord(base)); vec2 d=(destCoord()-center)/center.x;
        vec3 o=max(pixel.rgb*(1.0-vignette*dot(d,d)),0.0);
        float y=dot(o,vec3(0.2126,0.7152,0.0722));
        float level=1.055*pow(y,1.0/2.4)-0.055;
        vec2 at=mod(floor(destCoord())+phase,128.0)+0.5;
        float supported = smoothstep(16.0/255.0,32.0/255.0,level);
        vec3 n=grain(current,at,level) * mix(deepScales.y,1.0,supported);
        if(blend<1.0) { n=mix(grain(old,at,level)*mix(deepScales.x,1.0,supported),n,blend); }
        vec3 slope=max(vec3(1.0/12.92),(2.4/1.055)*pow(o,vec3(1.0-1.0/2.4)));
        float lumaNoise=dot(n,vec3(0.2126,0.7152,0.0722));
        float scale=mix(bandScales.x,bandScales.y,smoothstep(80.0/255.0,112.0/255.0,level));
        scale=mix(scale,bandScales.z,smoothstep(128.0/255.0,160.0/255.0,level));
        scale=min(scale,mix(max(1.0,scale),bandScales.w,smoothstep((shoulderEnd-32.0)/255.0,shoulderEnd/255.0,level)));
        vec3 scaledNoise=amplitudeScale*scale*lumaNoise+min(1.0,amplitudeScale)*(n-lumaNoise);
        return vec4(o+scaledNoise*(32.0/255.0)*slope,pixel.a);
    }
    """)
}

/// SplitMix64: a small repeatable generator for GRAIN_SEED.
struct SeededGenerator:RandomNumberGenerator {
    private var state:UInt64
    init(_ seed:UInt64) {state=seed}
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z=state
        z=(z^(z>>30)) &* 0xBF58476D1CE4E5B9
        z=(z^(z>>27)) &* 0x94D049BB133111EB
        return z^(z>>31)
    }
}
