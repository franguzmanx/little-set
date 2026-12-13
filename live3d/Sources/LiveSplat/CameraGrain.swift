// Measure noise power from independent, settled exposures at one reported camera
// gain. Generate native-pixel grain; never put captured scene texture in the room.
import CoreImage
import simd

struct CameraGrain {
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
    struct Atlas { let old, current: CIImage; let phase: SIMD2<Float>; let blend, vignette: Float; let deepScales: SIMD2<Float>; var amplitudeScale: Float = 1 }
    private(set) var atlas: Atlas?
    var amplitudeScale: Float = 1
    var appliedRMS: Float { rms * amplitudeScale }
    var needsFirstPair: Bool { !hasCalibration }
    private var oldRMS: Float = 0, targetRMS: Float = 0
    private var quietestBand: Float = 0
    private var previousBands = SIMD3<Float>.zero
    private var measuredBands = SIMD3<Float>.zero
    var sensorBands: SIMD3<Double>? {
        guard hasCalibration, calibrated, !confirmOnStable else { return nil }
        return SIMD3<Double>(previousBands + blendStep * (measuredBands - previousBands))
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
    private struct Estimate { let luma: SIMD4<Float>; let chroma: SIMD2<Float> }
    private var previous: Sample?
    private var next = 0
    private var gain: Double?
    private var lastEstimate: Int?
    private var estimates: [Estimate] = []
    private var calibrated = false
    private var hasCalibration = false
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

    private static func noise(_ amplitudes: SIMD4<Float>, chroma: SIMD2<Float> = .zero) -> CIImage {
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
            for i in 0..<count {
                let y = yNoise[i] * amp
                // Zero-luminance chroma perturbation preserves exact luma RMS while
                // reproducing real CMOS sensor R/B colour noise.
                let cr = crNoise[i] * crAmp
                let cb = cbNoise[i] * cbAmp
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

    private static func reading(_ a: Sample, _ b: Sample) -> Estimate? {
        var bands = [[Float]](repeating: [], count: 4)
        var foregroundBands = bands
        var crReadings = [Float](), cbReadings = [Float]()
        var la = [Float](repeating: 0, count: 64), lb = [Float](repeating: 0, count: 64)
        var rga = [Float](repeating: 0, count: 64), rgb = [Float](repeating: 0, count: 64)
        var bga = [Float](repeating: 0, count: 64), bgb = [Float](repeating: 0, count: 64)
        for row in 0..<45 {
            for col in 0..<80 {
                let cell = row*80+col
                guard max(a.coverage[cell], b.coverage[cell]) < 4 || min(a.coverage[cell], b.coverage[cell]) > 250 else { continue }
                var lo: Float = 255, hi: Float = 0, level: Float = 0
                var sum: Float = 0, sum2: Float = 0, quarters = SIMD4<Float>.zero
                var rgSum: Float = 0, rgSum2: Float = 0, bgSum: Float = 0, bgSum2: Float = 0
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
                        let dRGa = ar - ag, dRGb = br - bg, dRG = dRGa - dRGb
                        let dBGa = ab - ag, dBGb = bb - bg, dBG = dBGa - dBGb
                        rga[idx] = dRGa; rgb[idx] = dRGb
                        bga[idx] = dBGa; bgb[idx] = dBGb
                        rgSum += dRG; rgSum2 += dRG * dRG
                        bgSum += dBG; bgSum2 += dBG * dBG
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
                // Measure single-frame 2D Laplacian noise inside the already-verified flat patch.
                // Linear shading gradients cancel to zero; capping at 2x temporal RMS recovers
                // sensor noise attenuated by ISP temporal NR without admitting static wall texture.
                var lapY: Float = 0, lapRG: Float = 0, lapBG: Float = 0
                for y in 1..<7 {
                    let ro = y * 8
                    for x in 1..<7 {
                        let k = ro + x
                        let ya = la[k] - 0.25*(la[k-1]+la[k+1]+la[k-8]+la[k+8])
                        let yb = lb[k] - 0.25*(lb[k-1]+lb[k+1]+lb[k-8]+lb[k+8])
                        lapY += ya*ya + yb*yb
                        let ra = rga[k] - 0.25*(rga[k-1]+rga[k+1]+rga[k-8]+rga[k+8])
                        let rb = rgb[k] - 0.25*(rgb[k-1]+rgb[k+1]+rgb[k-8]+rgb[k+8])
                        lapRG += ra*ra + rb*rb
                        let ba = bga[k] - 0.25*(bga[k-1]+bga[k+1]+bga[k-8]+bga[k+8])
                        let bb = bgb[k] - 0.25*(bgb[k-1]+bgb[k+1]+bgb[k-8]+bgb[k+8])
                        lapBG += ba*ba + bb*bb
                    }
                }
                let spatialY = sqrt(lapY / (72 * 1.25))
                // Motion in a smooth gradient can raise the temporal reading
                // without any matching high-frequency sensor detail.
                let effectiveY = min(max(rms, spatialY), 2 * rms, 1.5 * spatialY)
                let band = level <= 16 ? 3 : level < 96 ? 0 : level < 144 ? 1 : 2
                bands[band].append(effectiveY)
                if min(a.coverage[cell], b.coverage[cell]) > 250 {
                    foregroundBands[band].append(effectiveY)
                }
                if band != 3 {
                    let rgMean = rgSum / 64, bgMean = bgSum / 64
                    let rgTemp = sqrt(max(0, rgSum2/64 - rgMean*rgMean)/2)
                    let bgTemp = sqrt(max(0, bgSum2/64 - bgMean*bgMean)/2)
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
        // distant wall differently. Prefer stationary, independently verified
        // presenter patches when they cover a band. Otherwise use the sensor field.
        var raw = [Float?](repeating: nil, count: 4)
        for band in 0..<4 {
            let minimum = band == 3 ? 12 : 8
            guard bands[band].count >= minimum else { continue }
            let field = median(bands[band])
            // Moving fabric can pass the flatness test. Bound a presenter
            // outlier by the same exposure band across the sensor.
            if foregroundBands[band].count >= minimum {
                raw[band] = min(median(foregroundBands[band]), 1.5 * field + 0.35)
            } else {
                raw[band] = field
            }
        }
        // Busy real rooms can split flat patches across brightness bands without
        // reaching 8 in any single band. Pool verified non-deep patches as fallback.
        if raw[0] == nil && raw[1] == nil && raw[2] == nil {
            let pooled = median(bands[0] + bands[1] + bands[2])
            for band in 0..<3 { raw[band] = pooled }
        }
        let luma = fillMissingBands(raw)
        let chroma = SIMD2(crReadings.count >= 8 ? median(crReadings) : 0,
                           cbReadings.count >= 8 ? median(cbReadings) : 0)
        return Estimate(luma: luma, chroma: chroma)
    }

    mutating func interruptPair() { previous = nil; estimates.removeAll(); lastEstimate = nil }
    /// Keep the active grain smooth while recalibrating in the background (zoom,
    /// AE jump, or room switch) so grain never flashes to 0.00.
    mutating func recalibrate(at frame: Int) {
        calibrated = false
        interruptPair()
        next = frame
    }
    mutating func refit(at frame: Int) { recalibrate(at: frame) }
    /// Rebase frame counters when handing calibration over to a newly created Stage (calls = 0).
    mutating func rebaseFrame(to frame: Int = 0) {
        next = frame
        interruptPair()
    }

    private mutating func measure(camera: CIImage, people: CIImage, frame: Int, valid: Bool, reportedGain: Double?, context: CIContext) {
        guard valid else { interruptPair(); return }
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
        next = frame+1
        guard first.rgb != now.rgb, let observed = Self.reading(now,first) else {
            previous = now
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
        previousBands += blendStep * (measuredBands - previousBands)
        measuredBands = SIMD3(accepted.x, accepted.y, accepted.z)
        oldRMS = rms
        oldChroma = chromaRMS
        let nextAtlas = Self.noise(accepted, chroma: acceptedChroma)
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
    }

    mutating func apply(to room: CIImage, camera: CIImage, people: CIImage, frame: Int, vignette: CGFloat,
                        protectToe: Bool, valid: Bool, reportedGain: Double?, seconds: Double = 1.0 / 30, captureAtlas: Bool = false, context: CIContext = ciContext,
                        settled: Bool = true, targetAmplitude: Double? = nil) -> CIImage {
        // A local opening pair is already usable. Confirm it against fully
        // settled exposures while continuing to show the calibrated atlas.
        if valid && settled && confirmOnStable {
            recalibrate(at: frame)
            confirmOnStable = false
        }
        let first = !hasCalibration
        measure(camera: camera, people: people, frame: frame, valid: valid, reportedGain: reportedGain, context:context)
        if valid, blendStep < 1 { blendStep = min(1, blendStep + Float(min(0.15, max(0, seconds)))) }
        if first && hasCalibration { confirmOnStable = !settled }
        if let targetAmplitude, rms > 0 { amplitudeScale = Float(targetAmplitude) / rms }
        let phase = CIVector(x: CGFloat(Self.pick(0..<Self.side)), y: CGFloat(Self.pick(0..<Self.side)))
        lastPhase = phase
        let mix = CGFloat(blendStep)
        let scales = protectToe ? SIMD2<Float>(previousDeepScale, deepScale) : SIMD2<Float>(repeating: 1)
        if captureAtlas { atlas = Atlas(old: previousAtlas, current: current, phase: SIMD2(Float(phase.x), Float(phase.y)), blend: Float(mix), vignette: Float(vignette), deepScales: scales, amplitudeScale: amplitudeScale) }
        return applyOnly(to: room, vignette: vignette, protectToe: protectToe)
    }

    /// Apply the current grain atlas (same per-frame phase) to another layer such as foreground plates.
    func applyOnly(to image: CIImage, vignette: CGFloat, protectToe: Bool) -> CIImage {
        let mix = CGFloat(blendStep)
        let scales = protectToe ? SIMD2<Float>(previousDeepScale, deepScale) : SIMD2<Float>(repeating: 1)
        let bounds = current.extent
        return Self.finish?.apply(extent: image.extent, roiCallback: { i, r in i == 0 ? r : bounds },
                                  arguments: [image, previousAtlas, current, lastPhase, mix, vignette,
                                              CIVector(x: image.extent.midX, y: image.extent.midY),
                                              CIVector(x: CGFloat(scales.x), y: CGFloat(scales.y)), amplitudeScale]) ?? image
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
    kernel vec4 cameraGrain(sampler base,sampler old,sampler current,vec2 phase,float blend,float vignette,vec2 center,vec2 deepScales,float amplitudeScale) {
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
        vec3 scaledNoise=amplitudeScale*lumaNoise+min(1.0,amplitudeScale)*(n-lumaNoise);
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
