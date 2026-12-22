// Scene-linear operations on the room plate. Camera colour and alpha never enter these filters.
import CoreImage
import simd

struct RoomRealism {
    let softness, shadow, veil, clock, exposure: Bool
    init(_ environment: [String: String] = ProcessInfo.processInfo.environment) {
        softness = environment["REALISM_SOFTNESS"] != "0"
        shadow = environment["REALISM_SHADOW"] != "0"
        veil = environment["REALISM_VEIL"] != "0"
        clock = environment["REALISM_CLOCK"] != "0"
        exposure = environment["REALISM_EXPOSURE"] != "0"
    }

    struct Sensor {
        private var referenceEV: Double?
        private var referenceWhite: SIMD3<Double>?
        private(set) var ev = 0.0
        private(set) var white = SIMD3<Double>(repeating: 1)

        mutating func observe(seconds: Double?, iso: Double?, kelvin: Double?, lumaEV: Double, dt: Double) {
            let step = -expm1(-min(0.5, max(0, dt)) / 0.38)
            var target = lumaEV
            if let seconds, let iso, seconds.isFinite, iso.isFinite, seconds > 0, iso > 0 {
                let gain = log2(seconds) + log2(iso)
                if referenceEV == nil { referenceEV = gain }
                // The ISP can raise ISO to compensate for less light while
                // leaving the picture unchanged. Follow the hardware only
                // when the wall and presenter confirm the same exposure shift.
                let delta = gain - (referenceEV ?? gain)
                if delta * lumaEV > 0, abs(delta - lumaEV) <= 0.20 {
                    target = delta
                }
            }
            ev += step * (target - ev)
            if target == 0, abs(ev) < 0.005 { ev = 0 }
            if let kelvin, (1800...20000).contains(kelvin) {
                let illuminant = PersonLight.rgb(kelvin: kelvin)
                let normalized = illuminant / illuminant.y
                if referenceWhite == nil { referenceWhite = normalized }
                // Inverse illuminant is the camera correction, relative to the opening frame.
                let gain = (referenceWhite ?? normalized) / normalized
                for i in 0..<3 { white[i] += step * (min(1.35, max(0.74, gain[i])) - white[i]) }
            }
        }
    }

    static func daylight(_ altitude: Double) -> Double {
        let x = min(1, max(0, (altitude + 5) / 20))
        return x * x * (3 - 2*x)
    }

    static func wallDepth(_ metres: Double?) -> CIImage {
        // Bounded RGB clips a five-metre wall to one metre.
        var scalar = Float(metres.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0)
        return withUnsafeBytes(of: &scalar) {
            CIImage(bitmapData: Data($0), bytesPerRow: 4, size: CGSize(width: 1, height: 1),
                    format: .Rf, colorSpace: nil).clampedToExtent()
        }
    }

    // Roomgen stores class IDs, not the colours of its legend. Decode IDs
    // before resizing so interpolated class numbers cannot turn into glass.
    private static let classMask = CIColorKernel(source: """
        kernel vec4 classMask(__sample label, float glassID) {
            float glass = glassID < 0.0 ? smoothstep(0.25, 0.75, label.b - max(label.r, label.g))
                                      : 1.0 - step(0.5, abs(255.0 * label.r - glassID));
            return vec4(glass, glass, glass, 1.0);
        }
        """)

    static func glassMask(url: URL, glassID: Int?) -> CIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let raw = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
        var code = -1
        if image.colorSpace?.model == .monochrome {
            guard let glassID, (0...255).contains(glassID), image.bitsPerComponent == 8 else { return nil }
            code = glassID
        }
        return classMask?.apply(extent: raw.extent, arguments: [raw, Double(code)])
    }

    // Older split packs stored night * glass and night * (1 - glass).
    // Recover their ratio once at load. A black pair carries no evidence.
    private static let splitMask = CIColorKernel(source: """
        kernel vec4 splitMask(__sample sky, __sample lamp) {
            float a = max(sky.r, max(sky.g, sky.b));
            float b = max(lamp.r, max(lamp.g, lamp.b));
            float glass = a / max(a + b, 0.000001);
            return vec4(glass, glass, glass, 1.0);
        }
        """)

    static func splitGlass(sky: CIImage, lamp: CIImage, context: CIContext) -> CIImage? {
        guard !sky.extent.isEmpty, !sky.extent.isInfinite, sky.extent == lamp.extent,
              let mask = splitMask?.apply(extent: sky.extent, arguments: [sky, lamp]) else { return nil }
        let scale = min(1, 960 / mask.extent.width)
        let small = mask.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rect = small.extent.integral
        let width = Int(rect.width)
        var bytes = Data(count: width * Int(rect.height))
        bytes.withUnsafeMutableBytes { buffer in
            context.render(small, toBitmap: buffer.baseAddress!, rowBytes: width,
                           bounds: rect, format: .L8, colorSpace: nil)
        }
        return CIImage(bitmapData: bytes, bytesPerRow: width, size: rect.size, format: .L8, colorSpace: nil)
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }

    enum WindowTuning { case standard, tighterShoulder, detailPreservingOffset }

    private static let replayWindowTuning: WindowTuning = {
        guard ProcessInfo.processInfo.arguments.contains("--headless") else { return .standard }
        switch ProcessInfo.processInfo.environment["LS_TEST_SERIE23_WINDOW"] {
        case "1": return .tighterShoulder
        case "offset": return .detailPreservingOffset
        default: return .standard
        }
    }()

    private static let exterior = CIColorKernel(source: """
        kernel vec4 exterior(__sample base, __sample window, __sample mask,
                             float masked, float missing, float level, vec3 tint, vec3 sky, float daylight,
                             float shade, float shoulderReduction, float windowOffset) {
            float radiance = max(max(window.r, window.g), window.b);
            float glass = masked > 0.5 ? mask.b : 1.0;
            float hdrOpening = smoothstep(0.65, 1.35, radiance);
            float fill = missing * hdrOpening;
            vec3 light = window.rgb * tint;
            vec3 outside = light * sky;
            vec3 luma = vec3(0.2126, 0.7152, 0.0722);
            outside *= dot(light, luma) / max(dot(outside, luma), 0.000001);
            vec3 delta = glass * (outside * fill + masked * (outside * daylight - light) * level);
            // Roll off the daylight plate before the camera curve. Preserve
            // lamp light and dark frames, even in old rooms without a glass mask.
            vec3 transmitted = light * level + delta;
            float energy = dot(transmitted, luma);
            float excess = max(0.0, energy - 0.35);
            // Narrow the shoulder only where the plate identifies a bright opening.
            // Both curves keep unit slope at the 0.35 knee.
            float opening = masked > 0.5 ? glass : hdrOpening;
            float headroom = 0.45 - shoulderReduction * opening;
            float roll = (excess / (headroom + excess)) * (excess / max(energy, 0.000001));
            float reduction = mix(min(0.10, roll), roll, glass);
            if (windowOffset > 0.0) {
                // Taper in at the shoulder, then preserve the luminance differences of bright glass.
                float rolledLuma = energy * (1.0 - roll);
                float offset = windowOffset * opening * smoothstep(0.35, 0.60, rolledLuma);
                reduction += offset / max(energy, 0.000001);
            }
            return vec4(base.rgb + delta - transmitted * (shade * reduction), base.a);
        }
        """)

    static func window(_ base: CIImage, plate: CIImage, missing: Double, mask: CIImage? = nil,
                       level: CGFloat = 0, tint: [CGFloat] = [1, 1, 1], sky: [CGFloat] = [1, 1, 1],
                       daylight: Double = 1, shade: Double = 0,
                       tuning: WindowTuning = replayWindowTuning) -> CIImage {
        guard missing > 0.001 || shade > 0 || (mask != nil && level > 0.001 && (sky != [1, 1, 1] || daylight < 1)) else { return base }
        let color = CIVector(x: tint[0], y: tint[1], z: tint[2])
        let outside = CIVector(x: sky[0], y: sky[1], z: sky[2])
        let args: [Any] = [base, plate, mask ?? plate, mask == nil ? 0.0 : 1.0, missing,
                           level, color, outside, daylight, shade,
                           tuning == .tighterShoulder ? 0.12 : 0.0, tuning == .detailPreservingOffset ? 0.085 : 0.0]
        return exterior?.apply(extent: base.extent, arguments: args) ?? base
    }

    // In a split photo the lamp plate is black behind the glass. Use its raw
    // coverage, before white balance, to protect furniture and practical lights.
    // The daylight plate is a reference for missing detail, not an additive light.
    private static let nightDetail = CIColorKernel(source: """
        kernel vec4 nightDetail(__sample base, __sample day, __sample lamp, __sample mask,
                                float masked, float boost, float exposure, float strength, vec3 tint) {
            float indoor = max(lamp.r, max(lamp.g, lamp.b));
            float peak = max(day.r, max(day.g, day.b)) / boost;
            float visible = max(base.r, max(base.g, base.b));
            // A hard floor flattens a whole skyline into the same grey.
            // Taper recovery with slope >= -0.5 so even faint night detail survives.
            float detail = exposure * 0.04 * peak / (1.0 + peak);
            float fade = max(0.0, 1.0 - visible / max(4.0 * detail, 0.0001));
            float missing = detail * fade * fade;
            float glass = 1.0 - smoothstep(0.0001, 0.001, indoor);
            if (masked > 0.5) {
                glass = mask.b;
            }
            return vec4(base.rgb + day.rgb * tint * (strength * glass * missing / max(peak * boost, 0.0001)), base.a);
        }
        """)

    static func nightView(_ base: CIImage, day: CIImage, lamp: CIImage,
                          mask: CIImage?, boost: Double,
                          exposure: CGFloat, daylight: CGFloat, lampLevel: CGFloat,
                          tint: [CGFloat] = [1, 1, 1]) -> CIImage {
        let strength = min(1, lampLevel) * max(0, 1 - daylight / 0.18)
        let color = CIVector(x: tint[0], y: tint[1], z: tint[2])
        let args: [Any] = [base, day, lamp, mask ?? lamp, mask == nil ? 0.0 : 1.0, boost, exposure, strength, color]
        return nightDetail?.apply(extent: base.extent, arguments: args) ?? base
    }

    // A desk light can illuminate both cheeks without reaching the Mac's lid
    // sensor. Use only settled cheek pairs. Hold the last reading through turns.
    struct FrontLight {
        private var target = SIMD3<Double>.zero
        private(set) var value = SIMD3<Double>.zero

        // Keep the cached room through changes too small to see. Use the
        // same rounded light for rendering and for the cache key.
        var applied: SIMD3<Double> {
            (value * 32).rounded(.toNearestOrEven) / 32
        }

        mutating func step(face: RoomMatch.Face?, kelvin: Double?, seconds: Double, diffuse: Double = 0) {
            if let face {
                let frontal = 1 - StateRule.ramp(abs(Double(face.side)), 0.12, 0.42)
                let bright = StateRule.ramp(Double(face.luminance), 0.16, 0.40)
                let strength = frontal * bright
                // The camera has already balanced most of the light. Preserve
                // a modest residual cast, independent of skin colour.
                var warmth = 0.0
                if let kelvin, (1800...10000).contains(kelvin) {
                    let shift = 1e6 / kelvin - 1e6 / 5200.0
                    warmth = min(0.14, max(-0.10, shift * 0.001))
                }
                let next = strength * SIMD3<Double>(1 + warmth, 1 - 0.14 * warmth, 1 - warmth)
                if simd_abs(next - target).max() > 0.10 || strength == 0 { target = next }
            }
            let fill = max(diffuse, target.y)
            let goal = target.y > 0 ? target * (fill / target.y) : SIMD3(repeating: fill)
            value += (goal - value) * -expm1(-max(0, seconds) / 0.55)
            if simd_abs(value - goal).max() < 0.006 { value = goal }
        }
    }

    // Scene-linear reflected light. The lamp pass contains only the interior
    // on split packs. On older single exposures the HDR day pane is our proxy.
    private static let bounce = CIColorKernel(source: """
        kernel vec4 frontBounce(__sample base, __sample lamp, __sample day, __sample depth,
                                vec3 light, vec3 ambient, float singlePlate) {
            float indoor = max(lamp.r, max(lamp.g, lamp.b));
            float pane = singlePlate * smoothstep(0.65, 1.0, max(day.r, max(day.g, day.b)));
            float surface = smoothstep(0.0005, 0.008, indoor) * (1.0 - pane);
            float peak = max(base.r, max(base.g, base.b));
            // A smooth shoulder lifts dark materials more than lit walls.
            float headroom = (1.0 - smoothstep(0.35, 0.65, peak)) / (1.0 + 6.0 * peak);
            float z = max(1.0, depth.r);
            float falloff = 1.0 / (1.0 + 0.09 * z * z);
            float y = dot(base.rgb, vec3(0.2126, 0.7152, 0.0722));
            vec3 diffuse = mix(base.rgb, vec3(y), 0.55);
            // Use the lamp as a receiver mask, not as a second emitter. A
            // shared exposure estimate and a desk light can describe the same
            // illumination. Keep the stronger contribution at each surface.
            vec3 roomFill = ambient * (max(0.0, 1.0 - peak) / (1.0 + 3.0 * peak));
            vec3 deskFill = light * (headroom * falloff);
            // Preserve the material colour on dim walls. Allow a softer,
            // less saturated reflection on surfaces near a practical light.
            vec3 material = mix(base.rgb, diffuse, smoothstep(0.08, 0.40, peak));
            vec3 reflected = max(material * roomFill, diffuse * deskFill);
            reflected += material * min(roomFill, vec3(0.0));
            return vec4(max(vec3(0.0), base.rgb + reflected * surface), base.a);
        }
        """)

    static func frontBounce(_ base: CIImage, lamp: CIImage, day: CIImage?, depth: CIImage,
                            light: SIMD3<Double>, ambient: SIMD3<Double> = .zero) -> CIImage {
        let color = CIVector(x: light.x, y: light.y, z: light.z)
        let fill = CIVector(x: ambient.x, y: ambient.y, z: ambient.z)
        let args: [Any] = [base, lamp, day ?? lamp, depth, color, fill, day == nil ? 0.0 : 1.0]
        return bounce?.apply(extent: base.extent, arguments: args) ?? base
    }

    private static let emit = CIColorKernel(source: """
        kernel vec4 emit(__sample p) { return vec4(clamp(p.rgb - 1.0, 0.0, 6.0), 1.0); }
        """)
    private static let atmosphere = CIColorKernel(source: """
        kernel vec4 atmosphere(__sample p, __sample air, __sample depth, __sample surround) {
            float y = dot(p.rgb, vec3(0.2126, 0.7152, 0.0722));
            float z = depth.r;
            float far = (z > 0.0 && z <= 100.0) ? smoothstep(4.0, 22.0, z) : 0.0;
            float toe = smoothstep(0.025, 0.12, min(min(p.r, p.g), p.b));
            vec3 sky = clamp(air.rgb, 0.0, 1.0);
            vec3 scatter = 0.016 * air.rgb + far * 0.018 * sky * (0.5 - min(y, 1.0))
                         + far * 0.025 * (surround.rgb - p.rgb);
            return vec4(p.rgb + toe * scatter, p.a);
        }
        """)

    static func air(_ room: CIImage, depth: CIImage?) -> CIImage {
        let scale = CGAffineTransform(scaleX: 0.125, y: 0.125)
        guard let light = emit?.apply(extent: room.extent, arguments: [room]) else { return room }
        let field = light.transformed(by: scale).clampedToExtent().applyingGaussianBlur(sigma: 5)
        // With no distance map the far-field term is zero.
        let surround = depth == nil ? room : room.transformed(by: scale).clampedToExtent()
            .applyingGaussianBlur(sigma: 3).transformed(by: scale.inverted())
        return atmosphere?.apply(extent: room.extent, arguments: [room, field.transformed(by: scale.inverted()),
                                                                 depth ?? CIImage(color: .black), surround]) ?? room
    }

    // Compute the penumbra on the silhouette grid. Receiver and emitter boundaries
    // stay on the output grid in both renderers.
    struct Shadow {
        let field: CIImage
        let depth: CIImage
        let subject: Double
    }

    private static let penumbra = CIKernel(source: """
        kernel vec4 roomPenumbra(sampler depth, sampler contact, sampler broad, float side, float subject) {
            vec2 xy = destCoord();
            float z = sample(depth, samplerCoord(depth)).r;
            float dz = (z > subject && z < 100.0) ? z - subject : 0.0;
            vec2 shift = vec2(side * min(75.0, 20.0 * dz), min(27.0, 8.0 * dz)) * 0.125;
            float near = sample(contact, samplerCoord(contact)).r;
            float mid = sample(contact, samplerTransform(contact, xy + shift)).r;
            float far = sample(broad, samplerTransform(broad, xy + shift)).r;
            float occ = 0.065 * near / (1.0 + dz) + 0.14 * mix(mid, far, smoothstep(0.5, 3.4, dz));
            return vec4(vec3(occ), 1.0);
        }
        """)
    private static let receiver = CIColorKernel(source: """
        kernel vec4 roomReceiver(__sample p, __sample depth, __sample field, float subject) {
            float z = depth.r;
            if (!(z > subject && z < 6.0) || max(max(p.r, p.g), p.b) >= 1.0) return p;
            float gate = smoothstep(0.02, 0.35, z - subject) * (1.0 - smoothstep(3.5, 6.0, z));
            return vec4(p.rgb * (1.0 - gate * field.r), p.a);
        }
        """)

    static func shadowField(depth: CIImage, matte: CIImage, side: Double, subject: Double) -> Shadow? {
        let q = CGAffineTransform(scaleX: 0.125, y: 0.125)
        let small = matte.transformed(by: q)
        let mask = small.clampedToExtent()
        let contact = mask.applyingGaussianBlur(sigma: 1.75)
        let broad = mask.applyingGaussianBlur(sigma: 5.5)
        guard let field = penumbra?.apply(extent: small.extent, roiCallback: { i, rect in
            i == 0 ? rect : rect.insetBy(dx: -10, dy: -4)
        }, arguments: [depth.transformed(by: q), contact, broad, side, subject]) else { return nil }
        return Shadow(field: field, depth: depth, subject: subject)
    }

    static func shade(_ room: CIImage, shadow: Shadow) -> CIImage {
        let field = shadow.field.clampedToExtent().transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return receiver?.apply(extent: room.extent, arguments: [room, shadow.depth, field, shadow.subject]) ?? room
    }
}
