// Match the ends of the displayed room range. Seat exposure owns middle grey.
// A single natural photograph cannot identify a camera response without material
// priors. Only a resolved low-reflectance tail or broad diffuse white is evidence.
import CoreImage
import simd

struct RoomTone {
    struct Range {
        let black, middle, white: Float

        init?(levels: [Float]) {
            let sorted = levels.filter { $0.isFinite && $0 >= 0 }.sorted()
            guard sorted.count >= 256 else { return nil }
            let last = sorted.count - 1
            black = sorted[last / 100]
            middle = sorted[last / 2]
            white = sorted[last * 99 / 100]
        }

        static let grid = CGRect(x: 0, y: 0, width: 96, height: 54)

        static func thumbnail(_ image: CIImage, grid: CGRect = Range.grid) -> CIImage {
            let box = image.extent
            return image.samplingNearest().transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY)
                .concatenating(CGAffineTransform(scaleX: grid.width / box.width, y: grid.height / box.height)))
                .cropped(to: grid)
        }

        init?(image: CIImage) {
            var pixels = [SIMD4<Float>](repeating: .zero, count: Int(Self.grid.width * Self.grid.height))
            ciContext.render(image, toBitmap: &pixels, rowBytes: Int(Self.grid.width) * 16,
                             bounds: Self.grid, format: .RGBAf, colorSpace: linearSpace)
            self.init(levels: pixels.compactMap { p in
                p.w > 0.99 ? simd_dot(SIMD3(p.x, p.y, p.z), SIMD3(0.2126, 0.7152, 0.0722)) : nil
            })
        }
    }

    // Compare displayed photographs, after seat exposure and the room's
    // view transform. Percentiles resist isolated lamps and specular pixels.
    struct Daylight {
        let black, shadow, upperMid, highlight, spread: Float
        let warmth: Float?
        let faceKey: Float?

        init?(rgb: [SIMD3<Float>], faceKey: Float? = nil) {
            guard rgb.count >= 256 else { return nil }
            self.faceKey = faceKey
            let y = rgb.map { simd_dot($0, SIMD3(0.2126, 0.7152, 0.0722)) }
            let sorted = y.sorted()
            black = sorted[y.count / 100]
            shadow = sorted[y.count / 20]
            upperMid = sorted[3 * y.count / 4]
            highlight = sorted[19 * y.count / 20]
            let chroma = rgb.map { $0.max() - $0.min() }
            spread = chroma.sorted()[4 * y.count / 5]
            // Pale, unclipped surfaces provide a weak warm/cool reference.
            let pale = rgb.indices.compactMap { i -> Float? in
                guard y[i] > 0.56, y[i] < 0.90, chroma[i] < 0.17, rgb[i].max() < 0.98 else { return nil }
                return rgb[i].x - rgb[i].z
            }
            warmth = pale.count >= y.count / 12 ? median(pale) : nil
        }

        init?(image: CIImage, face: CGRect? = nil, context: CIContext = ciContext) {
            let box = Range.grid
            var rgba = [SIMD4<UInt8>](repeating: .zero, count: Int(box.width * box.height))
            context.render(Range.thumbnail(image), toBitmap: &rgba, rowBytes: Int(box.width) * 4,
                           bounds: box, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            // Vision starts at the lower left, the rendered bitmap at the top.
            // Stay inside the face and exclude isolated reflections.
            let toPixels = CGAffineTransform(a: box.width, b: 0, c: 0, d: -box.height, tx: 0, ty: box.height)
            let inset = face.map { $0.insetBy(dx: $0.width * 0.16, dy: $0.height * 0.16).applying(toPixels) }
            let width = Int(box.width)
            var skin = [Float]()
            var rgb = [SIMD3<Float>]()
            for (i, p) in rgba.enumerated() where p.w == 255 {
                let color = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)) / 255
                rgb.append(color)
                if let inset, inset.contains(CGPoint(x: CGFloat(i % width) + 0.5, y: CGFloat(i / width) + 0.5)) {
                    skin.append(simd_dot(color, SIMD3(0.2126, 0.7152, 0.0722)))
                }
            }
            self.init(rgb: rgb, faceKey: skin.count >= 24 ? skin.sorted()[9 * skin.count / 10] : nil)
        }

        // In an interior exposed for the presenter, leave roughly half a
        // stop above the lit side of the face. Limit that reference by the
        // camera's own bright surfaces and leave room for speculars.
        func windowLift(for room: Daylight) -> Float {
            guard let faceKey, highlight > 0.65, highlight - shadow > 0.4 else { return 0 }
            let white = min(0.91, faceKey * 1.17, highlight + 0.035)
            let h = room.highlight
            guard h > 0.65, h < white else { return 0 }
            // Solve the display curve at the room's 95th percentile.
            return min(0.29, (white - h) / (h * (1 - h * h * h)))
        }

        private func desaturation(for room: Daylight) -> Float {
            spread > 0.05 ? min(0.25, max(0, 0.65 * (1 - spread / max(0.01, room.spread)))) : 0
        }

        // A lamp or a view of the sky can dominate the bright tail. Require
        // a broad lit area in the camera frame as well as a resolved face.
        // Allow half a stop of falloff from that area into the room.
        func interiorCorrection(for room: Daylight) -> SIMD4<Float> {
            guard let faceKey, upperMid > 0.5, highlight - shadow > 0.4,
                  room.highlight > 0.35 else { return .zero }
            let mid = room.upperMid
            let target = min(upperMid / 1.17, faceKey, 0.75)
            // Leave a quarter stop for brighter parts of the wall and sky.
            let white = min(highlight / 1.08, 0.88)
            let high = room.highlight
            var lift: Float = 0
            if mid > 0.25, mid < target, high < white {
                // Bound the same monotone curve at both measured levels.
                let midLift = (target - mid) / (mid * (1 - mid * mid * mid))
                let highLift = (white - high) / (high * (1 - high * high * high))
                lift = min(0.29, midLift, highLift)
            }
            return SIMD4(0, -lift, desaturation(for: room), 0)
        }

        func correction(for room: Daylight) -> SIMD4<Float> {
            guard highlight > 0.65, highlight - shadow > 0.4, room.highlight > 0.65 else { return .zero }
            // Require both lower percentiles to agree before raising the toe.
            let lift = max(0, min(0.10, 0.8 * (shadow - room.shadow), 1.6 * (black - room.black)))
            let roll = max(0, min(0.065, 0.7 * (room.highlight - highlight)))
            var tint: Float = 0
            if let warmth, let other = room.warmth {
                tint = min(0.018, max(-0.018, (warmth - other) * 0.30))
            }
            return SIMD4(lift, roll, desaturation(for: room), tint)
        }
    }

    private var opening: SIMD4<Float>?
    private var windowLift: Float?
    private(set) var interiorCamera: Daylight?
    private var interior: (seatEV: Double, fit: SIMD4<Float>)?

    func needsInterior(seatEV: Double) -> Bool {
        interior?.seatEV != seatEV
    }

    mutating func observeInterior(camera: Daylight?, room: Daylight?, seatEV: Double) {
        guard needsInterior(seatEV: seatEV), let camera, let room else { return }
        interiorCamera = camera
        interior = (seatEV, camera.interiorCorrection(for: room))
    }

    func needsDaylight(stableCheeks: Bool) -> Bool {
        windowLift == nil || (stableCheeks && opening == nil)
    }

    mutating func observeDaylight(camera: Daylight?, room: Daylight?, stableCheeks: Bool = true) {
        guard let camera, let room else { return }
        // Meter the key once, even when a turn delays the two-cheek colour fit.
        if windowLift == nil { windowLift = camera.windowLift(for: room) }
        if stableCheeks, opening == nil { opening = camera.correction(for: room) }
    }

    struct Fit: Equatable {
        var source = SIMD3<Float>.zero
        var destination = SIMD3<Float>.zero
        var join = SIMD2<Float>(repeating: DarkMaterial.limit)
        var shoulder: Float = 0
        var daylight = SIMD4<Float>.zero
        static let neutral = Fit()
    }

    // The relative ISP pedestal never grades the room. This is the actual
    // positive displacement of the visible material at its measured P1, in codes.
    var blackOffset: Float { 255 * max(0, value.destination.y - value.source.y) }
    private(set) var anchor: Float?
    private var refusedLift = false

    mutating func clearBlack() {
        refusedLift = false
        anchor = nil
        target.source = .zero
        target.destination = .zero
        value.source = .zero
        value.destination = .zero
    }

    private(set) var cameraWhite: Float?
    private var whiteSamples = [Float]()
    private var target = Fit.neutral
    private var sampled = false
    var needsRoomWhite: Bool { !sampled && cameraWhite != nil }
    private(set) var value = Fit.neutral

    mutating func startRoom(from previous: Self) {
        self = Self()
        cameraWhite = previous.cameraWhite
        interiorCamera = previous.interiorCamera
    }

    mutating func observeBlack(presenter: DarkMaterial?, material: DarkMaterial?) {
        if let presenter, let material {
            let s = material.tail, d = presenter.tail
            // Hold the fitted curve in steady incident light. A later material
            // clearly lighter than the held lift vetoes it, with 2-code hysteresis
            // so sub-code sensor jitter never permanently disables lift.
            if value.source != .zero {
                let supportedLift = d.y - max(s.y, value.source.y)
                if blackOffset > 0 && supportedLift + 2.0 / 255.0 < blackOffset / 255 {
                    clearBlack()
                    refusedLift = true
                }
                return
            }
            // Overlapping dark tails cannot establish which material is darker.
            if d.y > s.y && (refusedLift || d.x <= s.z) { return }
            // A sunlit room whose darkest surface sits above the dark-material threshold
            // has no black object to match against dark clothing; never crush its shadows.
            if d.y < s.y && s.y > DarkMaterial.limit { return }
            anchor = d.y
            // The darkest percentile of a small patch can fall on a single
            // quantization plateau. Map that plateau once, at its measured P1.
            let resolved = s.x < s.y && s.y < s.z
            target.source = resolved ? s : SIMD3(repeating: s.y)
            var dest = resolved ? SIMD3(d.x, d.y, max(d.z, d.y + s.z - s.y, d.x + s.z - s.x)) : SIMD3(repeating: d.y)
            // Keep the broad room tail clear of the presenter's measured black
            // texture. A single dark surface must not crush a larger area.
            if let population = material.population {
                let shift = min(0, dest.z - target.source.z)
                let allowed = min(0, d.z - population.x)
                if shift < allowed { dest += SIMD3(repeating: allowed - shift) }
            }
            // A population guard may spare detail; it cannot authorize a
            // positive black displacement beyond the measured garment gap.
            dest.y = min(dest.y, max(s.y, d.y))
            dest.x = min(dest.x, dest.y)
            target.destination = dest
            let upperShift = dest.z - target.source.z
            if upperShift < 0 {
                // Keep black-point compensation strictly inside the shadow toe so
                // dark clothing never darkens a room's walls, wood or foliage.
                let lower = target.source.z
                target.join = SIMD2(lower, max(DarkMaterial.limit, lower + 1 / 255))
            } else {
                target.join = SIMD2(target.source.z, max(DarkMaterial.limit, dest.z + 1 / 255))
            }
        } else {
            // A temporary presenter occlusion (e.g. raising a hand/mug) clears
            // the current fit without permanently banning future black-level fits.
            anchor = nil
            target.source = .zero
        }
        if target.source == .zero || value.source == .zero {
            value.source = target.source
            value.destination = target.source == .zero ? .zero : target.destination
            target.destination = value.destination
            value.join = target.join
        }
    }

    mutating func interruptWhiteOpening() { whiteSamples.removeAll() }

    mutating func observeCameraWhite(_ camera: Range?) {
        guard cameraWhite == nil else { return }
        guard let camera, camera.middle > 3 * camera.black, camera.white - camera.middle > 0.08,
              camera.white > 0.78, camera.white < 0.95 else { interruptWhiteOpening(); return }
        whiteSamples.append(camera.white)
        if whiteSamples.count > 5 { whiteSamples.removeFirst() }
        guard whiteSamples.count == 5 else { return }
        let sorted = whiteSamples.sorted()
        if log2(sorted[4]/sorted[0]) <= 1.0/8 { cameraWhite = sorted[2] }
    }

    mutating func observeWhite(room: Range?) {
        guard !sampled, let cameraWhite, let room else { return }
        var shoulder: Float = 0
        if room.white > cameraWhite {
            shoulder = min(1, 1 / (cameraWhite - 0.5) - 1 / (room.white - 0.5))
        }
        value.shoulder = shoulder
        target.shoulder = shoulder
        sampled = true
    }

    mutating func step(_ elapsed: Double, daylight: Double = 1, validFrame: Bool = true) {
        // Motion pauses new readings, but a settled daylight target must
        // finish its transition even when the presenter starts moving.
        if windowLift != nil || interior != nil {
            var fit = opening ?? .zero
            // Positive y rolls off bright windows, negative y opens dim ones.
            if let windowLift, windowLift > 0 { fit.y = -windowLift }
            let goal = fit * Float(daylight) + (interior?.fit ?? .zero) * Float(1 - daylight)
            value.daylight += (goal - value.daylight) * Float(-expm1(-max(0, elapsed) / 0.45))
            if simd_abs(value.daylight - goal).max() < 0.0005 { value.daylight = goal }
        }
        guard validFrame else { return }
        let blend = Float(-expm1(-max(0, elapsed) / 4))
        value.source += (target.source - value.source) * blend
        value.destination += (target.destination - value.destination) * blend
        value.join += (target.join - value.join) * blend
        value.shoulder += (target.shoulder - value.shoulder) * blend
        if abs(target.shoulder - value.shoulder) < 0.001 { value.shoulder = target.shoulder }
    }

    // Both implementations evaluate the same piecewise-linear curve in
    // display Y′. Multiplying encoded RGB by a common factor maps Y′ exactly.
    static let shader = """
    float roomEncode(float x) {
        return x <= 0.0031308 ? 12.92*x : 1.055*pow(x, 1.0/2.4)-0.055;
    }
    float roomDecode(float x) {
        return x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055, 2.4);
    }
    vec3 roomToneRGB(vec3 rgb, vec3 s, vec3 d, vec2 join, float shoulder, vec4 look) {
        // Leave the measured garment toe and diffuse white to the dedicated
        // fits when available. Taper the colour correction at either end.
        if (dot(look, look) > 0.0) {
            vec3 e = vec3(roomEncode(rgb.r), roomEncode(rgb.g), roomEncode(rgb.b));
            float luma = clamp(dot(e, vec3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
            float lift = s.z > 0.0 ? 0.0 : look.x * (1.0 - luma) * (1.0 - luma);
            float roll = shoulder > 0.0 ? 0.0 : max(look.y, 0.0) * luma * luma;
            vec3 tint = vec3(1.0, -0.1963, -1.0) * (4.0 * luma * (1.0 - luma) * look.w);
            e = max(vec3(0.0), mix(e, vec3(luma), look.z) + vec3(lift - roll) + tint);
            if (look.y < 0.0) {
                // x + k*x*(1-x^3) is monotone for k < 1/3 and fixes white.
                vec3 headroom = max(vec3(0.0), vec3(1.0) - e*e*e);
                e += (-look.y * smoothstep(0.08, 0.25, luma)) * e * headroom;
            }
            rgb = vec3(roomDecode(e.r), roomDecode(e.g), roomDecode(e.b));
        }
        float end = join.y;
        if (s.z > 0.0) {
            vec3 e = vec3(roomEncode(rgb.r), roomEncode(rgb.g), roomEncode(rgb.b));
            float y = dot(e, vec3(0.2126, 0.7152, 0.0722));
            if (y < end) {
                float outY = 0.0;
                if (y < s.x) outY = s.x > 0.000001 ? y * d.x / s.x : d.x;
                else if (y < s.y) outY = mix(d.x, d.y, (y-s.x)/max(s.y-s.x, 0.000001));
                else if (y < s.z) outY = mix(d.y, d.z, (y-s.y)/max(s.z-s.y, 0.000001));
                else {
                    float fade = clamp((y-join.x)/max(end-join.x, 0.000001), 0.0, 1.0);
                    outY = y + (d.z-s.z)*(1.0-fade);
                }
                if (outY > y) {
                    // Lifting blacks: blend additive pedestal near zero so near-black
                    // tinted pixels never suffer huge multiplicative chroma blowup,
                    // and pure black (y == 0) lifts cleanly when s.x == 0 && d.x > 0.
                    float addShare = 1.0 - smoothstep(0.008, 0.035, y);
                    vec3 mulE = y > 0.00001 ? e * (outY / y) : vec3(outY);
                    vec3 addE = e + vec3(outY - y);
                    e = mix(mulE, addE, addShare);
                } else if (y > 0.00001) {
                    e *= outY / y;
                }
                e = clamp(e, vec3(0.0), vec3(1.0));
                rgb = vec3(roomDecode(e.r), roomDecode(e.g), roomDecode(e.b));
            }
        }
        float y = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
        float h = max(0.0, y - 0.5);
        return rgb * (1.0 - (shoulder*h*h) / max(y * (1.0 + shoulder*h), 0.000001));
    }

    """
    private static let kernel = CIColorKernel(source: shader + """
    kernel vec4 roomTone(__sample s, vec3 source, vec3 dest, vec2 join, float shoulder, vec4 look) {
        return vec4(roomToneRGB(s.rgb / max(s.a, 0.0005), source, dest, join, shoulder, look) * s.a, s.a);
    }
    """)

    func apply(_ image: CIImage) -> CIImage {
        guard value.source != .zero || value.shoulder != 0 || value.daylight != .zero, let kernel = Self.kernel else { return image }
        func vector(_ v: SIMD3<Float>) -> CIVector {
            CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z))
        }
        let fit = value.daylight
        let look = CIVector(x: CGFloat(fit.x), y: CGFloat(fit.y), z: CGFloat(fit.z), w: CGFloat(fit.w))
        return kernel.apply(extent: image.extent, arguments: [image, vector(value.source),
                                                               vector(value.destination),
                                                               CIVector(x: CGFloat(value.join.x), y: CGFloat(value.join.y)), value.shoulder, look]) ?? image
    }
}

/// This state follows the capture across room switches. A changed room or
/// rounded control value is reported on the next one-second capture tick.
struct RoomToneLog {
    private var lastTime = -Double.infinity
    private var lastLine = ""

    mutating func update(at time: Double, line: @autoclosure () -> String) -> String? {
        guard time < lastTime || time - lastTime >= 1 else { return nil }
        lastTime = time
        let current = line()
        guard current != lastLine else { return nil }
        lastLine = current
        return current
    }
}
