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

        static func coverage(_ people: CIImage?, context: CIContext) -> [UInt8] {
            guard let people else { return [] }
            var mask = [UInt8](repeating: 0, count: Int(grid.width * grid.height))
            context.render(thumbnail(people), toBitmap: &mask, rowBytes: Int(grid.width),
                           bounds: grid, format: .L8, colorSpace: nil)
            return mask
        }

        init?(image: CIImage, excluding people: CIImage? = nil, context: CIContext = ciContext) {
            var pixels = [SIMD4<Float>](repeating: .zero, count: Int(Self.grid.width * Self.grid.height))
            context.render(image, toBitmap: &pixels, rowBytes: Int(Self.grid.width) * 16,
                           bounds: Self.grid, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB))
            let coverage = Self.coverage(people, context: context)
            self.init(levels: pixels.enumerated().compactMap { i, p in
                guard p.w > 0.99, coverage.isEmpty || coverage[i] < 8 else { return nil }
                return simd_dot(SIMD3(p.x, p.y, p.z), SIMD3(0.2126, 0.7152, 0.0722))
            })
        }
    }

    // Measure only the visible background. A shirt, skin tone or a small
    // practical light must not set the room's ambient level or colour.
    struct Ambient {
        let floor, middle, upper: Float
        let warmth: Float?
        private let midRGB, upperRGB: SIMD3<Float>

        init?(pixels: [SIMD3<Float>]) {
            guard pixels.count >= 256 else { return nil }
            var levels = [Float]()
            var casts = [Float]()
            for rgb in pixels {
                let y = simd_dot(rgb, SIMD3(0.2126, 0.7152, 0.0722))
                levels.append(y)
                // Exclude near-black noise, saturated materials and lamps.
                if y > 0.12, y < 0.78, rgb.max() - rgb.min() < 0.65 * y {
                    casts.append((rgb.x - rgb.z) / y)
                }
            }
            levels.sort()
            floor = levels[levels.count / 20]
            middle = levels[levels.count / 2]
            upper = levels[3 * levels.count / 4]
            warmth = casts.count >= pixels.count / 16 ? median(casts) : nil
            var mid = SIMD3<Float>.zero
            var high = SIMD3<Float>.zero
            for channel in 0..<3 {
                let values = pixels.map { $0[channel] }.sorted()
                mid[channel] = Self.linear(values[values.count / 2])
                high[channel] = Self.linear(values[3 * values.count / 4])
            }
            midRGB = mid
            upperRGB = high
        }

        private static func linear(_ x: Float) -> Float {
            x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }

        // Estimate the common exposure deficit of two broad regions. A single
        // bright lamp or a black window cannot set the gain on its own.
        func photoFill(for room: Ambient) -> SIMD4<Float> {
            guard middle < 0.96, room.middle > 0.04, room.upper < 0.96 else { return .zero }
            let midRatio = Self.linear(middle) / Self.linear(room.middle)
            let upperRatio = Self.linear(upper) / Self.linear(room.upper)
            let support = Float(StateRule.ramp(Double(upper), 0.12, 0.28))
            // A dim scene supports roughly half a stop. Reserve a larger
            // correction for a bright surround covering most of the frame.
            let limit = 1.45 + 1.55 * Float(StateRule.ramp(Double(middle), 0.40, 0.68))
            let gain = min(limit, max(1, min(midRatio, upperRatio)))
            var scale = SIMD3<Float>(repeating: gain)
            // Only infer a colour cast when the two quantiles agree. Different
            // materials often have very different ratios in the shadows.
            if max(midRatio, upperRatio) <= 3, room.midRGB.min() > 0.005,
               upperRGB.max() < 0.98, room.upperRGB.max() < 0.98 {
                let mid = midRGB / room.midRGB
                let high = upperRGB / room.upperRGB
                let mismatch = simd_abs(mid / high - 1).max()
                let trust = Float(1 - StateRule.ramp(Double(mismatch), 0.05, 0.30))
                let ratio = (mid + high) * 0.5
                let neutral = (midRatio + upperRatio) * 0.5
                let relative = simd_clamp(ratio / neutral, SIMD3(repeating: 0.8), SIMD3(repeating: 1.25))
                scale *= 1 + (relative - 1) * trust
            }
            let delta = (scale - 1) * support
            return simd_abs(delta).max() < 0.005 ? .zero : SIMD4(delta, 1)
        }

        func correction(for room: Ambient, faceKey: Float) -> SIMD4<Float> {
            // Leave space between the key and the room. Require a broad
            // lit region, and never try to recover a completely black plate.
            let target = min(0.40, faceKey * 0.75, (middle + upper) * 0.42)
            let base = (room.middle + room.upper) * 0.5
            guard upper - floor > 0.12, base > 0.015, target > base else { return .zero }
            // Solve y' = y(1+k)/(1+ky) at the measured level. This preserves
            // white and caps gain in the darkest tones at 2.5x.
            let gain = min(1.5, (target - base) / (base * (1 - target)))
            let toe = min(0.035, max(0, floor - room.floor * (1 + gain))) * min(1, gain)
            var tint: Float = 0
            if let warmth, let other = room.warmth {
                tint = min(0.035, max(-0.035, (warmth - other) * 0.12))
            }
            return SIMD4(gain, toe, tint, 0)
        }
    }

    // Compare displayed photographs, after seat exposure and the room's
    // view transform. Percentiles resist isolated lamps and specular pixels.
    struct Daylight {
        let black, shadow, lowerMid, upperMid, highlight, peak, spread: Float
        let neutralCast: SIMD3<Float>?
        private(set) var subjectBlack: Float?
        let warmth: Float?
        let faceKey: Float?
        let ambient: Ambient?

        // A large, pale, unclipped background supports a diffuse fill even
        // if the presenter turns before a cheek pair can be accepted. Never
        // interpret the displayed colour of a wall as incident lux or CCT.
        var diffuseFill: Double {
            guard let ambient, let warmth, abs(warmth) < 0.12 else { return 0 }
            let broad = StateRule.ramp(Double(ambient.middle), 0.52, 0.81)
            let usable = 1 - StateRule.ramp(Double(ambient.middle), 0.90, 0.98)
            return broad * usable * (1 - StateRule.ramp(Double(abs(warmth)), 0.04, 0.12))
        }

        init?(rgb: [SIMD3<Float>], faceKey: Float? = nil, ambient: Ambient? = nil) {
            self.ambient = ambient
            guard rgb.count >= 256 else { return nil }
            self.faceKey = faceKey
            let y = rgb.map { simd_dot($0, SIMD3(0.2126, 0.7152, 0.0722)) }
            let sorted = y.sorted()
            black = sorted[y.count / 100]
            shadow = sorted[y.count / 20]
            lowerMid = sorted[y.count / 4]
            upperMid = sorted[3 * y.count / 4]
            highlight = sorted[19 * y.count / 20]
            // A narrow strip of sky can occupy less than one row of the
            // 96x54 meter. Require at least eight samples to reject glints.
            peak = sorted[y.count - max(8, y.count / 200)]
            let chroma = rgb.map { $0.max() - $0.min() }
            spread = chroma.sorted()[4 * y.count / 5]
            // Pale, unclipped surfaces provide a weak warm/cool reference.
            var cast = SIMD3<Float>.zero
            var pale = [Float]()
            for i in rgb.indices where y[i] > 0.56 && y[i] < 0.90 && chroma[i] < 0.17 && rgb[i].max() < 0.98 {
                cast += rgb[i] - SIMD3(repeating: y[i])
                pale.append(rgb[i].x - rgb[i].z)
            }
            neutralCast = pale.count >= y.count / 12 ? cast / Float(pale.count) : nil
            warmth = pale.count >= y.count / 12 ? median(pale) : nil
        }

        init?(image: CIImage, face: CGRect? = nil, excluding people: CIImage? = nil, context: CIContext = ciContext) {
            let box = Range.grid
            var rgba = [SIMD4<UInt8>](repeating: .zero, count: Int(box.width * box.height))
            context.render(Range.thumbnail(image), toBitmap: &rgba, rowBytes: Int(box.width) * 4,
                           bounds: box, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            // Vision starts at the lower left, the rendered bitmap at the top.
            // Stay inside the face and exclude isolated reflections.
            let toPixels = CGAffineTransform(a: box.width, b: 0, c: 0, d: -box.height, tx: 0, ty: box.height)
            let inset = face.map { $0.insetBy(dx: $0.width * 0.16, dy: $0.height * 0.16).applying(toPixels) }
            let width = Int(box.width)
            let coverage = Range.coverage(people, context: context)
            var skin = [Float]()
            var opaque = [Float]()
            var rgb = [SIMD3<Float>]()
            for (i, p) in rgba.enumerated() where p.w == 255 {
                let color = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)) / 255
                if coverage.isEmpty || coverage[i] < 8 { rgb.append(color) }
                else if coverage[i] >= 250 {
                    opaque.append(simd_dot(color, SIMD3(0.2126, 0.7152, 0.0722)))
                }
                if let inset, inset.contains(CGPoint(x: CGFloat(i % width) + 0.5, y: CGFloat(i / width) + 0.5)) {
                    skin.append(simd_dot(color, SIMD3(0.2126, 0.7152, 0.0722)))
                }
            }
            self.init(rgb: rgb, faceKey: skin.count >= 24 ? skin.sorted()[9 * skin.count / 10] : nil,
                      ambient: coverage.isEmpty ? nil : Ambient(pixels: rgb))
            if opaque.count >= 256 { subjectBlack = opaque.sorted()[opaque.count / 100] }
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

        private func tint(for room: Daylight) -> Float {
            guard let warmth, let other = room.warmth else { return 0 }
            return min(0.018, max(-0.018, (warmth - other) * 0.30))
        }

        // Bright, diffuse capture against a high-contrast photo. Fit the visible
        // surround before the camera curve is locked. The subject only bounds
        // the black pedestal when both sides of the matte show lifted shadows.
        func photoDayFit(for room: Daylight) -> (look: SIMD4<Float>, light: SIMD4<Float>)? {
            guard let camera = ambient, let plate = room.ambient,
                  let neutralCast, abs(warmth ?? 1) < 0.12,
                  camera.middle > 0.55, camera.middle < 0.96,
                  room.highlight - room.shadow > 0.60, plate.middle > 0.05 else { return nil }
            let mid = plate.middle
            let target = min(0.62, camera.middle * 0.80)
            guard target > mid else { return nil }
            // Solve the same bounded exposure curve as the shader at mid-grey.
            let gain = min(1.6, (target - mid) / (mid * (1 - target)))
            let strength = Float(StateRule.ramp(Double(target - mid), 0, 0.16))
            let common = min(black, subjectBlack ?? 0)
            let floor = min(0.22, 0.85 * common + 0.06 * camera.floor)
            let lift = max(0, floor - room.black * (1 + gain))
            // The top of a pale wall (P95) and bright glass (P99.5) can differ
            // substantially. Bound the quadratic roll by the headroom left
            // after the same midtone gain used in roomToneRGB.
            func exposed(_ y: Float) -> Float {
                y * (1 + gain) / (1 + gain * y)
            }
            let white = exposed(room.highlight)
            let brightGlass = exposed(room.peak)
            let peakBudget = max(0, brightGlass - peak) / (brightGlass * brightGlass)
            let roll = min(0.10, max(0, white - highlight - 0.03), peakBudget)
            let desat = min(0.42, max(0, 1 - spread / max(0.01, room.spread)))
            let offset = room.neutralCast.map { neutralCast - $0 * (1 - desat) } ?? .zero
            let tint = offset * min(0.75, 0.045 / max(0.001, simd_abs(offset).max()))
            return (SIMD4(lift, roll, desat, 0) * strength, SIMD4(tint * strength, gain))
        }

        // A soft, high-key capture has no dark wall from which to copy a
        // black point. Keep the darkest glass within ten display codes of
        // its original level and put most of the correction in the midtones.
        func softLightFit(for room: Daylight) -> SIMD4<Float> {
            // A narrow strip of sky or dark furniture can dominate the tails.
            // Trust the middle half only when even the shadows carry light.
            let narrow = 1 - StateRule.ramp(Double(highlight - shadow), 0.2, 0.5)
            let broad = StateRule.ramp(Double(black), 0.16, 0.21)
                * (1 - StateRule.ramp(Double(upperMid - lowerMid), 0.22, 0.36))
            let confidence = Float(diffuseFill * max(narrow, broad))
            guard confidence > 0, let source = ambient, let plate = room.ambient else { return .zero }
            // A light wall alone cannot establish a raised camera black.
            // The darkest opaque pixels bound how much haze the set can share.
            let common = min(subjectBlack ?? 0, black)
            let limit = min(0.10, max(10.0 / 255, (common - room.black) * 0.6))
            let lift = max(0, min(limit, source.middle / 8 - plate.floor))
            let mids = max(0, min(0.24, source.middle * 0.65 - plate.middle))
            let chroma = max(0, min(0.32, (room.spread - spread) * 2))
            return SIMD4(lift, -mids, chroma, tint(for: room)) * confidence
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
            return SIMD4(lift, roll, desaturation(for: room), tint(for: room))
        }
    }

    private var opening: SIMD4<Float>?
    private var surroundFit: SIMD4<Float>?
    private var photoLight = SIMD4<Float>.zero
    private var plateWarmth: Float?
    private var captureWarmth: Float?

    mutating func observeBackgroundWarmth(_ warmth: Float) {
        // Ignore small changes in the sampled wall as the presenter moves.
        if let captureWarmth, abs(warmth - captureWarmth) < 3.0 / 255 { return }
        captureWarmth = warmth
    }
    private var windowLift: Float?
    private(set) var interiorCamera: Daylight?
    private var interior: (seatEV: Double, fit: SIMD4<Float>, fill: SIMD4<Float>)?
    private var lampTarget: SIMD3<Float>?
    private var lampDelta = SIMD3<Float>.zero
    var lampGain: SIMD3<Float> { 1 + (lampDelta * 32).rounded(.toNearestOrEven) / 32 }

    func needsInterior(seatEV: Double) -> Bool {
        // The measured correction is already in the next room image. Feeding
        // that image back into the meter would toggle the gain on each EV step.
        lampTarget == nil && interior?.seatEV != seatEV
    }

    mutating func observeInterior(camera: Daylight?, room: Daylight?, seatEV: Double,
                                  photoRoom: Bool = false, separateSky: Bool = false) {
        guard needsInterior(seatEV: seatEV), let camera, let room else { return }
        interiorCamera = camera
        // Photo rooms already have a local bounce and a colour-balanced lamp.
        // Fit the visible background once. A whole-frame fit counts the shirt
        // and face and can brighten the windows a second time.
        if photoRoom, let source = camera.ambient, let plate = room.ambient {
            let fill = source.photoFill(for: plate)
            if separateSky {
                lampTarget = SIMD3(fill.x, fill.y, fill.z)
                interior = (seatEV, .zero, .zero)
                return
            }
            let soft = camera.softLightFit(for: room)
            // The measured exposure replaces the generic midtone boost.
            let fit = SIMD4(soft.x, 0, soft.z, 0)
            interior = (seatEV, fit, fill)
            return
        }
        let fit = camera.interiorCorrection(for: room)
        var fill = SIMD4<Float>.zero
        if let key = camera.faceKey, let source = camera.ambient, let plate = room.ambient {
            // A tiny highlight adjustment used to cancel all ambient fill.
            // Subtract the lift already supplied by the highlight curve.
            fill = source.correction(for: plate, faceKey: key)
            if fill.x > 0 {
                let remaining = max(0, fill.x + fit.y)
                fill *= remaining / fill.x
            }
        }
        interior = (seatEV, fit, fill)
    }

    func needsDaylight(stableCheeks: Bool, hasFace: Bool = true) -> Bool {
        if !hasFace { return surroundFit == nil }
        return windowLift == nil || (stableCheeks && opening == nil)
    }

    mutating func observeDaylight(camera: Daylight?, room: Daylight?, stableCheeks: Bool = true,
                                 hasFace: Bool = true, photoRoom: Bool = false) {
        guard let camera, let room else { return }
        let photo = photoRoom ? camera.photoDayFit(for: room) : nil
        if photoRoom {
            plateWarmth = room.warmth
            if let warmth = camera.warmth { observeBackgroundWarmth(warmth) }
        }
        // An early wall reading must not latch the fit before the face settles.
        if surroundFit == nil {
            surroundFit = photo?.look ?? camera.softLightFit(for: room)
            photoLight = photo?.light ?? .zero
        }
        // Meter the key once, even when a turn delays the two-cheek colour fit.
        if hasFace && windowLift == nil { windowLift = camera.windowLift(for: room) }
        if opening == nil && hasFace && stableCheeks {
            let fit = camera.correction(for: room)
            opening = photo?.look ?? (fit == .zero ? camera.softLightFit(for: room) : fit)
            photoLight = photo?.light ?? .zero
        }
    }

    struct Fit: Equatable {
        var source = SIMD3<Float>.zero
        var destination = SIMD3<Float>.zero
        var join = SIMD2<Float>(repeating: DarkMaterial.limit)
        var shoulder: Float = 0
        var daylight = SIMD4<Float>.zero
        var photoLight = SIMD4<Float>.zero
        var fill = SIMD4<Float>.zero
        var harshness: Float = 0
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
        target.harshness = previous.target.harshness
        value.harshness = previous.value.harshness
    }

    mutating func observeHarshness(_ level: Float) {
        guard level.isFinite else { return }
        target.harshness = min(1, max(0, level))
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

    mutating func step(_ elapsed: Double, daylight: Double = 1, validFrame: Bool = true,
                       indoorShare: Float = 0) {
        // Motion pauses new readings, but a settled daylight target must
        // finish its transition even when the presenter starts moving.
        if surroundFit != nil || interior != nil {
            var fit = opening ?? surroundFit ?? .zero
            if indoorShare > 0, let plateWarmth, let captureWarmth {
                // Overcast still uses a daylight plate in a lamp-lit room.
                // Match the visible red-blue gap, accounting for the separate
                // exposure fit. The display curve adds tint to R and removes it from B.
                let difference = captureWarmth - plateWarmth - (photoLight.x - photoLight.z)
                let tint = min(0.06, max(0, difference * 0.5))
                let warmth = Float(StateRule.ramp(Double(captureWarmth), 0, 0.04))
                fit.w += indoorShare * warmth * max(0, tint - fit.w)
            }
            // Positive y rolls off bright windows, negative y opens dim ones.
            if photoLight.w == 0, let windowLift, windowLift > 0 { fit.y = -windowLift }
            let goal = fit * Float(daylight) + (interior?.fit ?? .zero) * Float(1 - daylight)
            let blend = Float(-expm1(-max(0, elapsed) / 0.45))
            let photo = photoLight * Float(daylight)
            value.photoLight += (photo - value.photoLight) * blend
            if simd_abs(value.photoLight - photo).max() < 0.0005 { value.photoLight = photo }
            if let lampTarget {
                lampDelta += (lampTarget * Float(1 - daylight) - lampDelta) * blend
            }
            let fill = (interior?.fill ?? .zero) * Float(1 - daylight)
            value.fill += (fill - value.fill) * blend
            if simd_abs(value.fill - fill).max() < 0.0005 { value.fill = fill }
            value.daylight += (goal - value.daylight) * blend
            if simd_abs(value.daylight - goal).max() < 0.0005 { value.daylight = goal }
        }
        let harshBlend = Float(-expm1(-max(0, elapsed) / 0.55))
        value.harshness += (target.harshness - value.harshness) * harshBlend
        if abs(target.harshness - value.harshness) < 0.002 { value.harshness = target.harshness }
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
    vec3 roomToneRGB(vec3 rgb, vec3 s, vec3 d, vec2 join, float shoulder, vec4 look, vec4 fill, vec4 photo, float harshness) {
        // Leave the measured garment toe and diffuse white to the dedicated
        // fits when available. Taper the colour correction at either end.
        if (fill.w > 0.0) {
            // Scale linear RGB together. A soft shoulder preserves the hue
            // of lights and never darkens existing highlights.
            float peak = max(rgb.r, max(rgb.g, rgb.b));
            vec3 corrected = rgb * (vec3(1.0) + fill.xyz);
            float raised = max(corrected.r, max(corrected.g, corrected.b));
            float excess = max(0.0, raised - 0.78);
            float rolled = min(raised, 0.78) + 0.22 * excess / (0.22 + excess);
            rgb = corrected * min(1.0, max(peak, rolled) / max(raised, 0.000001));
            fill = vec4(0.0);
        }
        if (dot(look, look) > 0.0 || fill.x > 0.0 || photo.w > 0.0) {
            vec3 e = vec3(roomEncode(rgb.r), roomEncode(rgb.g), roomEncode(rgb.b));
            if (fill.x > 0.0) {
                vec3 bounded = clamp(e, vec3(0.0), vec3(1.0));
                e += fill.x * bounded * (1.0 - bounded) / (1.0 + fill.x * bounded);
            }
            float luma = clamp(dot(e, vec3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
            if (photo.w > 0.0) {
                float mapped = luma * (1.0 + photo.w) / (1.0 + photo.w * luma);
                e += vec3(mapped - luma);
                luma = mapped;
            }
            float lift = s.z > 0.0 ? 0.0 : (look.x + fill.y) * (1.0 - luma) * (1.0 - luma);
            float roll = shoulder > 0.0 ? 0.0 : max(look.y, 0.0) * luma * luma;
            vec3 tint = vec3(1.0, -0.1963, -1.0) * (4.0 * luma * (1.0 - luma) * (look.w + fill.z));
            tint += photo.xyz * (4.0 * luma * (1.0 - luma));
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
        rgb = rgb * (1.0 - (shoulder*h*h) / max(y * (1.0 + shoulder*h), 0.000001));
        if (harshness > 0.001) {
            vec3 e = vec3(roomEncode(max(rgb.r, 0.0)), roomEncode(max(rgb.g, 0.0)), roomEncode(max(rgb.b, 0.0)));
            float luma = clamp(dot(e, vec3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
            float pivot = 0.78;
            float mappedY;
            if (luma < pivot) {
                float t = clamp(luma / pivot, 0.0, 1.0);
                mappedY = pivot * pow(t, 1.0 + 0.70 * harshness);
            } else {
                float t = clamp((luma - pivot) / (1.0 - pivot), 0.0, 1.0);
                mappedY = pivot + (1.0 - pivot) * (1.0 - pow(1.0 - t, 1.0 + 1.40 * harshness));
            }
            float scale = luma > 0.0001 ? mappedY / luma : 1.0;
            e = clamp(e * scale, vec3(0.0), vec3(1.0));
            rgb = vec3(roomDecode(e.r), roomDecode(e.g), roomDecode(e.b));
        }
        return rgb;
    }

    """
    private static let kernel = CIColorKernel(source: shader + """
    kernel vec4 roomTone(__sample s, vec3 source, vec3 dest, vec2 join, float shoulder, vec4 look, vec4 fill, vec4 photo, float harshness) {
        return vec4(roomToneRGB(s.rgb / max(s.a, 0.0005), source, dest, join, shoulder, look, fill, photo, harshness) * s.a, s.a);
    }
    """)

    func apply(_ image: CIImage) -> CIImage {
        guard value.source != .zero || value.shoulder != 0 || value.daylight != .zero || value.fill != .zero || value.photoLight != .zero || value.harshness > 0.001, let kernel = Self.kernel else { return image }
        func vector(_ v: SIMD3<Float>) -> CIVector {
            CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z))
        }
        func vector(_ v: SIMD4<Float>) -> CIVector {
            CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z), w: CGFloat(v.w))
        }
        return kernel.apply(extent: image.extent, arguments: [image, vector(value.source),
                                                               vector(value.destination),
                                                               CIVector(x: CGFloat(value.join.x), y: CGFloat(value.join.y)), value.shoulder,
                                                               vector(value.daylight), vector(value.fill), vector(value.photoLight), value.harshness]) ?? image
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
