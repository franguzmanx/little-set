import XCTest
import CoreImage
@testable import LiveSplat

final class RoomToneTests: XCTestCase {
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!

    private func range(_ black: Float, _ mid: Float, _ white: Float) -> RoomTone.Range {
        RoomTone.Range(levels: Array(repeating: black, count: 20)
            + Array(repeating: mid, count: 960) + Array(repeating: white, count: 20))!
    }

    private func windowSamples(tuning: RoomRealism.WindowTuning, shade: Double, labeled: Bool) -> [Float] {
        let energy: [Float] = [0, 0.30, 0.35, 0.60, 1.80, 1.80, 2.40, 4.80]
        let practical: [Float] = [0.80, 0.05, 0.05, 0.05, 0.05, 0.45, 0.05, 0.05]
        let glass: [Float] = [0, 1, 1, 0, 1, 1, 0, 1]
        let size = CGSize(width: energy.count, height: 1)
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf.rawValue])
        func image(_ values: [Float]) -> CIImage {
            let pixels = values.map { SIMD4<Float>($0, $0, $0, 1) }
            return CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: energy.count * 16,
                           size: size, format: .RGBAf, colorSpace: linear)
        }
        let base = image(zip(energy, practical).map { $0.0 + $0.1 })
        let window = image(energy)
        let result = RoomRealism.window(base, plate: window, missing: 0,
                                        mask: labeled ? image(glass) : nil, level: 1,
                                        shade: shade, tuning: tuning)
        var pixels = [SIMD4<Float>](repeating: .zero, count: energy.count)
        context.render(result, toBitmap: &pixels, rowBytes: energy.count * 16,
                       bounds: result.extent, format: .RGBAf, colorSpace: linear)
        return pixels.map(\.x)
    }

    func testTighterWindowShoulderKeepsGlassDetailAndProtectsInterior() {
        for labeled in [false, true] {
            let baseline = windowSamples(tuning: .standard, shade: 1, labeled: labeled)
            let shaded = windowSamples(tuning: .tighterShoulder, shade: 1, labeled: labeled)
            let partial = windowSamples(tuning: .tighterShoulder, shade: 0.5, labeled: labeled)
            let open = windowSamples(tuning: .tighterShoulder, shade: 0, labeled: labeled)
            XCTAssertEqual(open, windowSamples(tuning: .standard, shade: 0, labeled: labeled))
            for i in 0...3 { XCTAssertEqual(shaded[i], baseline[i], accuracy: 0.0001) }
            XCTAssertEqual(shaded[0], 0.80, accuracy: 0.0001)
            XCTAssertLessThan(shaded[4], baseline[4] - 0.05)
            XCTAssertGreaterThan(shaded[7], shaded[4] + 0.02)
            XCTAssertEqual(shaded[5] - shaded[4], 0.40, accuracy: 0.0001)
            XCTAssertEqual(partial[4], (open[4] + shaded[4]) / 2, accuracy: 0.0001)
            if labeled { XCTAssertEqual(shaded[6], baseline[6], accuracy: 0.0001) }
        }
    }

    func testWindowOffsetPreservesPlateauContrastAndInactiveRegions() {
        for labeled in [false, true] {
            let baseline = windowSamples(tuning: .standard, shade: 1, labeled: labeled)
            let offset = windowSamples(tuning: .detailPreservingOffset, shade: 1, labeled: labeled)
            for i in 0...3 { XCTAssertEqual(offset[i], baseline[i], accuracy: 0.0001) }
            XCTAssertEqual(baseline[4] - offset[4], 0.085, accuracy: 0.0001)
            XCTAssertEqual(offset[7] - offset[4], baseline[7] - baseline[4], accuracy: 0.0001)
            XCTAssertEqual(offset[5] - offset[4], 0.40, accuracy: 0.0001)
            if labeled { XCTAssertEqual(offset[6], baseline[6], accuracy: 0.0001) }
            let inactive = windowSamples(tuning: .detailPreservingOffset, shade: 0, labeled: labeled)
            XCTAssertEqual(inactive, windowSamples(tuning: .standard, shade: 0, labeled: labeled))
        }
    }

    func testDaylightFitUsesBothTailsAndFollowsTheRoomRecipe() throws {
        func field(_ black: Float, _ low: Float, _ high: Float, _ chroma: Float) throws -> RoomTone.Daylight {
            var pixels = [SIMD3<Float>]()
            for i in 0..<1000 {
                if i < 20 { pixels.append(SIMD3(repeating: black)) }
                else if i < 100 { pixels.append(SIMD3(repeating: low)) }
                else if i < 400 { pixels.append(SIMD3(0.4 + chroma, 0.4, 0.4)) }
                else if i < 900 { pixels.append(SIMD3(0.72, 0.70, 0.68)) }
                else { pixels.append(SIMD3(repeating: high)) }
            }
            return try XCTUnwrap(RoomTone.Daylight(rgb: pixels))
        }
        let room = try field(0.01, 0.08, 0.90, 0.2)
        let camera = try field(0.07, 0.19, 0.81, 0.1)
        XCTAssertEqual(camera.correction(for: camera), .zero)
        let blackShirt = try field(0.005, 0.19, 0.81, 0.1)
        XCTAssertEqual(blackShirt.correction(for: room).x, 0)
        var tone = RoomTone()
        tone.observeDaylight(camera: camera, room: room)
        tone.step(5)
        let fit = tone.value.daylight
        XCTAssertGreaterThan(fit.x, 0)
        XCTAssertGreaterThan(fit.y, 0)
        XCTAssertGreaterThan(fit.z, 0)
        XCTAssertEqual(fit.w, 0)
        tone.observeDaylight(camera: room, room: room)
        tone.step(5)
        XCTAssertEqual(tone.value.daylight, fit)
        tone.step(5, daylight: 0)
        XCTAssertEqual(tone.value.daylight, .zero)
    }

    func testDaylightOpensDimWindowsWithoutClippingOrFollowingPose() throws {
        func field(_ high: Float, key: Float? = nil) throws -> RoomTone.Daylight {
            let dark = [SIMD3<Float>](repeating: .init(repeating: 0.05), count: 300)
            let light = [SIMD3<Float>](repeating: .init(repeating: high), count: 100)
            return try XCTUnwrap(RoomTone.Daylight(rgb: dark + light, faceKey: key))
        }
        let camera = try field(0.92, key: 0.82)
        let dim = try field(0.76)
        XCTAssertEqual(try field(0.92).windowLift(for: dim), 0)
        XCTAssertEqual(try field(0.92, key: 0.52).windowLift(for: dim), 0)
        XCTAssertEqual(camera.windowLift(for: try field(0.95)), 0)
        XCTAssertEqual(camera.windowLift(for: try field(0.48)), 0)

        var tone = RoomTone()
        tone.observeDaylight(camera: camera, room: dim, stableCheeks: false)
        tone.step(1.0 / 30)
        tone.step(5, validFrame: false)
        XCTAssertFalse(tone.needsDaylight(stableCheeks: false))
        XCTAssertTrue(tone.needsDaylight(stableCheeks: true))
        let ramp = render((0...255).map(Float.init), tone)
        XCTAssertEqual(ramp[12], 12, accuracy: 0.01)
        XCTAssertGreaterThan(ramp[128], 150)
        XCTAssertGreaterThan(ramp[194], 220)
        XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy(<))
        XCTAssertEqual(ramp[255], 255, accuracy: 0.01)
        let held = tone.value.daylight.y
        tone.observeDaylight(camera: dim, room: dim)
        tone.step(5)
        XCTAssertEqual(tone.value.daylight.y, held)
        tone.step(5, daylight: 0)
        XCTAssertEqual(tone.value.daylight, .zero)
    }

    func testBlueHourFitsTheInteriorOnceAtEachSeatExposure() throws {
        func field(_ mid: Float, _ high: Float, chroma: Float = 0.1, key: Float? = nil) throws -> RoomTone.Daylight {
            let shadow = [SIMD3<Float>](repeating: .init(repeating: 0.04), count: 100)
            let wall = [SIMD3<Float>](repeating: .init(mid + chroma / 2, mid, mid - chroma / 2), count: 200)
            let lights = [SIMD3<Float>](repeating: .init(repeating: high), count: 30)
            return try XCTUnwrap(RoomTone.Daylight(rgb: shadow + wall + lights, faceKey: key))
        }
        let camera = try field(0.78, 0.85, key: 0.80)
        let dim = try field(0.34, 0.53, chroma: 0.23)
        let balanced = try field(0.71, 0.82)
        XCTAssertEqual(camera.interiorCorrection(for: balanced), .zero)
        XCTAssertEqual(camera.interiorCorrection(for: try field(0.51, 0.94)).y, 0)
        XCTAssertEqual(try field(0.26, 0.92, key: 0.72).interiorCorrection(for: dim), .zero)
        XCTAssertEqual(try field(0.78, 0.85).interiorCorrection(for: dim), .zero)

        var tone = RoomTone()
        tone.observeInterior(camera: camera, room: dim, seatEV: 0)
        tone.step(5, daylight: 0, validFrame: false)
        XCTAssertLessThan(tone.value.daylight.y, 0)
        XCTAssertGreaterThan(tone.value.daylight.z, 0)
        let ramp = render((0...255).map(Float.init), tone)
        XCTAssertEqual(ramp[12], 12, accuracy: 0.01)
        XCTAssertGreaterThan(ramp[128], 150)
        XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy(<))
        XCTAssertEqual(ramp[255], 255, accuracy: 0.01)

        let held = tone.value
        tone.observeInterior(camera: camera, room: balanced, seatEV: 0)
        tone.step(5, daylight: 0)
        XCTAssertEqual(tone.value, held)
        tone.step(5, daylight: 0.5)
        XCTAssertEqual(tone.value.daylight, held.daylight * 0.5)
        tone.step(5, daylight: 1)
        XCTAssertEqual(tone.value.daylight, .zero)
        tone.observeInterior(camera: camera, room: balanced, seatEV: 0.5)
        tone.step(5, daylight: 0)
        XCTAssertEqual(tone.value.daylight, .zero)
        tone.startRoom(from: tone)
        XCTAssertTrue(tone.needsInterior(seatEV: 0.5))
        XCTAssertEqual(tone.interiorCamera?.faceKey, camera.faceKey)
        tone.observeInterior(camera: tone.interiorCamera, room: dim, seatEV: 0.5)
        tone.step(5, daylight: 0, validFrame: false)
        XCTAssertEqual(tone.value, held)
    }

    func testNightFillUsesBackgroundAndProtectsTheLamp() throws {
        func field(_ level: Float, warmth: Float = 0) throws -> RoomTone.Ambient {
            let dark = [SIMD3<Float>](repeating: .init(repeating: 0.02), count: 60)
            let wall = [SIMD3<Float>](repeating: .init(level + warmth, level, level - warmth), count: 300)
            let lamp = [SIMD3<Float>](repeating: .init(repeating: 1), count: 4)
            return try XCTUnwrap(RoomTone.Ambient(pixels: dark + wall + lamp))
        }
        let camera = try field(0.36, warmth: 0.05)
        let dim = try field(0.15)
        XCTAssertEqual(camera.correction(for: camera, faceKey: 0.6), .zero)
        XCTAssertEqual(camera.correction(for: dim, faceKey: 0.15), .zero)
        XCTAssertEqual(try field(0.06).correction(for: dim, faceKey: 0.6), .zero)
        XCTAssertGreaterThan(camera.correction(for: dim, faceKey: 0.6).z, 0)
        XCTAssertLessThan(try field(0.36, warmth: -0.04).correction(for: dim, faceKey: 0.6).z, 0)

        let rgb = [SIMD3<Float>](repeating: .init(repeating: 0.35), count: 512)
        let room = try XCTUnwrap(RoomTone.Daylight(rgb: rgb, ambient: dim))
        let source = try XCTUnwrap(RoomTone.Daylight(rgb: rgb, faceKey: 0.6, ambient: camera))
        var tone = RoomTone()
        tone.observeInterior(camera: source, room: room, seatEV: 0)
        tone.step(5, daylight: 0)
        let ramp = render((0...255).map(Float.init), tone)
        XCTAssertGreaterThan(ramp[48], 75)
        XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy(<))
        XCTAssertEqual(ramp[255], 255, accuracy: 0.01)
        let held = tone.value.fill
        // A small amount of available highlight headroom used to disable
        // ambient matching entirely on the city plate.
        let shadows = Array(repeating: SIMD3<Float>(repeating: 0.04), count: 100)
        let walls = Array(repeating: SIMD3<Float>(repeating: 0.32), count: 200)
        let lights = Array(repeating: SIMD3<Float>(repeating: 0.74), count: 30)
        let bright = try XCTUnwrap(RoomTone.Daylight(rgb: shadows + Array(repeating: SIMD3(repeating: 0.80), count: 230),
                                                     faceKey: 0.60, ambient: camera))
        let city = try XCTUnwrap(RoomTone.Daylight(rgb: shadows + walls + lights, ambient: dim))
        var adjusted = RoomTone()
        adjusted.observeInterior(camera: bright, room: city, seatEV: 0)
        adjusted.step(5, daylight: 0)
        XCTAssertLessThan(adjusted.value.daylight.y, 0)
        XCTAssertGreaterThan(adjusted.value.fill.x, held.x * 0.95)
        var photo = RoomTone()
        photo.observeInterior(camera: bright, room: city, seatEV: 0, photoRoom: true)
        photo.step(5, daylight: 0)
        XCTAssertEqual(photo.value.daylight, .zero)
        XCTAssertGreaterThan(photo.value.fill.x, 0)
        XCTAssertEqual(photo.value.fill.x, photo.value.fill.z, accuracy: 0.001)
        let corrected = render((0...255).map(Float.init), photo)
        XCTAssertTrue(zip(corrected, corrected.dropFirst()).allSatisfy(<))
        XCTAssertLessThanOrEqual(corrected[128], 154)
        XCTAssertEqual(corrected[255], 255, accuracy: 0.01)
        tone.step(5, daylight: 0.5)
        XCTAssertEqual(tone.value.fill, held * 0.5)
        tone.step(5, daylight: 1)
        XCTAssertEqual(tone.value.fill, .zero)
    }

    func testPhotoRoomRecoversKnownChannelAttenuationWithoutCheekReadings() throws {
        let levels: [Float] = [0.06, 0.15, 0.23, 0.31, 0.42, 0.49, 0.56, 0.64]
        let camera = (0..<512).map { index in
            let gray = levels[index % levels.count]
            return SIMD4(gray, gray, gray, 1)
        }
        let size = CGSize(width: 32, height: 16)
        let area = CGRect(origin: .zero, size: size)
        func image(_ pixels: [SIMD4<Float>]) -> CIImage {
            CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: 32 * 16,
                    size: size, format: .RGBAf, colorSpace: linear)
        }
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf.rawValue])
        let mask = CIImage.black.cropped(to: area)
        let reference = try XCTUnwrap(RoomTone.Daylight(image: image(camera), excluding: mask, context: context))
        for scale in [SIMD4<Float>(1, 1, 1, 1), SIMD4(0.60, 0.50, 0.40, 1), SIMD4(0.70, 0.80, 0.90, 1)] {
            let plate = image(camera.map { $0 * scale })
            let reading = try XCTUnwrap(RoomTone.Daylight(image: plate, excluding: mask, context: context))
            var tone = RoomTone()
            tone.observeInterior(camera: reference, room: reading, seatEV: 0, photoRoom: true)
            tone.step(5, daylight: 0)
            var output = camera
            context.render(tone.apply(plate), toBitmap: &output, rowBytes: 32 * 16,
                           bounds: area, format: .RGBAf, colorSpace: linear)
            for channel in 0..<3 {
                let errors = zip(camera, output).map { abs($0[channel] - $1[channel]) }
                XCTAssertLessThan(try XCTUnwrap(errors.max()), 0.025)
            }
            if scale.x == 1 { XCTAssertEqual(tone.value, .neutral) }
            var split = RoomTone()
            split.observeInterior(camera: reference, room: reading, seatEV: 0, photoRoom: true, separateSky: true)
            split.step(0.033, daylight: 0)
            let firstGain = split.lampGain
            split.step(5, daylight: 0)
            XCTAssertEqual(split.value, .neutral, "The sky must not receive the lamp's correction")
            XCTAssertFalse(split.needsInterior(seatEV: 0.5))
            for channel in 0..<3 {
                XCTAssertLessThanOrEqual(firstGain[channel], split.lampGain[channel])
                XCTAssertEqual(split.lampGain[channel] * scale[channel], 1, accuracy: 0.04)
            }
            split.step(5, daylight: 1)
            XCTAssertEqual(split.lampGain, SIMD3(repeating: 1))
        }
    }

    func testSoftCaptureKeepsShadowDetailAndWhiteWhenCheeksAreUnavailable() throws {
        func field(_ rgb: SIMD3<Float>) throws -> RoomTone.Daylight {
            let pixels = Array(repeating: rgb, count: 512)
            return try XCTUnwrap(RoomTone.Daylight(rgb: pixels, ambient: RoomTone.Ambient(pixels: pixels)))
        }
        let highKey = try field(.init(repeating: 0.84))
        let dim = try field(.init(0.23, 0.15, 0.11))
        XCTAssertEqual(highKey.softLightFit(for: highKey), .zero)
        XCTAssertEqual(dim.softLightFit(for: highKey), .zero)
        for daylight in [0.0, 1.0] {
            var tone = RoomTone()
            tone.observeInterior(camera: highKey, room: dim, seatEV: 0, photoRoom: true)
            tone.observeDaylight(camera: highKey, room: dim, stableCheeks: false)
            tone.step(5, daylight: daylight)
            XCTAssertGreaterThan(tone.value.daylight.z, 0)
            let ramp = render((0...255).map(Float.init), tone)
            XCTAssertLessThanOrEqual(ramp[0], 10.01)
            XCTAssertGreaterThan(ramp[64], 64)
            XCTAssertEqual(ramp[255], 255, accuracy: 0.01)
            XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy(<))
        }
    }

    func testDiffuseWallDoesNotCapWindowWhite() throws {
        func field(_ middle: Float, _ wall: Float, _ glass: Float, samples: Int = 9) throws -> RoomTone.Daylight {
            let levels = Array(repeating: Float(0.035), count: 90)
                + Array(repeating: middle, count: 800)
                + Array(repeating: wall, count: 110 - samples)
                + Array(repeating: glass, count: samples)
            let pixels = levels.map { SIMD3<Float>(repeating: $0) }
            return try XCTUnwrap(RoomTone.Daylight(rgb: pixels, ambient: RoomTone.Ambient(pixels: pixels)))
        }
        let room = try field(0.34, 0.93, 0.95)
        let camera = try field(0.76, 0.86, 0.96)
        let flat = try field(0.76, 0.86, 0.86)
        let fit = try XCTUnwrap(camera.photoDayFit(for: room))
        let reference = try XCTUnwrap(flat.photoDayFit(for: room))
        let glint = try field(0.76, 0.86, 1, samples: 2)
        XCTAssertEqual(try XCTUnwrap(glint.photoDayFit(for: room)).look, reference.look)
        XCTAssertEqual(reference.light.w, fit.light.w)
        XCTAssertGreaterThan(reference.look.y, fit.look.y)
        var tone = RoomTone()
        tone.observeDaylight(camera: camera, room: room, photoRoom: true)
        tone.step(5)
        let ramp = render((0...255).map(Float.init), tone)
        XCTAssertEqual(ramp[242], 245, accuracy: 2)
        XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy(<))
    }

    func testDiffusePhotoFitUsesGreenAndPreservesTonalOrder() throws {
        func field(_ shadow: Float, _ wall: SIMD3<Float>, _ sky: Float) throws -> RoomTone.Daylight {
            let pixels = Array(repeating: SIMD3<Float>(repeating: shadow), count: 80)
                + Array(repeating: wall, count: 540)
                + Array(repeating: SIMD3<Float>(repeating: sky), count: 100)
            return try XCTUnwrap(RoomTone.Daylight(rgb: pixels, ambient: RoomTone.Ambient(pixels: pixels)))
        }
        let camera = try field(0.27, .init(0.74, 0.78, 0.74), 0.85)
        let room = try field(0.01, .init(repeating: 0.28), 0.98)
        XCTAssertNil(camera.photoDayFit(for: camera))
        XCTAssertNil(room.photoDayFit(for: camera))
        var tone = RoomTone()
        tone.observeDaylight(camera: camera, room: room, photoRoom: true)
        tone.step(5)
        XCTAssertGreaterThan(tone.value.photoLight.w, 0)
        let ramp = render((0...255).map(Float.init), tone)
        XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy(<))
        XCTAssertGreaterThan(ramp[64], 105)
        XCTAssertLessThan(ramp[255], 250)
        let neutral = try field(0.01, .init(repeating: 0.58), 0.98)
        let green = try field(0.27, .init(0.84, 0.88, 0.84), 0.89)
        let match = try XCTUnwrap(green.photoDayFit(for: neutral))
        XCTAssertGreaterThan(match.light.y, match.light.x)
        XCTAssertEqual(match.light.x, match.light.z, accuracy: 0.001)
        tone.step(5, daylight: 0)
        XCTAssertEqual(tone.value.photoLight, .zero)
        XCTAssertEqual(tone.value.daylight, .zero)
    }

    func testPhotoRoomFollowsWarmthAfterOpeningWithoutChangingExposure() throws {
        func field(_ red: Float, _ blue: Float) throws -> RoomTone.Daylight {
            let wall = [SIMD3<Float>](repeating: SIMD3(red, 0.7, blue), count: 300)
            return try XCTUnwrap(RoomTone.Daylight(rgb: wall))
        }
        let neutral = try field(0.7, 0.7)
        let cool = try field(0.66, 0.74)
        var tone = RoomTone()
        tone.observeDaylight(camera: neutral, room: cool, photoRoom: true)
        tone.step(5, indoorShare: 1)
        let initial = tone.value
        tone.observeBackgroundWarmth(0.08)
        tone.step(1.0 / 30, indoorShare: 1)
        XCTAssertGreaterThan(tone.value.daylight.w, initial.daylight.w)
        XCTAssertLessThan(tone.value.daylight.w, 0.01)
        tone.step(5, indoorShare: 1)
        var expected = initial
        expected.daylight.w = 0.06
        XCTAssertEqual(tone.value, expected)
        tone.step(5, indoorShare: 0)
        XCTAssertEqual(tone.value, initial)
        tone.observeBackgroundWarmth(0)
        tone.step(5, indoorShare: 1)
        XCTAssertEqual(tone.value, initial)
        tone.observeBackgroundWarmth(0.08)
        tone.step(5, daylight: 0, indoorShare: 1)
        XCTAssertEqual(tone.value.daylight, .zero)
    }

    func testStableFaceReplacesProvisionalWallFitOnce() throws {
        func field(_ dark: Float, _ wall: SIMD3<Float>, _ bright: Float) throws -> RoomTone.Daylight {
            let pixels = Array(repeating: SIMD3<Float>(repeating: dark), count: 60)
                + Array(repeating: wall, count: 480)
                + Array(repeating: SIMD3<Float>(repeating: bright), count: 60)
            return try XCTUnwrap(RoomTone.Daylight(rgb: pixels, ambient: RoomTone.Ambient(pixels: pixels)))
        }
        let wall = try field(0.68, .init(0.80, 0.82, 0.84), 0.89)
        let room = try field(0.01, .init(0.68, 0.64, 0.60), 0.94)
        let settled = try field(0.22, .init(repeating: 0.70), 0.86)
        var tone = RoomTone()
        tone.observeDaylight(camera: wall, room: room, stableCheeks: false)
        tone.step(5)
        XCTAssertLessThan(tone.value.daylight.w, 0)
        XCTAssertFalse(tone.needsDaylight(stableCheeks: false))
        XCTAssertTrue(tone.needsDaylight(stableCheeks: true))
        tone.observeDaylight(camera: settled, room: room)
        tone.step(5)
        XCTAssertEqual(tone.value.daylight, settled.correction(for: room))
        XCTAssertGreaterThan(tone.value.daylight.x, wall.softLightFit(for: room).x)
        XCTAssertFalse(tone.needsDaylight(stableCheeks: true))
    }

    func testBacklitRoomCanSettleBeforeThePresenterLooksUp() throws {
        let grid = RoomTone.Range.grid
        let body = CGRect(x: 32, y: 0, width: 32, height: 54)
        let mask = CIImage.white.cropped(to: body).composited(over: CIImage.black.cropped(to: grid))
        func field(_ level: CGFloat, _ rect: CGRect) -> CIImage {
            CIImage(color: CIColor(red: level, green: level, blue: level, colorSpace: srgb)!).cropped(to: rect)
        }
        let wall = field(0.33, CGRect(x: 0, y: 0, width: 9, height: 54))
            .composited(over: field(0.99, CGRect(x: 88, y: 0, width: 8, height: 54)))
            .composited(over: field(0.8, grid))
        let context = CIContext()
        let room = try XCTUnwrap(RoomTone.Daylight(image: field(0.02, grid), excluding: mask, context: context))
        func reading(_ level: CGFloat) throws -> RoomTone.Daylight {
            try XCTUnwrap(RoomTone.Daylight(image: field(level, body).composited(over: wall),
                                            excluding: mask, context: context))
        }
        let camera = try reading(0.18)
        let dark = try reading(0.015)
        XCTAssertGreaterThan(camera.highlight - camera.shadow, 0.5)
        XCTAssertEqual(camera.black, dark.black)
        let deepWall = field(0.03, CGRect(x: 0, y: 0, width: 2, height: 54)).composited(over: wall)
        let detailed = try XCTUnwrap(RoomTone.Daylight(image: deepWall, excluding: mask, context: context))
        XCTAssertEqual(detailed.softLightFit(for: room), .zero)
        XCTAssertLessThanOrEqual(dark.softLightFit(for: room).x, 10.0 / 255)
        var tone = RoomTone()
        XCTAssertTrue(tone.needsDaylight(stableCheeks: false, hasFace: false))
        tone.observeDaylight(camera: camera, room: room, stableCheeks: false, hasFace: false)
        let target = camera.softLightFit(for: room)
        XCTAssertEqual(tone.value.daylight, .zero)
        var lastLift: Float = 0
        for _ in 0..<30 {
            tone.step(1.0 / 30, validFrame: false)
            let lift = tone.value.daylight.x
            XCTAssertGreaterThan(lift, lastLift)
            lastLift = lift
        }
        XCTAssertGreaterThan(lastLift, 0.85 * target.x)
        XCTAssertLessThan(lastLift, 0.95 * target.x)
        tone.step(2, validFrame: false)
        XCTAssertEqual(tone.value.daylight, target)
        tone.step(1, validFrame: false)
        XCTAssertEqual(tone.value.daylight, target)
        XCTAssertGreaterThan(tone.value.daylight.x, 10.0 / 255)
        XCTAssertLessThan(tone.value.daylight.y, 0)
        XCTAssertFalse(tone.needsDaylight(stableCheeks: false, hasFace: false))
        XCTAssertTrue(tone.needsDaylight(stableCheeks: true))
        tone.observeDaylight(camera: camera, room: room)
        XCTAssertFalse(tone.needsDaylight(stableCheeks: true))
        let ramp = render((0...255).map(Float.init), tone)
        XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy(<))
        XCTAssertEqual(ramp[255], 255, accuracy: 0.01)
    }

    func testNightAmbientIgnoresWardrobeAndNeedsVisibleBackground() throws {
        let grid = RoomTone.Range.grid
        let person = CGRect(x: 0, y: 0, width: 24, height: 54)
        let head = CGRect(x: 4, y: 32, width: 16, height: 18)
        let face = head.applying(CGAffineTransform(scaleX: 1 / grid.width, y: 1 / grid.height))
        let mask = CIImage.white.cropped(to: person).composited(over: CIImage.black.cropped(to: grid))
        func tile(_ level: CGFloat, _ rect: CGRect) -> CIImage {
            CIImage(color: CIColor(red: level, green: level, blue: level, colorSpace: srgb)!).cropped(to: rect)
        }
        let wall = tile(0.10, CGRect(x: 24, y: 0, width: 6, height: 54))
            .composited(over: tile(0.70, CGRect(x: 86, y: 0, width: 10, height: 54)))
            .composited(over: tile(0.45, grid))
        func shoulder(_ reading: RoomTone.Range) -> Float {
            var tone = RoomTone()
            for _ in 0..<5 { tone.observeCameraWhite(reading) }
            tone.observeWhite(room: range(0.006, 0.20, 0.98))
            return tone.value.shoulder
        }
        let context = CIContext()
        for skin: CGFloat in [0.30, 0.72] {
            for shirt: CGFloat in [0.05, 0.915] {
                let image = tile(skin, head).composited(over: tile(shirt, person)).composited(over: wall)
                let reading = try XCTUnwrap(RoomTone.Daylight(image: image, face: face, excluding: mask, context: context))
                XCTAssertEqual(try XCTUnwrap(reading.faceKey), Float(skin), accuracy: 0.01)
                XCTAssertEqual(try XCTUnwrap(reading.ambient).middle, 0.45, accuracy: 0.01)
                XCTAssertEqual(reading.black, 0.10, accuracy: 0.01)
                XCTAssertEqual(reading.shadow, 0.10, accuracy: 0.01)
                XCTAssertEqual(reading.upperMid, 0.45, accuracy: 0.01)
                XCTAssertEqual(reading.highlight, 0.70, accuracy: 0.01)

                let masked = try XCTUnwrap(RoomTone.Range(image: image, excluding: mask, context: context))
                XCTAssertEqual(masked.white, 0.448, accuracy: 0.01)
                XCTAssertEqual(shoulder(masked), 0)
                // Without the matte the bright shirt masquerades as diffuse white.
                let unmasked = try XCTUnwrap(RoomTone.Range(image: image, context: context))
                XCTAssertEqual(shoulder(unmasked), shirt > 0.9 ? 1 : 0, accuracy: 0.01)
            }
        }
        let covered = CIImage.white.cropped(to: grid)
        XCTAssertNil(RoomTone.Daylight(image: wall, excluding: covered, context: context)?.ambient)
        XCTAssertNil(RoomTone.Range(image: wall, excluding: covered, context: context))
    }

    func testRoomSwitchCarriesOnlyAcceptedCheeksUntilLightingChanges() {
        let face = RoomMatch.Face(luminance: 0.36, side: -0.02)
        var hold = SeatExposureHold()
        XCTAssertFalse(hold.lightChanged(lux: 20))
        XCTAssertNil(hold.exposure(in: "first", measuredEV: nil, face: face))
        XCTAssertNil(hold.meteredFace)
        XCTAssertEqual(hold.exposure(in: "first", measuredEV: 0.5, face: face), 0.5)
        hold.invalidate("second")
        XCTAssertNil(hold.cached(in: "second"))
        XCTAssertEqual(hold.meteredFace?.luminance, face.luminance)
        XCTAssertTrue(hold.lightChanged(lux: 30))
        XCTAssertNil(hold.meteredFace)
        XCTAssertFalse(hold.lightChanged(lux: nil, faceLuminance: 0.36))
        XCTAssertEqual(hold.exposure(in: "second", measuredEV: 0.2, face: face), 0.2)
        XCTAssertTrue(hold.lightChanged(lux: nil, faceLuminance: 0.15))
        XCTAssertNil(hold.meteredFace)
    }

    func testFaceReferenceExcludesTheBrightWindowAndSpeculars() throws {
        let grid = RoomTone.Range.grid
        let box = CGRect(x: 12, y: 30, width: 24, height: 18)
        func tile(_ level: CGFloat, _ rect: CGRect) -> CIImage {
            CIImage(color: CIColor(red: level, green: level, blue: level, colorSpace: srgb)!).cropped(to: rect)
        }
        let camera = tile(1, CGRect(x: 20, y: 36, width: 2, height: 2))
            .composited(over: tile(0.78, box)).composited(over: tile(0.96, grid))
        let face = box.applying(CGAffineTransform(scaleX: 1 / grid.width, y: 1 / grid.height))
        let reading = try XCTUnwrap(RoomTone.Daylight(image: camera, face: face, context: CIContext()))
        XCTAssertEqual(try XCTUnwrap(reading.faceKey), 0.78, accuracy: 0.005)
        XCTAssertEqual(reading.highlight, 0.96, accuracy: 0.005)
    }

    private func patch(_ low: Float, _ black: Float, _ high: Float) throws -> DarkMaterial {
        // With 1001 samples these ranks are the 2nd, 11th and 51st values.
        let levels = [low, low] + Array(repeating: black, count: 9)
            + Array(repeating: high, count: 40) + Array(repeating: high + 3, count: 950)
        return try XCTUnwrap(DarkMaterial(levels: levels.map { $0 / 255 }))
    }

    private func render(_ codes: [Float], _ tone: RoomTone) -> [Float] {
        let pixels = codes.map { SIMD4<Float>($0 / 255, $0 / 255, $0 / 255, 1) }
        let image = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: codes.count * 16,
                            size: CGSize(width: codes.count, height: 1), format: .RGBAf, colorSpace: srgb)
        var output = pixels
        CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf.rawValue])
            .render(tone.apply(image), toBitmap: &output, rowBytes: codes.count * 16,
                    bounds: image.extent, format: .RGBAf, colorSpace: srgb)
        return output.map { $0.x * 255 }
    }

    func testMeasuredDarkClothingAnchorsAndRoomSeparation() throws {
        // camera-ref-27/referencia.json, torso P0.1/P1/P5, sRGB Y′ codes.
        // Day (Nov 26), backlight (Nov 23), dawn and night (Nov 25).
        for (a, b, c): (Float, Float, Float) in [(1.72,2.86,4.65), (6.66,8.45,9.94),
                                                 (0.15,1.00,1.93), (0.86,1.00,1.65)] {
            let subject = try patch(a, b, c), material = try patch(2, 4, 6)
            var tone = RoomTone()
            tone.observeBlack(presenter: subject, material: material)
            let knots = render([0, 2, 4, 6, 32, 64, 128, 250], tone)
            XCTAssertEqual(knots[0], 0, accuracy: 0.01)
            XCTAssertEqual(knots[1], a, accuracy: 0.02)
            XCTAssertEqual(knots[2], b, accuracy: 0.02)
            XCTAssertGreaterThanOrEqual(knots[3] - knots[1], 3.98)
            XCTAssertGreaterThanOrEqual(knots[3], c - 0.02)
            for (i, expected): (Int, Float) in [(4,32), (5,64), (6,128), (7,250)] {
                XCTAssertEqual(knots[i], expected, accuracy: 0.04)
            }
            let sweep = render((0...128).map { Float($0) / 4 }, tone)
            XCTAssertTrue(zip(sweep, sweep.dropFirst()).allSatisfy(<))
        }
    }

    func testWithoutComparableDarkMaterialToeIsNeutral() throws {
        var tone = RoomTone()
        let subject = try patch(1, 2, 4), material = try patch(3, 5, 8)
        tone.observeBlack(presenter: nil, material: material)
        XCTAssertEqual(tone.value.source, .zero)
        tone.observeBlack(presenter: subject, material: material)
        XCTAssertNotEqual(tone.value.source, .zero)
        for (p, r) in [(Optional(subject), nil), (nil, Optional(material))] {
            tone.observeBlack(presenter: p, material: r)
            XCTAssertEqual(tone.value.source, .zero)
        }
        XCTAssertNil(DarkMaterial(levels: Array(repeating: 0, count: 1024)))
        XCTAssertNil(DarkMaterial(levels: Array(repeating: 0.5, count: 1024)))
        XCTAssertNil(DarkMaterial(levels: Array(repeating: 0.02, count: 255)))
    }

    func testWindowCannotSupplyDiffuseWhite() {
        let room = range(0.006, 0.2, 0.94)
        var tone = RoomTone()
        for _ in 0..<5 { tone.observeCameraWhite(range(0.002, 0.18, 1)) }
        tone.observeWhite(room:room)
        XCTAssertEqual(tone.value.shoulder, 0)
        for _ in 0..<4 { tone.observeCameraWhite(range(0.002, 0.18, 0.82)) }
        tone.observeWhite(room:room)
        XCTAssertEqual(tone.value.shoulder, 0)
        tone.observeCameraWhite(range(0.002, 0.18, 0.82))
        tone.observeWhite(room:room)
        tone.step(60)
        XCTAssertEqual(0.5 + 0.44 / (1 + 0.44 * tone.value.shoulder), 0.82, accuracy: 0.001)
        XCTAssertNil(RoomTone.Range(levels: Array(repeating: 0.02, count: 5)))
    }

    func testOnlyMaskedTorsoAndResolvedRoomMaterialCanSetTheBlack() throws {
        let width = 128
        let bounds = CGRect(x: 0, y: 0, width: width, height: width)
        let ctx = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf.rawValue])
        let pixels = (0..<(width * width)).map { i in
            let level = Float(10 + (i * 47 % 199)) / (255 * 25)
            return SIMD4(level, level, level, 1)
        }
        let frame = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                            size: bounds.size, format: .RGBAf, colorSpace: srgb)
        let inside = CIImage(color: .white).cropped(to: bounds)
        let outside = CIImage(color: .black).cropped(to: bounds)
        let face = CGRect(x: 0.25, y: 0.55, width: 0.3, height: 0.25)
        XCTAssertNotNil(DarkMaterial.presenter(frame: frame, mask: inside, face: face, context: ctx))
        XCTAssertNil(DarkMaterial.presenter(frame: frame, mask: outside, face: face, context: ctx))
        XCTAssertNil(DarkMaterial.presenter(frame: frame, mask: inside, face: nil, context: ctx))
        XCTAssertNotNil(DarkMaterial.room(frame, context: ctx))
        XCTAssertNil(DarkMaterial.room(outside, context: ctx))
    }

    func testRecoveredToeUsesNoiseMeasuredInDeepShadows() {
        XCTAssertEqual(CameraGrain.deepNoiseScale(measured: [], atlasRMS: 0.5), 0)
        XCTAssertEqual(CameraGrain.deepNoiseScale(measured: [Float](repeating: 0.2, count: 12), atlasRMS: 0.5),
                       0.4, accuracy: 0.0001)
        XCTAssertEqual(CameraGrain.deepNoiseScale(measured: [Float](repeating: 0.2, count: 12), atlasRMS: 0), 0)
    }

    func testOverlappingMaterialCannotLiftAndResolvedShadowsKeepTheirKnots() throws {
        let room = try patch(2, 5, 7), day = try patch(3, 6, 10), night = try patch(0.5, 1, 2)
        var tone = RoomTone()
        tone.observeBlack(presenter: day, material: room)
        XCTAssertEqual(tone.value.source, .zero)
        XCTAssertEqual(tone.blackOffset, 0)
        tone.observeBlack(presenter: night, material: room)
        tone.step(1.0 / 30)
        XCTAssertEqual(255 * tone.value.destination.y, 1, accuracy: 0.01)
        tone.step(60)
        XCTAssertEqual(255 * tone.value.destination.y, 1, accuracy: 0.01)
        XCTAssertLessThan(tone.value.destination.x, tone.value.destination.y)
        XCTAssertLessThan(tone.value.destination.y, tone.value.destination.z)
    }

    func testClippedFabricCanStillIdentifyItsBlackAndFlatPixelsCannot() throws {
        let measured = try patch(0, 2, 6)
        XCTAssertEqual(measured.tail.x, 0)
        XCTAssertEqual(measured.tail.y * 255, 2, accuracy: 0.01)
        XCTAssertNil(DarkMaterial(levels: Array(repeating: 0, count: 1024)))
    }

    func testAuthoredRoomMeterFindsDarkMaterialAboveCameraBlackRange() throws {
        let size = CGSize(width: 96, height: 48)
        let rgba = (0..<4608).map { i -> SIMD4<Float> in
            let x = i % 96
            let codes = x < 32 ? 3 : (x < 52 ? 46 : 180)
            let y = Float(codes + i % 7) / 255
            return SIMD4(y, y, y, 1)
        }
        let room = CIImage(bitmapData: rgba.withUnsafeBytes { Data($0) }, bytesPerRow: 96 * 16,
                           size: size, format: .RGBAf, colorSpace: srgb)
        let brightSection = room.cropped(to: CGRect(x:32,y:0,width:64,height:48))
        let ctx = CIContext(options: [.workingColorSpace: linear])
        let exposed = try XCTUnwrap(DarkMaterial.room(brightSection, context: ctx))
        XCTAssertGreaterThan(exposed.median, DarkMaterial.limit)
        XCTAssertEqual(exposed.tail.y * 255, 46, accuracy: 1)
        XCTAssertLessThan(try XCTUnwrap(DarkMaterial.room(room, context: ctx)).tail.y * 255, 6)
    }

    func testToneLogReportsOnlyChangedStateOnceASecond() {
        var log = RoomToneLog()
        XCTAssertEqual(log.update(at: 0, line: "A"), "A")
        XCTAssertNil(log.update(at: 0.5, line: "B"))
        XCTAssertEqual(log.update(at: 1, line: "B"), "B")
        XCTAssertNil(log.update(at: 2, line: "B"))
        XCTAssertEqual(log.update(at: 3, line: "C"), "C")
    }

    func testSixtySecondsOfSteadyLightWithChangingPoseAndCameraPedestal() throws {
        var camera = CaptureLuma(), room = RoomTone(), hold = SeatExposureHold(), exposure = RoomExposure()
        let surface = try patch(20, 23, 25)
        let shirts = try [patch(1, 3, 5), patch(3, 5, 7)]
        let ramp = (0..<256).map { UInt8(10 + ($0 % 128) * 215 / 127) }
        let raised = ramp.map { UInt8((0.90 * Double($0) + 11).rounded()) }
        let mask = ramp.indices.map { UInt8($0 < 128 ? 255 : 0) }
        var gains = [Double](), offsets = [Float](), cameraEstimatedLift = false
        for frame in 0..<(60 * 30) {
            let t = Double(frame) / 30
            let brightPose = sin(t) > 0
            XCTAssertFalse(hold.lightChanged(lux: 150 + 8 * sin(t)))
            camera.observe(.init(codes: frame / 150 % 2 == 0 ? ramp : raised, matte: mask, sRGB: false), seconds: 1 / 30)
            cameraEstimatedLift = cameraEstimatedLift || (camera.black.confirmed?.offset ?? 0) > 8
            exposure.meter(face: brightPose ? 0.52 : 0.38, seat: 0.2, peak: nil, highlight: nil)
            let held = hold.exposure(in: "first", measuredEV: exposure.targetEV)
            exposure.step(seconds: 1 / 30, heldEV: held)
            room.observeBlack(presenter: shirts[brightPose ? 1 : 0], material: surface)
            room.step(1 / 30)
            if t >= 5 { gains.append(exposure.seatGain); offsets.append(room.blackOffset) }
        }
        XCTAssertTrue(cameraEstimatedLift)
        XCTAssertLessThanOrEqual(try XCTUnwrap(offsets.max()) - XCTUnwrap(offsets.min()), 1)
        XCTAssertEqual(offsets.max(), 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(gains.max()) / XCTUnwrap(gains.min()), 1.03)
        XCTAssertTrue(hold.lightChanged(lux: 300))
        XCTAssertEqual(hold.exposure(in: "first", measuredEV: -1), -1)
    }

    func testSwitchStartsNeutralAndLiftNeedsCurrentConsistentMaterial() throws {
        var hold = SeatExposureHold()
        XCTAssertEqual(hold.exposure(in: "first", measuredEV: 1.1), 1.1)
        XCTAssertNil(hold.exposure(in: "second", measuredEV: nil))
        XCTAssertEqual(hold.exposure(in: "second", measuredEV: -0.3), -0.3)
        XCTAssertEqual(hold.exposure(in: "first", measuredEV: 1.8), 1.1)
        let dark = try patch(1, 2, 3), shirt = try patch(5, 7, 9), lighter = try patch(18, 21, 24)
        var old = RoomTone()
        old.observeBlack(presenter: shirt, material: dark)
        XCTAssertEqual(old.blackOffset, 5, accuracy: 0.01)
        var next = old
        next.startRoom(from: old)
        XCTAssertEqual(next.blackOffset, 0)
        XCTAssertNil(next.anchor)
        next.observeBlack(presenter: shirt, material: nil)
        XCTAssertEqual(next.blackOffset, 0)
        next.observeBlack(presenter: shirt, material: lighter)
        XCTAssertEqual(next.blackOffset, 0)
        XCTAssertLessThan(render([21], next)[0], 10)
        old.observeBlack(presenter: shirt, material: lighter)
        XCTAssertEqual(old.blackOffset, 0)
        old.observeBlack(presenter: shirt, material: dark)
        XCTAssertEqual(old.blackOffset, 0)
        var weak = RoomTone()
        weak.observeBlack(presenter: try patch(1, 3, 5), material: dark)
        XCTAssertEqual(weak.blackOffset, 0)
    }

    func testNegativeToeShiftPreservesDarkWallMidtones() throws {
        // Simulate a dark-walled evening room whose dark tail is ~11/255 while the presenter wears a dark shirt (~5.6/255).
        let size = CGSize(width: 96, height: 48)
        let rgba = (0..<4608).map { i -> SIMD4<Float> in
            let x = i % 96
            let codes: Int = x < 24 ? (10 + i % 5) : (x < 72 ? 52 : 90)
            let y = Float(codes) / 255
            return SIMD4(y, y, y, 1)
        }
        let roomImage = CIImage(bitmapData: rgba.withUnsafeBytes { Data($0) }, bytesPerRow: 96 * 16,
                                size: size, format: .RGBAf, colorSpace: srgb)
        let ctx = CIContext(options: [.workingColorSpace: linear])
        let material = try XCTUnwrap(DarkMaterial.room(roomImage, context: ctx))
        let shirt = try patch(4, 5.6, 8)
        var tone = RoomTone()
        tone.observeBlack(presenter: shirt, material: material)
        let out = render([11, 52, 90], tone)
        XCTAssertLessThan(out[0], 10)
        // Dark-wall midtones above the shadow toe must remain intact.
        XCTAssertEqual(out[1], 52, accuracy: 0.25)
        XCTAssertEqual(out[2], 90, accuracy: 0.25)
    }

    func testSunlitRoomWithoutDarkMaterialIsNotCrushedByDarkClothing() throws {
        // Oak Study in bright daylight: darkest uniform patch is ~37/255 (above DarkMaterial.limit = 32/255).
        // A presenter wearing a dark shirt (~2.6/255) must not pull the sunlit room's shadows down.
        let size = CGSize(width: 96, height: 48)
        let rgba = (0..<4608).map { i -> SIMD4<Float> in
            let x = i % 96
            let codes: Int = x < 24 ? (37 + i % 5) : 175
            let y = Float(codes) / 255
            return SIMD4(y, y, y, 1)
        }
        let roomImage = CIImage(bitmapData: rgba.withUnsafeBytes { Data($0) }, bytesPerRow: 96 * 16,
                                size: size, format: .RGBAf, colorSpace: srgb)
        let ctx = CIContext(options: [.workingColorSpace: linear])
        let material = try XCTUnwrap(DarkMaterial.room(roomImage, context: ctx))
        XCTAssertGreaterThan(material.tail.y * 255, 32)
        let shirt = try patch(1.5, 2.6, 4.5)
        var tone = RoomTone()
        tone.observeBlack(presenter: shirt, material: material)
        XCTAssertEqual(tone.value.source, .zero)
        let out = render([37, 80, 175], tone)
        XCTAssertEqual(out[0], 37, accuracy: 0.1)
        XCTAssertEqual(out[1], 80, accuracy: 0.1)
    }
}
