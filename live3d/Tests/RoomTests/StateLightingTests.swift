import Foundation
import CoreImage
import Testing
@testable import LiveSplat

struct StateLightingTests {
    @Test func tintCacheIgnoresSensorJitterButRespondsToAccumulatedDrift() {
        let mix = StateMix()
        mix.fixtures = [.init(name: "lamp", at: 0, level: 1, mired: 200, baked: nil, sun: false, lit: true)]
        mix.mNow = [1e6 / 4956]
        mix.camNow = 200
        mix.camWant = 200
        let heldKey = mix.key
        for kelvin in [4955.0, 4953, 4951, 4949, 4947, 4945] {
            mix.mWant = [1e6 / kelvin]
            #expect(mix.still)
            #expect(mix.key == heldKey)
        }
        mix.mWant = [1e6 / 4943]
        #expect(!mix.still)
        mix.mWant = mix.mNow
        mix.camWant = 200.4
        #expect(mix.still)
        mix.camWant = 200.6
        #expect(!mix.still)
    }

    @Test func exposureAndTintEaseAtTheSameSpeedAcrossFrameRates() {
        for fps in [15, 24, 30, 60] {
            let fade = LightFade(seconds: 1 / Double(fps))
            var mid = 0.0, value = 0.0
            for _ in 0..<fps {
                let next = fade.advance(value, toward: 1, midpoint: &mid)
                #expect(next > value && next < 1)
                if value == 0 { #expect(next < 0.006) }
                value = next
            }
            let t = 1.0 / 0.65
            #expect(abs(value - (1 - (1 + t) * exp(-t))) < 1e-10)
            let reversed = LightFade(seconds: 2).advance(value, toward: 0, midpoint: &mid)
            #expect(reversed < value && reversed > value * 0.98)
        }
    }

    @Test func windowLightSettlesWithoutOvershootAtDifferentFrameRates() {
        for fps in [15, 24, 30, 60] {
            let fade = LightFade(seconds: 1 / Double(fps), windowLight: true)
            var value = 0.0, midpoint = 0.0
            for _ in 0..<fps {
                let next = fade.advance(value, toward: 1, midpoint: &midpoint)
                #expect(next >= value && next <= 1)
                value = next
            }
            #expect(value > 0.90 && value < 0.95)
        }
    }

    @Test func windowExposureRequiresCorroborationAndPrefersAuthoredLight() throws {
        let mix = StateMix()
        mix.fixtures = ["window", "lamp"].enumerated().map { i, name in
            .init(name: name, at: i, level: 1, mired: 250, baked: nil, sun: false, lit: true)
        }
        let states: [String: [String: [String: Double]]] = [
            "day": ["window": ["level": 1]],
            "blue hour": ["window": ["level": 0.1]],
            "night": ["lamp": ["level": 1]]
        ]
        mix.states = try #require(mix.decodeRecipes(["states": states, "hdr_glass": 4.0],
            mean: [0.3, 0.1], col: [[1,1,1], [1,1,1]]))
        func left(_ key: Double = -0.72, kelvin: Double = 4600, visible: Bool = true) -> [CGFloat]? {
            mix.windowExposure(rim: -1, key: key, kelvin: kelvin) { !$0 && visible }?.level
        }
        #expect(left() == [1, 0])
        #expect(left(0.72) == nil)
        #expect(left(-0.01) == nil)
        #expect(left(kelvin: 3000) == nil)
        #expect(left(visible: false) == nil)
        let dusk = try #require(mix.states["blue hour"])
        let day = try #require(mix.states["day"])
        let seen = LightSeen(lux: 59, roomK: 4588, side: -0.4, sunAlt: -2)
        let lit = mix.photoInterior(dusk, seen: seen, opening: day)
        #expect(lit.level[0] > dusk.level[0] && lit.level[0] < 0.2)
        #expect(lit.cam == dusk.cam && lit.mired[0] == dusk.mired[0])
        #expect(mix.photoInterior(dusk, seen: seen).level[0] == dusk.level[0])
        mix.states["window light"] = .init(level: [0.8, 0.1], mired: [160, 200], cam: 170)
        #expect(left() == [0.8, 0.1])
        mix.forced = "night"
        #expect(left() == nil)
    }

    @Test func skyOnlyDisambiguatesAWeakWindowOnTheSameSide() throws {
        let mix = StateMix()
        mix.fixtures = ["window", "lamp", "sky"].enumerated().map { i, name in
            .init(name: name, at: i, level: 1, mired: 250, baked: nil, sun: false, lit: true)
        }
        let states: [String: [String: [String: Double]]] = [
            "day": ["window": ["level": 1]],
            "blue hour": ["window": ["level": 0.04], "sky": ["level": 1]],
            "night": ["lamp": ["level": 1], "sky": ["level": 0.25]]
        ]
        let mean: [CGFloat] = [0.26, 0.10, 0.002]
        mix.states = try #require(mix.decodeRecipes(["states": states, "seg_map": [:] as [String: Any]],
            mean: mean, col: Array(repeating: [1,1,1], count: 3)))
        func source(_ x: Double) -> SeatSource {
            SeatSource(direction: CGPoint(x: x, y: 0), kind: "area")
        }
        mix.fixtures[0].source = source(-0.11)
        mix.fixtures[2].source = source(-0.68)
        #expect(mix.orientationKey(mean: mean) == -0.68)
        let key = try #require(mix.authoredDayKey(mean: mean))
        #expect(abs(key + 0.11) < 0.001)
        mix.fixtures[2].source = source(0.68)
        #expect(mix.orientationKey(mean: mean) == key)
        mix.fixtures[0].source = source(-0.55)
        #expect(mix.orientationKey(mean: mean) == mix.authoredDayKey(mean: mean))
    }

    @Test func diffuseFillUsesVisiblePaleWallsEvenWithoutCheeks() throws {
        let grid = RoomTone.Range.grid
        let torso = CGRect(x: 0, y: 0, width: 64, height: grid.height)
        let mask = CIImage.white.cropped(to: torso).composited(over: CIImage.black.cropped(to: grid))
        let context = CIContext()
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        func surface(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) throws -> CIImage {
            let color = try #require(CIColor(red: r, green: g, blue: b, colorSpace: srgb))
            return CIImage(color: color).cropped(to: grid)
        }
        let pale = try surface(0.84, 0.84, 0.84)
        let colored = try surface(0.92, 0.81, 0.77)
        func fill(wall: CIImage, shirt: CIImage) throws -> Double {
            let frame = shirt.cropped(to: torso).composited(over: wall)
            let reading = try #require(RoomTone.Daylight(image: frame, excluding: mask, context: context))
            return reading.diffuseFill
        }
        let diffuse = try fill(wall: pale, shirt: .black)
        #expect(diffuse > 0.99)
        #expect(try fill(wall: pale, shirt: colored) == diffuse)
        for wall in [CIImage.black.cropped(to: grid), CIImage.white.cropped(to: grid), colored] {
            #expect(try fill(wall: wall, shirt: pale) == 0)
        }

        var light = RoomRealism.FrontLight()
        light.step(face: nil, kelvin: nil, seconds: 0.033, diffuse: diffuse)
        #expect(light.value.y > 0 && light.value.y < 0.1)
        light.step(face: nil, kelvin: nil, seconds: 6, diffuse: diffuse)
        #expect(light.value == SIMD3(repeating: diffuse))
    }

    @Test func frontLightRespondsToCheeksEvenWhenTheLidSensorMissesTheLight() {
        var light = RoomRealism.FrontLight()
        let bright = RoomMatch.Face(luminance: 0.39, side: -0.04)
        light.step(face: bright, kelvin: 2870, seconds: 0.033)
        #expect(light.value.y > 0 && light.value.y < 0.1)
        light.step(face: bright, kelvin: 2870, seconds: 6)
        let warm = light.value
        #expect(warm.x > warm.y && warm.y > warm.z && warm.y > 0.8)
        light.step(face: nil, kelvin: nil, seconds: 2)
        light.step(face: .init(luminance: 0.38, side: 0.02), kelvin: 2880, seconds: 1)
        #expect(light.value == warm)
        light.step(face: .init(luminance: 0.39, side: 0.6), kelvin: 2870, seconds: 6)
        #expect(light.value == .zero)
        light.step(face: bright, kelvin: nil, seconds: 6)
        #expect(light.value.x == light.value.z && light.value.y > 0.8)
        light.step(face: .init(luminance: 0.1, side: 0), kelvin: 2870, seconds: 6)
        #expect(light.value == .zero)
    }

    @Test func frontBounceProtectsGlassAndEmissivePixels() {
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAf.rawValue])
        func sample(_ level: Float, depth: Double, glass: Bool = false, combined: Bool = false,
                    ambient: Double = 0) -> SIMD4<Float> {
            let pixel = SIMD4<Float>(level, level, level, 1)
            let image = CIImage(bitmapData: withUnsafeBytes(of: pixel) { Data($0) }, bytesPerRow: 16,
                                size: CGSize(width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            let lit = RoomRealism.frontBounce(image, lamp: glass && !combined ? .black : image,
                day: combined ? CIImage(color: .white) : nil, depth: RoomRealism.wallDepth(depth),
                light: SIMD3(1.2, 1, 0.8), ambient: SIMD3(repeating: ambient))
            var result = SIMD4<Float>.zero
            context.render(lit, toBitmap: &result, rowBytes: 16, bounds: image.extent,
                           format: .RGBAf, colorSpace: nil)
            return result
        }
        let near = sample(0.12, depth: 1)
        let far = sample(0.12, depth: 5)
        #expect(near.x > near.y && near.y > near.z)
        #expect(near.y > far.y && far.y > 0.12)
        #expect(abs(sample(0.12, depth: 1, glass: true).y - 0.12) < 0.001)
        #expect(abs(sample(0.12, depth: 1, glass: true, combined: true).y - 0.12) < 0.001)
        #expect(abs(sample(0.95, depth: 1).y - 0.95) < 0.001)
        #expect(sample(0, depth: 1).y == 0)
        #expect(sample(0.12, depth: 1, ambient: 2).y > near.y)
        #expect(abs(sample(0.12, depth: 1, glass: true, ambient: 2).y - 0.12) < 0.001)
        #expect(abs(sample(1, depth: 1, ambient: 2).y - 1) < 0.001)
        let ramp = (0...32).map { sample(Float($0) / 32, depth: 1, ambient: 2).y }
        #expect(zip(ramp, ramp.dropFirst()).allSatisfy(<))
    }

    @Test func nightPreservesExteriorAndAdaptsOnlyInterior() throws {
        let mix = StateMix()
        mix.fixtures = ["window", "lamp", "sky"].enumerated().map { i, name in
            .init(name: name, at: i, level: 1, mired: 250, baked: nil, sun: false, lit: true)
        }
        func decode(_ level: Double, glass: Double = 0.25) throws -> StateMix.Recipe {
            let states: [String: [String: [String: Double]]] = [
                "day": ["window": ["level": 1]],
                "blue hour": ["window": ["level": 0.04], "sky": ["level": 1]],
                "night": ["lamp": ["level": 1], "sky": ["level": level]]
            ]
            let json: [String: Any] = ["states": states, "seg_map": ["fractions": ["glass": glass]]]
            let recipes = mix.decodeRecipes(json, mean: [1, 0.2, 0.1], col: Array(repeating: [1,1,1], count: 3))
            return try #require(recipes?["night"])
        }
        let legacy = try decode(0.25)
        #expect(mix.recoverNightView)
        #expect(legacy.level == [0, 1, 0.25])
        let lit = mix.photoInterior(legacy, seen: LightSeen(lux: 300, roomK: 3100, side: 0, sunAlt: -12))
        #expect(lit.level == [0, 1.25, 0.25])
        #expect(lit.mired[1] > legacy.mired[1])
        #expect(lit.mired[2] == legacy.mired[2])
        let original = 1e6 / 4975.0
        mix.fixtures[1] = .init(name: "lamp", at: 1, level: 1, mired: original, baked: 4975, sun: false, lit: true)
        var tower = legacy
        tower.mired[1] = 1e6 / 3800
        let warm = mix.photoInterior(tower, seen: LightSeen(lux: 30, roomK: 3000, side: 0, sunAlt: -12))
        #expect(warm.mired[1] <= original + 35)
        #expect(warm.mired[2] == tower.mired[2])
        let absent = mix.photoInterior(legacy, seen: LightSeen(lux: nil, roomK: nil, side: 0, sunAlt: -12))
        #expect(absent.level == legacy.level)
        let diffuse = mix.photoInterior(tower, seen: LightSeen(lux: nil, roomK: nil, side: 0, sunAlt: -12), diffuse: 1)
        #expect(diffuse.level == [0, 1.5, 0.25])
        #expect(abs(diffuse.mired[1] - original) < 0.001)
        #expect(diffuse.mired[0] == tower.mired[0] && diffuse.mired[2] == tower.mired[2])
        #expect(diffuse.cam == tower.cam)
        #expect(try decode(1).level[2] == 1)
        #expect(!mix.recoverNightView)
        #expect(try decode(0.5).level[2] == 0.5)
        #expect(!mix.recoverNightView)
        #expect(try decode(0.25, glass: 0).level[2] == 0.25)
        #expect(!mix.recoverNightView)
    }

    @Test func brightPhotoOvercastKeepsDaylightWithoutBorrowingTheNightInterior() throws {
        let mix = StateMix()
        mix.fixtures = ["window", "lamp", "sky"].enumerated().map { i, name in
            .init(name: name, at: i, level: 1, mired: PersonLight.neutralM, baked: nil, sun: false, lit: true)
        }
        var states: [String: [String: [String: Double]]] = [
            "day": ["window": ["level": 1, "kelvin": 6504]],
            "overcast": ["window": ["level": 0.7, "kelvin": 7200], "lamp": ["level": 0.7, "kelvin": 3550]],
            "blue hour": ["window": ["level": 0.04], "lamp": ["level": 1], "sky": ["level": 1]],
            "night": ["lamp": ["level": 1, "kelvin": 3550], "sky": ["level": 0.25]]
        ]
        let mean: [CGFloat] = [0.26, 0.10, 0.002]
        let col: [[CGFloat]] = Array(repeating: [1, 1, 1], count: 3)
        mix.states = try #require(mix.decodeRecipes(["states": states, "hdr_glass": 1], mean: mean, col: col))
        mix.applied = ["day": 0.15, "overcast": 0.85]
        let original = mix.blendedRecipe(count: mean.count)
        #expect(original.level == [0.745, 0.595, 0])

        func overcast(lux: Double? = 959, kelvin: Double? = 6309, altitude: Double = 74) -> StateMix.Recipe? {
            let seen = LightSeen(lux: lux, roomK: kelvin, side: 0, sunAlt: altitude)
            return mix.photoOvercast(seen: seen, mean: mean, col: col)
        }
        mix.interior["overcast"] = try #require(overcast())
        let daylight = mix.blendedRecipe(count: mean.count)
        #expect(daylight.level == [0.745, 0, 0])
        #expect(daylight.mired[0] == original.mired[0])
        #expect(daylight.cam < original.cam)
        #expect(overcast(lux: 523, kelvin: 4398, altitude: 32)?.level[1] == 0)
        let partial = try #require(overcast(lux: 200))
        #expect(abs(partial.level[1] - 0.35) < 0.001)
        #expect(overcast(lux: 80) == nil)
        #expect(overcast(kelvin: 3000) == nil)
        #expect(overcast(kelvin: nil) == nil)
        #expect(overcast(altitude: -12) == nil)
        var desk = LightSeen(lux: 68, roomK: 5556, side: 0, sunAlt: 22)
        #expect(mix.diffuseWindowShade(desk) == 0)
        mix.direction.observe(0.03, at: 0)
        #expect(mix.diffuseWindowShade(desk) == 0.85)
        desk.observedDaylight = true
        #expect(mix.diffuseWindowShade(desk) == 0.85)
        mix.applied = ["day": 1]
        #expect(mix.diffuseWindowShade(desk) == 0)
        mix.applied = ["day": 0.15, "overcast": 0.85]
        desk.observedDaylight = false
        desk.lux = 300
        #expect(mix.diffuseWindowShade(desk) == 0)
        desk.lux = 68
        mix.started = true
        mix.updateDirection(seen: desk, elapsed: 0.5, mean: mean, col: col)
        let warm = mix.diffuseLamp(level: 0.7, mired: 220, camera: 180, kelvin: 3000)
        #expect(warm.0 == 0.7 && warm.1 == 220)
        let neutral = mix.diffuseLamp(level: 0.7, mired: 220, camera: 180, kelvin: 5556)
        #expect(abs(neutral.0 - 0.63455) < 0.00001)
        #expect(neutral.1 == 203)
        mix.mNow = original.mired
        let initialProfile = mix.sharpnessKey
        let initialPlate = mix.key
        mix.stepWindowShade(seconds: 1.0 / 30)
        #expect(mix.windowShade > 0 && mix.windowShade < 0.1)
        #expect(mix.sharpnessKey == initialProfile)
        #expect(mix.key != initialPlate)
        for _ in 0..<90 { mix.stepWindowShade(seconds: 1.0 / 30) }
        #expect(mix.sharpnessKey != initialProfile)
        mix.direction = FaceDirection()
        mix.direction.observe(-0.5, at: 1, stableOpening: true)
        #expect(mix.diffuseWindowShade(desk) == 0)
        #expect(mix.blendedRecipe(count: mean.count, shares: ["blue hour": 1]).level == [0.04, 1, 1])
        #expect(mix.blendedRecipe(count: mean.count, shares: ["night": 1]).level == [0, 1, 0.25])

        states["overcast"]?["camera"] = ["kelvin": 5600]
        mix.interior.removeAll()
        mix.states = try #require(mix.decodeRecipes(["states": states, "hdr_glass": 1], mean: mean, col: col))
        #expect(overcast() == nil)
        #expect(mix.blendedRecipe(count: mean.count).level == original.level)
        mix.resetCamera()
        #expect(mix.windowShade == 0)
    }

    @Test func photographicWindowKeepsTheOutsideWhenCheeksLock() throws {
        let mix = StateMix()
        mix.fixtures = ["window", "lamp", "sky"].enumerated().map { i, name in
            .init(name: name, at: i, level: 1, mired: 200, baked: nil, sun: false, lit: true,
                  source: SeatSource(direction: CGPoint(x: i == 1 ? 0.3 : -0.72, y: 0), kind: i == 1 ? "point" : "area"))
        }
        let states: [String: [String: [String: Double]]] = [
            "day": ["window": ["level": 1]],
            "overcast": ["window": ["level": 0.7], "lamp": ["level": 0.7]],
            "blue hour": ["window": ["level": 0.04], "sky": ["level": 1]],
            "night": ["lamp": ["level": 1], "sky": ["level": 0.25]]
        ]
        let mean: [CGFloat] = [0.26, 0.1, 0.002]
        let col: [[CGFloat]] = Array(repeating: [1, 1, 1], count: 3)
        mix.states = try #require(mix.decodeRecipes(["states": states, "hdr_glass": 1], mean: mean, col: col))
        mix.direction.observe(-0.79, at: 1, stableOpening: true)
        let seen = LightSeen(lux: 43, roomK: 6100, side: -0.79, sunAlt: 20)
        mix.applied = ["overcast": 1]
        mix.updateDirection(seen: seen, elapsed: 0.5, mean: mean, col: col)
        #expect(mix.targetRecipe?.level == [1, 0, 0])
        mix.applied = ["blue hour": 1]
        func window(_ light: Float?, kelvin: Double = 6100, altitude: Double = -3) -> [CGFloat]? {
            let dusk = LightSeen(lux: 43, roomK: kelvin, side: -0.79, sunAlt: altitude)
            mix.updateDirection(seen: dusk, elapsed: 0.5, mean: mean, col: col, backgroundUpperMid: light)
            return mix.targetRecipe?.level
        }
        #expect(window(nil) == [0.04, 0, 1])
        #expect(window(0.8, kelvin: 3100) == [0.04, 0, 1])
        #expect(window(0.8, altitude: -6) == [0.04, 0, 1])
        #expect(window(0.8, altitude: -4) == [0.52, 0, 0.5])
        #expect(window(0.8) == [1, 0, 0])
        let day = mix.blendedRecipe(count: mean.count, shares: ["day": 1])
        #expect(mix.targetRecipe?.cam == day.cam)
        #expect(mix.targetRecipe?.mired == day.mired)
        mix.applied = ["night": 1]
        #expect(window(0.8, altitude: -12) == [0, 1, 0.25])
    }

    @Test func nightDetailKeepsShadowOrderingAndBrightReflections() {
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAf.rawValue])
        func sample(_ level: Float) -> Float {
            let pixel = SIMD4<Float>(level, level, level, 1)
            let image = CIImage(bitmapData: withUnsafeBytes(of: pixel) { Data($0) }, bytesPerRow: 16,
                                size: CGSize(width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            let view = RoomRealism.nightView(image, day: CIImage(color: .white), lamp: .black, mask: nil,
                                            boost: 1, exposure: 1, daylight: 0, lampLevel: 1)
            var result = SIMD4<Float>.zero
            context.render(view, toBitmap: &result, rowBytes: 16, bounds: image.extent,
                           format: .RGBAf, colorSpace: nil)
            return result.y
        }
        let dark = sample(0)
        #expect(dark > 0 && dark < 0.025)
        #expect(sample(0.01) - dark >= 0.005)
        #expect(abs(sample(0.5) - 0.5) < 0.001)
    }

    @Test func nightDetailFilterBuilds() {
        let input = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        let view = RoomRealism.nightView(input, day: CIImage(color: .white), lamp: input,
                                         mask: nil, boost: 1, exposure: 1, daylight: 0, lampLevel: 1)
        #expect(view !== input)
        #expect(view.extent == input.extent)
    }

    // Authored recipe names from Oak Study, Reading Room and Green Den.
    private let oak = ["day", "overcast", "blue hour", "night", "hard sun left", "hard sun right"]
    private let reading = ["day", "overcast", "night"]
    private let den = ["day", "evening"]

    private func bench(lux: Double?, roomK: Double?, side: Double, sunAlt: Double) -> LightSeen {
        let mix = StateMix()
        mix.test["STATE_LUX"] = lux
        mix.test["STATE_K"] = roomK
        mix.test["STATE_SIDE"] = side
        mix.test["STATE_ALT"] = sunAlt
        _ = mix.seen(at: 0, solarAltitude: 0)
        for time in 1...10 { _ = mix.seen(at: Double(time), solarAltitude: 0) }
        return mix.seen(at: 10, solarAltitude: 0)
    }

    @Test func cameraAndAmbientDaylightCanOutweighClock() {
        let side = LightSeen(lux: 59, roomK: 4588, side: 0, sunAlt: -21)
        let bulb = LightSeen(lux: 14, roomK: 2917, side: 0, sunAlt: -22)
        let diffuse = LightSeen(lux: 959, roomK: 6309, side: 0, sunAlt: -21)
        #expect(StateRule.observedDaylight(side, window: true, brightRoom: false))
        #expect(!StateRule.observedDaylight(side, window: false, brightRoom: true))
        #expect(StateRule.observedDaylight(side, window: false, brightRoom: false, lateralOpening: true))
        #expect(!StateRule.observedDaylight(bulb, window: false, brightRoom: false, lateralOpening: true))
        let monitor = LightSeen(lux: 12, roomK: 6500, side: 0, sunAlt: -21)
        #expect(!StateRule.observedDaylight(monitor, window: false, brightRoom: false, lateralOpening: true))
        #expect(StateRule.observedDaylight(monitor, window: false, brightRoom: true, lateralOpening: true))
        let shadow = LightSeen(lux: 8, roomK: 5600, side: 0, sunAlt: -21)
        #expect(StateRule.observedDaylight(shadow, window: false, brightRoom: true, lateralOpening: true))
        #expect(!StateRule.observedDaylight(bulb, window: true, brightRoom: true))
        #expect(StateRule.observedDaylight(diffuse, window: false, brightRoom: true))
        #expect(!StateRule.observedDaylight(diffuse, window: false, brightRoom: false))
        var measured = diffuse
        measured.observedDaylight = true
        let late = StateRule.shares(measured, available: oak)
        #expect(late["night"] == nil)
        #expect(measured.daylight == 1)
        measured.sunAlt = 74
        #expect(StateRule.shares(measured, available: oak) == late)
    }

    @Test func daylightEvidenceControlsTheWholeRecipeAtOppositeHours() {
        let names = ["clear midday", "day", "overcast", "golden hour", "night"]
        for lux in [422.0, StateRule.sunLuxFull] {
            var daylight = LightSeen(lux: lux, roomK: 4682, side: 0, sunAlt: 64)
            daylight.observedDaylight = true
            var late = daylight
            late.sunAlt = -22
            #expect(StateRule.shares(daylight, available: names) == StateRule.shares(late, available: names))
            late.observedDaylight = false
            #expect(StateRule.shares(late, available: names)["night"] == 1)
        }
    }

    @Test func firstBrightCameraFrameCanCorroborateDaylightWithoutAdmittingTone() {
        let matte = (0..<(32 * 18)).map { (12..<20).contains($0 % 32) ? UInt8(255) : 0 }
        let bright = CaptureLuma.Sample(codes: .init(repeating: 190, count: matte.count), matte: matte, sRGB: false)
        let unknown = CaptureLuma.Sample(codes: bright.codes, matte: matte, sRGB: false, knownTransfer: false)
        let steady = ["AEAverage": 200.0, "AETarget": 200.0, "AWBStable": 1.0]
        var opening = CameraToneOpening()
        opening.observe(bright, metadata: steady, at: 0)
        #expect(opening.brightBackground)
        #expect(!opening.steadyPair)
        #expect(!opening.validFrame)

        let early = LightSeen(lux: 960, roomK: 6300, side: 0, sunAlt: 74)
        var late = LightSeen(lux: 960, roomK: 6300, side: 0, sunAlt: -22)
        late.observedDaylight = StateRule.observedDaylight(late, window: false, brightRoom: opening.brightBackground)
        #expect(late.observedDaylight)
        #expect(StateRule.shares(early, available: oak) == StateRule.shares(late, available: oak))
        var lamp = LightSeen(lux: 14, roomK: 2900, side: 0, sunAlt: -22)
        lamp.observedDaylight = StateRule.observedDaylight(lamp, window: false, brightRoom: opening.brightBackground)
        #expect(StateRule.shares(lamp, available: oak) == ["night": 1])

        for (sample, metadata) in [(bright, ["AWBStable": 0.0]),
                                   (bright, ["AEAverage": 20.0, "AETarget": 200.0]),
                                   (unknown, steady)] {
            var untrusted = CameraToneOpening()
            untrusted.observe(sample, metadata: metadata, at: 0)
            #expect(!untrusted.brightBackground)
        }
        let change = CaptureLuma.Sample(codes: .init(repeating: 225, count: matte.count), matte: matte, sRGB: false)
        opening.observe(change, metadata: steady, at: 1.0 / 30)
        #expect(!opening.brightBackground)
    }

    @Test func dimRoomCrossfadesAtLowSunWithOrWithoutColor() {
        for kelvin: Double? in [4588, nil] {
            var previous = 0.0
            for step in 0...60 {
                let seen = LightSeen(lux: 59, roomK: kelvin, side: 0, sunAlt: Double(step) / 10)
                let mix = StateRule.shares(seen, available: oak)
                let day = mix["overcast", default: 0]
                #expect(day >= previous && day - previous < 0.02)
                #expect(abs(day + mix["blue hour", default: 0] - 1) < 1e-9)
                previous = day
            }
            #expect(previous == 1)
        }
    }

    @Test func twilightScreenLightStaysDim() {
        for altitude in [-4.0, -1.0, -0.5] {
            let dark = bench(lux: 2, roomK: 6500, side: 0, sunAlt: altitude)
            #expect(StateRule.shares(dark, available: oak) == ["blue hour": 1])
        }
    }

    @Test func missingAmbientReadingsFollowTheClockInEachSet() {
        for (names, twilight, night) in [(oak, "blue hour", "night"), (reading, "night", "night"), (den, "evening", "evening")] {
            for (lux, kelvin): (Double?, Double?) in [(nil, nil), (12000, nil), (nil, 3000)] {
                for (altitude, expected): (Double, [String: Double]) in [
                    (35, ["day": 1]), (0, ["day": 0.5, twilight: 0.5]), (-3, [twilight: 1]), (-15, [night: 1])
                ] {
                    let seen = bench(lux: lux, roomK: kelvin, side: 0.9, sunAlt: altitude)
                    #expect(StateRule.shares(seen, available: names) == expected)
                }
            }
        }
    }

    @Test func measuredDaylightCanOutlastComputedSunset() {
        let bright = bench(lux: 600, roomK: 5500, side: 0, sunAlt: -9)
        #expect(StateRule.shares(bright, available: oak) == ["day": 1])
        var deepNight = bright
        deepNight.sunAlt = -15
        #expect(StateRule.shares(deepNight, available: oak) == ["night": 1])
    }

    @Test func morningAtTheLidSelectsAnAuthoredDayState() {
        let morning = bench(lux: 30, roomK: 5957, side: 0.47, sunAlt: 28)
        for (names, expected) in [(oak, "overcast"), (reading, "overcast"), (den, "day")] {
            #expect(StateRule.shares(morning, available: names) == [expected: 1])
        }
    }

    @Test func liveRoomSwitchKeepsEachRoomsDaytimeRecipe() {
        for (names, expected) in [(reading, "overcast"), (oak, "overcast"), (den, "day")] {
            for (lux, k, side) in [(30.0, 5578.0, 0.0), (31, 5573, 0.36), (31, 5573, 0.31)] {
                #expect(StateRule.shares(bench(lux: lux, roomK: k, side: side, sunAlt: 39),
                                         available: names) == [expected: 1])
            }
        }
    }

    @Test func clearSkyPeriodBoundsEvenExtremeRoomReadings() {
        for (names, dimDay, night) in [(oak, "overcast", "night"), (reading, "overcast", "night"), (den, "day", "evening")] {
            for kelvin in [3000.0, 5957] {
                let low = bench(lux: 5, roomK: kelvin, side: 0, sunAlt: 28)
                #expect(StateRule.shares(low, available: names) == [dimDay: 1])
            }
            let bright = bench(lux: 600, roomK: 6000, side: 0.47, sunAlt: -20)
            #expect(StateRule.shares(bright, available: names) == [night: 1])
        }
    }

    @Test func oneHourOfClockErrorBoundsBothSidesOfTheHorizon() {
        let dim = bench(lux: 2, roomK: 6500, side: 0, sunAlt: 15)
        #expect(StateRule.shares(dim, available: oak) == ["overcast": 1])
        let bright = bench(lux: 600, roomK: 5500, side: 0, sunAlt: -15)
        #expect(StateRule.shares(bright, available: oak) == ["night": 1])
        #expect(StateRule.shares(dim, available: ["evening", "overcast"]) == ["overcast": 1])
    }

    @Test func faceDirectionDoesNotChangeTheExteriorPeriod() {
        for side in [-0.47, -0.20, 0, 0.20, 0.47] {
            let seen = bench(lux: nil, roomK: nil, side: side, sunAlt: 28)
            #expect(StateRule.shares(seen, available: oak) == ["day": 1])
        }
    }

    @Test func selectsTheInstalledLamplightRecipeAfterDark() throws {
        let night = bench(lux: 4, roomK: 3400, side: 0, sunAlt: -15)
        let vote = try #require(StateRule.shares(night, available: oak).first { $0.value == 1 })
        #expect(StateRule.recipe(for: vote.key, available: ["day", "evening"]) == "evening")
        #expect(StateRule.recipe(for: vote.key, available: ["day", "night", "evening"]) == "night")
        #expect(StateRule.recipe(for: "blue hour", available: ["day", "night"]) == "night")
        #expect(StateRule.recipe(for: "overcast", available: ["day", "evening"]) == "day")
        #expect(StateRule.recipe(for: vote.key, available: ["day"]) == "day")
    }

    @Test func bakedAndWhitePlatesGiveTheSameSeatReading() throws {
        let mix = StateMix()
        let sourceK = 3500.0
        let source = PersonLight.gain(mired: 1e6 / sourceK)
        let reflectance: [CGFloat] = [0.37, 0.41, 0.35]
        func reading(baked: Double?, color: [CGFloat], level: CGFloat, targetK: Double) -> (Double, Double?) {
            mix.fixtures = [.init(name: "softbox", at: 0, level: level, mired: 1e6 / sourceK,
                                  baked: baked, sun: false, lit: true)]
            let y = 0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2]
            let recipe = StateMix.Recipe(level: [level], mired: [1e6 / targetK], cam: 1e6 / 5200)
            return mix.seatLight(recipe, mean: [y], col: [color.map { $0 / y }])
        }
        let bakedColor = zip(reflectance, source).map { $0 * $1 }
        for target in [sourceK, 4500, 6504] {
            let baked = reading(baked: sourceK, color: bakedColor, level: 0.8, targetK: target)
            let white = reading(baked: nil, color: reflectance, level: 0.8, targetK: target)
            let bakedK = try #require(baked.1)
            let whiteK = try #require(white.1)
            #expect(abs(baked.0 - white.0) < 1e-9)
            #expect(abs(bakedK - whiteK) < 1e-6)
        }
        let dark = reading(baked: sourceK, color: bakedColor, level: 0, targetK: sourceK)
        #expect(dark.0 == 0)
        #expect(dark.1 == nil)
    }
}
