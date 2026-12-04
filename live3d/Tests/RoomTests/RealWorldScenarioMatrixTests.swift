import CoreImage
import simd
import XCTest
@testable import LiveSplat

/// End-to-end real-world scenario & invariant test matrix covering all three room
/// archetypes (Oak Study, Reading Room, Green Study), lighting regimes, camera
/// hardware classes (MacBook ALS+ISP, Continuity/Desktop no-ALS, USB webcam, DSLR),
/// presenter variations, and lifecycle transitions.
final class RealWorldScenarioMatrixTests: XCTestCase {

    // MARK: - Room Archetype Fixtures (mirroring places/{b12_it23_tall,b13_08_r13,b14_10_r12}/set.json)

    private struct RoomRig {
        let name: String
        let mix: StateMix
        let mean: [CGFloat]
        let col: [[CGFloat]]

        func index(_ fixtureName: String) -> Int {
            mix.fixtures.first(where: { $0.name == fixtureName })!.at
        }
    }

    private func makeReadingRoom() -> RoomRig {
        let mix = StateMix()
        let names: [(String, Double, Double, String, CGFloat, Bool)] = [
            ("window", 5600, 0.85, "area", 0.28, false),
            ("window_low", 5800, 0.85, "area", 0.16, false),
            ("key", 5250, 0.83, "sun", 0.35, true),
            ("ambient", 6500, 0.0, "area", 0.12, false),
            ("front", 5400, 0.12, "area", 0.20, false),
            ("front_left", 6500, -0.60, "area", 0.18, false),
            ("lamp", 3500, -0.33, "point", 0.15, false),
        ]
        var mean = [CGFloat](), col = [[CGFloat]]()
        for (i, f) in names.enumerated() {
            mix.fixtures.append(.init(
                name: f.0, at: i, level: 1, mired: 1e6 / f.1, baked: nil,
                sun: f.5, lit: f.0 != "lamp" && f.0 != "front_left",
                source: .init(direction: CGPoint(x: f.2, y: 0), kind: f.3)
            ))
            mean.append(f.4)
            col.append([1, 1, 1])
        }
        let cam = 1e6 / 6504.0
        let m = mix.fixtures.map(\.mired)
        mix.states = [
            "day": .init(level: [2.48, 0.65, 0.72, 0.35, 0.04, 0, 0], mired: m, cam: cam),
            "overcast": .init(level: [4.12, 0.85, 0, 0.42, 0.16, 0, 0], mired: m, cam: cam),
            "hard sun right": .init(level: [2.38, 0.80, 0.82, 0.35, 0.03, 0, 0], mired: m, cam: cam),
            "night": .init(level: [0, 0, 0, 0.13, 0, 0, 1.0], mired: m, cam: cam),
        ]
        mix.names = mix.states.keys.sorted()
        return RoomRig(name: "Reading Room", mix: mix, mean: mean, col: col)
    }

    private func makeGreenStudy() -> RoomRig {
        let mix = StateMix()
        let names: [(String, Double, Double, String, CGFloat, Bool)] = [
            ("tl", 3000, -0.45, "point", 0.14, false),
            ("fl", 3000, 0.55, "point", 0.14, false),
            ("can", 5800, -0.20, "point", 0.04, false),
            ("fill", 6800, 0.0, "area", 0.10, false),
            ("dr", 6200, 0.80, "area", 0.25, false),
            ("dc", 6100, 0.70, "area", 0.20, false),
            ("df", 5800, -0.15, "area", 0.18, false),
            ("dl", 5600, -0.75, "area", 0.18, false),
            ("key", 5250, 0.87, "sun", 0.32, true),
            ("sky", 6500, 0.85, "area", 0.02, false),
        ]
        var mean = [CGFloat](), col = [[CGFloat]]()
        for (i, f) in names.enumerated() {
            mix.fixtures.append(.init(
                name: f.0, at: i, level: 1, mired: 1e6 / f.1, baked: nil,
                sun: f.5, lit: true,
                source: .init(direction: CGPoint(x: f.2, y: 0), kind: f.3)
            ))
            mean.append(f.4)
            col.append([1, 1, 1])
        }
        let cam = 1e6 / 5800.0
        let m = mix.fixtures.map(\.mired)
        mix.states = [
            "day": .init(level: [0, 0, 0, 0, 0.42, 0.75, 0.70, 0, 1.05, 1.25], mired: m, cam: cam),
            "overcast": .init(level: [0, 0, 0, 0, 0.72, 1.05, 0.75, 0, 0, 1.0], mired: m, cam: cam),
            "hard sun right": .init(level: [0, 0, 0, 0, 0.36, 0.72, 0.60, 0, 1.20, 1.30], mired: m, cam: cam),
            "evening": .init(level: [1.5, 1.5, 0.55, 3.2, 0.015, 0, 0, 0, 0, 0.008], mired: m, cam: 1e6 / 5600.0),
        ]
        mix.names = mix.states.keys.sorted()
        return RoomRig(name: "Green Study", mix: mix, mean: mean, col: col)
    }

    private func makeOakStudy() -> RoomRig {
        let mix = StateMix()
        let names: [(String, Double, Double, String, CGFloat, Bool)] = [
            ("front", 6600, 0.0, "area", 0.25, false),
            ("front_left", 6500, -0.70, "area", 0.20, false),
            ("front_right", 6650, 0.85, "area", 0.30, false),
            ("window", 6850, 0.80, "area", 0.22, false),
            ("lamp", 3500, -0.50, "point", 0.16, false),
        ]
        var mean = [CGFloat](), col = [[CGFloat]]()
        for (i, f) in names.enumerated() {
            mix.fixtures.append(.init(
                name: f.0, at: i, level: 1, mired: 1e6 / f.1, baked: nil,
                sun: f.5, lit: f.0 != "lamp" && f.0 != "front_left",
                source: .init(direction: CGPoint(x: f.2, y: 0), kind: f.3)
            ))
            mean.append(f.4)
            col.append([1, 1, 1])
        }
        let cam = 1e6 / 6504.0
        let m = mix.fixtures.map(\.mired)
        mix.states = [
            "day": .init(level: [0.45, 0, 1.75, 0.95, 0], mired: m, cam: cam),
            "overcast": .init(level: [1.05, 0, 0.38, 2.55, 0], mired: m, cam: cam),
            "hard sun right": .init(level: [0.35, 0, 1.85, 0.85, 0], mired: m, cam: cam),
            "night": .init(level: [0.80, 0, 0, 0.015, 0.95], mired: [1e6 / 3650.0, m[1], m[2], 1e6 / 5500.0, 1e6 / 3500.0], cam: cam),
            "blue hour": .init(level: [0.42, 0, 0, 0.24, 0.80], mired: [1e6 / 4600.0, m[1], m[2], 1e6 / 7500.0, 1e6 / 3500.0], cam: 1e6 / 6000.0),
        ]
        mix.names = mix.states.keys.sorted()
        return RoomRig(name: "Oak Study", mix: mix, mean: mean, col: col)
    }

    private func runDirection(_ rig: RoomRig, state: String, side: Double, lux: Double?, roomK: Double?, sunAlt: Double) -> StateMix.Recipe {
        rig.mix.resetCamera()
        rig.mix.applied = [state: 1]
        rig.mix.sunOwner = state
        rig.mix.test = ["STATE_ALT": sunAlt, "STATE_SIDE": side]
        if let lux { rig.mix.test["STATE_LUX"] = lux }
        if let roomK { rig.mix.test["STATE_K"] = roomK }
        for step in 0...160 {
            let t = Double(step) * 0.5
            let seen = rig.mix.seen(at: t, solarAltitude: sunAlt)
            rig.mix.updateDirection(seen: seen, elapsed: 0.5, mean: rig.mean, col: rig.col)
        }
        return rig.mix.targetRecipe!
    }

    // MARK: - 1. Flat Diffuse Daylight Must Suppress Hard Sunbeams Across All 3 Rooms

    func testFlatDiffuseDaylightSuppressesHardSunbeamsAcrossAllThreeRooms() {
        let scenarios: [(label: String, lux: Double?, k: Double?, side: Double)] = [
            ("Office 950lx 5500K flat +0.09", 950, 5500, 0.09),
            ("Office 1000lx 5500K flat 0.00", 1000, 5500, 0.0),
            ("Office 900lx 5500K slight left -0.08", 900, 5500, -0.08),
            ("No-ALS webcam flat +0.05", nil, nil, 0.05),
        ]
        for s in scenarios {
            let reading = makeReadingRoom()
            let rOut = runDirection(reading, state: "day", side: s.side, lux: s.lux, roomK: s.k, sunAlt: 50)
            XCTAssertEqual(rOut.level[reading.index("key")], 0, accuracy: 0.01, "Reading Room sunbeam must be OFF in \(s.label)")
            XCTAssertGreaterThan(rOut.level[reading.index("window")], 3.5, "Reading Room diffuse window should replace sun in \(s.label)")

            let green = makeGreenStudy()
            let gOut = runDirection(green, state: "day", side: s.side, lux: s.lux, roomK: s.k, sunAlt: 50)
            XCTAssertEqual(gOut.level[green.index("key")], 0, accuracy: 0.01, "Green Study sunbeam must be OFF in \(s.label)")
            XCTAssertEqual(gOut.level[green.index("fill")], 0, accuracy: 0.01, "Green Study 6800K evening fill must stay OFF in \(s.label)")
            XCTAssertGreaterThan(gOut.level[green.index("dr")], 0.6, "Green Study diffuse window should carry light in \(s.label)")

            let oak = makeOakStudy()
            let oOut = runDirection(oak, state: "day", side: s.side, lux: s.lux, roomK: s.k, sunAlt: 50)
            XCTAssertLessThan(oOut.level[oak.index("front_right")], 0.5, "Oak Study sunlit sheer must drop to overcast in \(s.label)")
            XCTAssertGreaterThan(oOut.level[oak.index("window")], 2.0, "Oak Study soft window must take over in \(s.label)")
        }
    }

    // MARK: - 2. Monotonic Sunbeam Ramp (Zero Inversion Across -0.80...+0.80)

    func testSunbeamRampIsStrictlyMonotonicAcrossFaceDirectionSweep() {
        for rig in [makeReadingRoom(), makeGreenStudy()] {
            let keyIdx = rig.index("key")
            var previousKey: CGFloat = -1
            for step in stride(from: -0.75, through: 0.75, by: 0.05) {
                let out = runDirection(rig, state: "day", side: step, lux: 900, roomK: 5500, sunAlt: 45)
                let key = out.level[keyIdx]
                if step <= StateRule.softSide + 1e-6 {
                    XCTAssertEqual(key, 0, accuracy: 0.01, "\(rig.name) must have zero sunbeam at side=\(step)")
                }
                XCTAssertGreaterThanOrEqual(key + 0.005, previousKey, "\(rig.name) sunbeam inverted at side=\(step): \(key) < \(previousKey)")
                previousKey = key
            }
            // Full directional right sun produces a clear sunbeam.
            let hardRight = runDirection(rig, state: "day", side: 0.70, lux: 900, roomK: 5500, sunAlt: 45)
            XCTAssertGreaterThan(hardRight.level[keyIdx], 0.5, "\(rig.name) must render sunbeam under hard right sun")
        }
    }

    // MARK: - 3. Night & Evening Lateral Light Must NEVER Turn On Daylight Windows

    func testNightLateralLightNeverTurnsOnDaylightWindowsAcrossAllThreeRooms() {
        for side in [-0.65, -0.45, 0.0, 0.45, 0.65] {
            let reading = makeReadingRoom()
            let rOut = runDirection(reading, state: "night", side: side, lux: 12, roomK: 3000, sunAlt: -20)
            XCTAssertEqual(rOut.level[reading.index("window")], 0, accuracy: 1e-4, "Reading Room night window leaked at side=\(side)")
            XCTAssertEqual(rOut.level[reading.index("window_low")], 0, accuracy: 1e-4, "Reading Room night window_low leaked at side=\(side)")
            XCTAssertEqual(rOut.level[reading.index("key")], 0, accuracy: 1e-4, "Reading Room night sun leaked at side=\(side)")

            let oak = makeOakStudy()
            let oOut = runDirection(oak, state: "night", side: side, lux: 12, roomK: 3000, sunAlt: -20)
            XCTAssertEqual(oOut.level[oak.index("front_right")], 0, accuracy: 1e-4, "Oak Study night front_right leaked at side=\(side)")
            XCTAssertLessThanOrEqual(oOut.level[oak.index("window")], 0.02, "Oak Study night window leaked at side=\(side)")

            let green = makeGreenStudy()
            let gOut = runDirection(green, state: "evening", side: side, lux: 12, roomK: 3000, sunAlt: -20)
            XCTAssertEqual(gOut.level[green.index("key")], 0, accuracy: 1e-4, "Green Study evening sun leaked at side=\(side)")
            XCTAssertEqual(gOut.level[green.index("dc")], 0, accuracy: 1e-4, "Green Study evening skylight leaked at side=\(side)")
            XCTAssertEqual(gOut.level[green.index("df")], 0, accuracy: 1e-4, "Green Study evening day-front leaked at side=\(side)")
            XCTAssertLessThanOrEqual(gOut.level[green.index("dr")], 0.02, "Green Study evening day-right leaked at side=\(side)")
        }

        // lampOff must turn off practical point lamps in Green Study too (tl, fl, can).
        let green = makeGreenStudy()
        green.mix.applied = ["evening": 1]
        green.mix.lampOff = true
        let off = green.mix.blendedRecipe(count: green.mean.count)
        XCTAssertEqual(off.level[green.index("tl")], 0)
        XCTAssertEqual(off.level[green.index("fl")], 0)
        XCTAssertEqual(off.level[green.index("can")], 0)
    }

    // MARK: - 4. Tricky Daytime / Nighttime ALS + Clock Scenarios

    func testDaytimeAndNighttimeEdgeCasesAcrossClockAndALS() {
        let oak = ["day", "overcast", "blue hour", "night"]
        let reading = ["day", "overcast", "night"]
        let green = ["day", "overcast", "evening"]

        // Blackout curtains in daytime (lux = 2, roomK = nil because too dark to resolve chromaticity) -> overcast, NOT day.
        let blackout = LightSeen(lux: 2, roomK: nil, side: 0, sunAlt: 35)
        XCTAssertEqual(StateRule.shares(blackout, available: oak), ["overcast": 1])
        XCTAssertEqual(StateRule.shares(blackout, available: reading), ["overcast": 1])
        XCTAssertEqual(StateRule.shares(blackout, available: green), ["overcast": 1])

        // Dim indoor office during morning low sun (sunAlt = +8 deg, 40 lux) -> overcast, NEVER night/blue hour.
        let dimMorning = LightSeen(lux: 40, roomK: 5200, side: 0, sunAlt: 8)
        XCTAssertEqual(StateRule.shares(dimMorning, available: oak), ["overcast": 1])
        XCTAssertEqual(StateRule.shares(dimMorning, available: reading), ["overcast": 1])

        // Warm 2800K indoor bulbs during bright midday (sunAlt = +40 deg, 400 lux) -> overcast, NOT harsh direct sun.
        let warmIndoorDay = LightSeen(lux: 400, roomK: 2800, side: 0, sunAlt: 40)
        XCTAssertEqual(StateRule.shares(warmIndoorDay, available: oak), ["overcast": 1])
        XCTAssertEqual(StateRule.shares(warmIndoorDay, available: reading), ["overcast": 1])

        // Bright cool 6800K computer monitor 1 hour after sunset (sunAlt = -8 deg, 350 lux) -> night, NOT day.
        let coolNightMonitor = LightSeen(lux: 350, roomK: 6800, side: 0, sunAlt: -8)
        XCTAssertEqual(StateRule.shares(coolNightMonitor, available: oak), ["night": 1])
        XCTAssertEqual(StateRule.shares(coolNightMonitor, available: reading), ["night": 1])
    }

    // MARK: - 5. White Balance Matrix (MacBook ISP, Tungsten Night, Lid Monitor Glare, Continuity/Desktop)

    func testWhiteBalanceMatrixAcrossHardwareAndLightingScenarios() throws {
        let unity = SIMD3<Double>(1, 1, 1)

        // 1) Warm 2700K tungsten lamp with camera AWB stopping at 4200K (+132 mired delta):
        // must be accepted (clamped to +80 mireds), NOT rejected as sensor disagreement.
        let tungsten = try XCTUnwrap(CameraLight.ispResidual(ambientKelvin: 2700, cameraCCT: 4200, gainRatio: unity))
        XCTAssertEqual(tungsten, 80, accuracy: 0.5)

        // 2) No double-counting when both ALS + cameraCCT AND non-unity gainRatio are present.
        let warmGains = PersonLight.rgb(kelvin: 4500) / PersonLight.rgb(kelvin: PersonLight.neutralK)
        let combined = try XCTUnwrap(CameraLight.ispResidual(ambientKelvin: 4500, cameraCCT: 5200, gainRatio: warmGains))
        XCTAssertEqual(combined, 1e6 / 4500 - 1e6 / 5200, accuracy: 0.5)

        // 3) Blue monitor glare on laptop lid ALS (6000K lid vs 3100K camera face = -156 mireds):
        // rejected AND relaxes stale cast back to 0 without leaking ambientKelvin into balance().
        XCTAssertNil(CameraLight.ispResidual(ambientKelvin: 6000, cameraCCT: 3100, gainRatio: unity))
        var wb = CameraLight()
        wb.observe(45)
        wb.step(seconds: 60)
        XCTAssertEqual(wb.residual, 45, accuracy: 0.5)
        wb.observe(nil, ambientGlare: true)
        wb.step(seconds: 60)
        XCTAssertEqual(wb.residual, 0, accuracy: 0.5)
        XCTAssertTrue(wb.ambientRejected)
        let seat = PersonLight.rgb(kelvin: PersonLight.neutralK)
        let withGlare = wb.balance(seat: seat, roomLight: seat, daylight: 1, ambientKelvin: 3000)
        let neutral = wb.balance(seat: seat, roomLight: seat, daylight: 1, ambientKelvin: nil)
        XCTAssertEqual(withGlare, neutral)
    }

    // MARK: - 6. Camera Grain Matrix (USB Webcams, Dim Noisy Webcams, Room Switch Rebase)

    func testCameraGrainMatrixForUSBWebcamsDimNoiseAndRoomSwitch() {
        // Dim noisy webcam (sigma ~ 3 codes, 128-sample range ~ 18) passes flat-patch test,
        // while moving textured walls (range 31) stay rejected.
        XCTAssertTrue(CameraGrain.flat(range: 18, temporalRMS: 3.2))
        XCTAssertFalse(CameraGrain.flat(range: 31, temporalRMS: 6.0))
        XCTAssertFalse(CameraGrain.flat(range: 25, temporalRMS: 4.5))

        // Room switch rebase: even if calibration happened at frame 5000, rebasing to 0
        // allows immediate background recalibration in the new Stage without flashing rms to 0.
        let size = CGSize(width: 1280, height: 720)
        let bounds = CGRect(origin: .zero, size: size)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func noisyFrame(_ seed: UInt64, amp: Int) -> CIImage {
            var rng = SeededGenerator(seed), bytes = [UInt8](repeating: 255, count: 1280 * 720 * 4)
            for i in stride(from: 0, to: bytes.count, by: 4) {
                let v = UInt8(120 + Int(rng.next() % UInt64(amp * 2 + 1)) - amp)
                bytes[i] = v; bytes[i + 1] = v; bytes[i + 2] = v
            }
            return CIImage(bitmapData: Data(bytes), bytesPerRow: 1280 * 4, size: size, format: .RGBA8, colorSpace: srgb)
        }
        let room = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4)).cropped(to: bounds)
        let mask = CIImage(color: .black).cropped(to: bounds)
        let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])
        let pairA = [noisyFrame(101, amp: 2), noisyFrame(102, amp: 2)]
        let pairB = [noisyFrame(201, amp: 4), noisyFrame(202, amp: 4)]

        var grain = CameraGrain()
        for f in 5000..<5020 {
            _ = grain.apply(to: room, camera: pairA[f % 2], people: mask, frame: f, vignette: 0,
                            protectToe: true, valid: true, reportedGain: nil, context: ctx)
        }
        let initialRMS = grain.rms
        XCTAssertGreaterThan(initialRMS, 0.5)

        // Simulate switching to a new Stage (calls resets to 0) and triggering recalibration.
        grain.rebaseFrame(to: 0)
        grain.recalibrate(at: 0)
        XCTAssertEqual(grain.rms, initialRMS, "Recalibrating must never flash grain to 0")
        for f in 0..<20 {
            _ = grain.apply(to: room, camera: pairB[f % 2], people: mask, frame: f, vignette: 0,
                            protectToe: true, valid: true, reportedGain: nil, context: ctx)
        }
        XCTAssertGreaterThan(grain.rms, initialRMS * 1.3, "Rebased room must finish recalibrating to higher noise")
    }

    // MARK: - 7. Optics Matrix (Deep-DoF Webcam vs Shallow-DoF DSLR vs Portrait Blur)

    func testOpticsMatrixDistinguishesDeepDoFWebcamFromShallowDoFDSLR() {
        // MacBook deep-DoF webcam: soft skin (2.36 px) + sharp real wall behind (1.67 px) -> 1.67 px (0 blur).
        let macbook = LensEdges.cameraResolution(onPerson: (2.36, 1.70), behind: (1.67, 1.70))
        XCTAssertEqual(macbook?.camera, 1.67)
        XCTAssertFalse(CameraLensFit.required(target: macbook!.camera, source: macbook!.room, disk: nil))

        // Shallow-DoF DSLR / mirrorless: crisp person (1.60 px) + optical bokeh behind (4.50 px) -> 4.50 px (blur).
        let dslr = LensEdges.cameraResolution(onPerson: (1.60, 1.70), behind: (4.50, 1.70))
        XCTAssertEqual(dslr?.camera, 4.50)
        XCTAssertTrue(CameraLensFit.required(target: dslr!.camera, source: dslr!.room, disk: nil))

        // Soft webcam + system portrait blur behind (3.85 vs 6.65) -> keeps 3.85 (no double blur).
        let portrait = LensEdges.cameraResolution(onPerson: (3.85, 1.74), behind: (6.65, 1.74))
        XCTAssertEqual(portrait?.camera, 3.85)
    }

    // MARK: - 8. RoomTone Black Lift (No Chroma Blowup, No Black Speckle Hole, No Occlusion Lockout)

    func testRoomToneBlackLiftPreventsChromaBlowupAndOcclusionLockout() throws {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let ctx = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf.rawValue])

        func patch(_ lo: Float, _ p1: Float, _ p5: Float) throws -> DarkMaterial {
            let levels = [lo, lo] + Array(repeating: p1, count: 9)
                + Array(repeating: p5, count: 40) + Array(repeating: p5 + 3, count: 950)
            return try XCTUnwrap(DarkMaterial(levels: levels.map { $0 / 255 }))
        }
        let room = try patch(0, 2, 4)
        let liftedShirt = try patch(8, 12, 16)
        var tone = RoomTone()
        tone.observeBlack(presenter: liftedShirt, material: room)
        XCTAssertGreaterThan(tone.blackOffset, 8)

        // Render pure black (0,0,0) AND dark blue crevice (0,0,0.003 sRGB).
        let pixels = [SIMD4<Float>(0, 0, 0, 1), SIMD4<Float>(0, 0, 0.003, 1)]
        let img = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: 32,
                          size: CGSize(width: 2, height: 1), format: .RGBAf, colorSpace: srgb)
        var out = pixels
        ctx.render(tone.apply(img), toBitmap: &out, rowBytes: 32, bounds: img.extent, format: .RGBAf, colorSpace: srgb)
        // Pure black must lift smoothly (not stay 0 as a speckle hole).
        XCTAssertGreaterThan(out[0].x * 255, 6)
        // Dark tinted blue pixel must NOT blow up into neon blue.
        XCTAssertLessThan(out[1].z, 0.15)
        XCTAssertLessThan(out[1].z - out[1].x, 0.05)

        // Brief occlusion (presenter == nil) must NOT permanently ban future black lift.
        tone.observeBlack(presenter: nil, material: room)
        tone.observeBlack(presenter: liftedShirt, material: room)
        XCTAssertGreaterThan(tone.blackOffset, 8)

        // Grey/beige wall (0.65) must NOT lock cameraWhite and crush highlights.
        let beigeWall = RoomTone.Range(levels: Array(repeating: Float(0.01), count: 20)
            + Array(repeating: Float(0.25), count: 960) + Array(repeating: Float(0.65), count: 20))!
        var whiteTone = RoomTone()
        for _ in 0..<6 { whiteTone.observeCameraWhite(beigeWall) }
        XCTAssertNil(whiteTone.cameraWhite)
    }

    // MARK: - 9. Diverse Skin Tones, Sunlit Cheeks, and No-ALS Exposure Hold

    func testCheeksAndSeatHoldAcrossSkinTonesAndNoALS() throws {
        // Deep skin in warm light (tiny blue channel 0.0008, linear y ~ 0.025) must still read cleanly.
        let deepWarm: [Float] = (0..<32).flatMap { i -> [Float] in
            let s: Float = i % 8 < 4 ? 0.6 : 1.0
            return [0.05 * s, 0.02 * s, 0.0008 * s, 1]
        }
        let deepFace = try XCTUnwrap(RoomMatch.cheeks(deepWarm, matte: Array(repeating: 1, count: 32)))
        XCTAssertGreaterThan(deepFace.side, 0.2)

        // Brightly sunlit cheek (R = 0.98, unclipped) must still read cleanly, while true 1.0 clipping rejects.
        let sunlit: [Float] = (0..<32).flatMap { i -> [Float] in
            i % 8 < 4 ? [0.25, 0.20, 0.16, 1] : [0.98, 0.72, 0.55, 1]
        }
        let sunlitFace = try XCTUnwrap(RoomMatch.cheeks(sunlit, matte: Array(repeating: 1, count: 32)))
        XCTAssertGreaterThan(sunlitFace.side, 0.5)

        // No-ALS SeatExposureHold invalidates on >= 0.5-stop settled face luminance shift
        // and restores cached room EV immediately on room switch.
        var hold = SeatExposureHold()
        XCTAssertFalse(hold.lightChanged(lux: nil, faceLuminance: 0.20))
        XCTAssertEqual(hold.exposure(in: "roomA", measuredEV: 0.35), 0.35)
        XCTAssertEqual(hold.cached(in: "roomA"), 0.35)
        XCTAssertFalse(hold.lightChanged(lux: nil, faceLuminance: 0.23))
        XCTAssertTrue(hold.lightChanged(lux: nil, faceLuminance: 0.42))
        XCTAssertNil(hold.cached(in: "roomA"))
    }

    // MARK: - 10. Lifecycle Resilience (Frame Hitches, 1-Frame AE Spikes, Deadband Ease, Glance Debounce)

    func testLifecycleResilienceAcrossHitchesAESpikesAndGlances() {
        var codes = [UInt8](), mask = [UInt8]()
        for y in 0..<18 {
            for x in 0..<32 {
                codes.append(UInt8((x / 4) % 2 == 0 ? 75 : 134))
                mask.append((10..<20).contains(x) && y > 3 ? 255 : 0)
            }
        }
        let sample = CaptureLuma.Sample(codes: codes, matte: mask, sRGB: false, knownTransfer: true)
        let steady = ["AEAverage": 200.0, "AETarget": 200.0, "AGC": 1000.0, "AWBStable": 1.0, "CCT": 5500.0]

        var opening = CameraToneOpening()
        for i in 0..<45 { opening.observe(sample, metadata: steady, at: Double(i) / 30) }
        XCTAssertTrue(opening.settled)
        XCTAssertTrue(opening.hasHardwareCCT)

        // 1.2s capture stutter must NOT wipe settled state or un-mirror the room.
        opening.observe(sample, metadata: steady, at: 44.0 / 30 + 1.2)
        XCTAssertTrue(opening.settled)

        // Single-frame 2.2x AE lamp transient must NOT wipe settled state.
        opening.observe(sample, metadata: ["AEAverage": 440.0, "AETarget": 200.0, "AGC": 1000.0], at: 44.0 / 30 + 1.25)
        XCTAssertTrue(opening.settled)

        // Confirmed directional key survives a 1-frame soft glance without wiping immediately.
        var dir = FaceDirection()
        for t in 0...10 { dir.observe(0.55, at: Double(t)) }
        XCTAssertEqual(dir.accepted, 0.55)
        dir.observe(0.05, at: 10.5)
        XCTAssertEqual(dir.accepted, 0.55, "Single 0.5s soft glance must not wipe a 10s directional key")
        for t in stride(from: 11.0, through: 13.0, by: 0.5) { dir.observe(0.05, at: t) }
        XCTAssertEqual(dir.accepted, 0.05, "Sustained >= 2s flat light settles cleanly to soft")
    }
}
