import CoreImage
import simd
import XCTest
@testable import LiveSplat

final class CameraLightTests: XCTestCase {
    private func linearGain(_ face: Double?, seat: Double, peak: Double? = nil) -> Double {
        var meter = RoomExposure()
        meter.meter(face: face, seat: seat, peak: peak, highlight: 1)
        meter.step(seconds: 100)
        return meter.seatGain
    }

    func testDarkAndFairDiffuseFacesGiveTheSameAuthoredLevelInsideThePrior() {
        let seat = 0.6
        for reflectance in [0.12, 0.18, 0.35, 0.55] {
            XCTAssertEqual(linearGain(reflectance * seat / 0.5, seat: seat), 1, accuracy: 1e-8)
        }
    }

    func testExtremeCheeksUseTheNearestReflectanceBound() {
        XCTAssertEqual(linearGain(0.005, seat: 1), 0.005 * 0.5 / 0.12, accuracy: 1e-8)
        XCTAssertEqual(linearGain(0.95, seat: 0.5), 0.95 / 0.55, accuracy: 1e-8)
    }

    func testBrightWallCapsAnOtherwisePositiveCorrection() {
        XCTAssertEqual(linearGain(0.95, seat: 0.8, peak: 1.25), 0.8, accuracy: 1e-8)
    }

    func testAbsentCameraOrSeatReadingStartsAtAuthoredExposureWithoutSensor() {
        XCTAssertEqual(linearGain(nil, seat: 0.6), 1)
        XCTAssertEqual(linearGain(0.15, seat: 0), 1)
        XCTAssertEqual(linearGain(.nan, seat: 0.6), 1)
    }

    func testFaceLossHoldsTheLastExposureTargetAndCameraResetClearsIt() {
        var meter = RoomExposure()
        meter.meter(face: 0.95, seat: 0.5, peak: nil, highlight: 1)
        meter.meter(face: nil, seat: 0.5, peak: nil, highlight: 1)
        meter.step(seconds: 100)
        XCTAssertEqual(meter.seatGain, 0.95 / 0.55, accuracy: 1e-7)
        meter.reset(trimEV: -0.5)
        XCTAssertEqual(meter.seatGain, 1)
        XCTAssertEqual(meter.value, exp2(-0.5), accuracy: 1e-7)
    }

    func testSwitchStartsAtNewRoomExposureAndPreservesManualTrim() {
        var meter = RoomExposure()
        meter.restoreEV(-0.5, applied: -0.5)
        meter.meter(face: 0.95, seat: 0.5, peak: nil, highlight: 1)
        meter.step(seconds: 1.0 / 30, enteringRoom: true)
        let first = meter.value
        meter.step(seconds: 5)
        XCTAssertEqual(first, meter.value)
        XCTAssertEqual(first, 0.95 / 0.55 * exp2(-0.5), accuracy: 0.000001)
    }

    func testEasingUsesCaptureTimeAcrossFrameRates() {
        for fps in [24, 30, 60] {
            var meter = RoomExposure()
            var white = CameraLight()
            meter.meter(face: 0.95, seat: 0.5, peak: nil, highlight: 1)
            white.observe(70)
            for _ in 0..<(5 * fps) {
                meter.step(seconds: 1 / Double(fps))
                white.step(seconds: 1 / Double(fps))
            }
            XCTAssertEqual(log2(meter.seatGain), log2(0.95 / 0.55) * (1 - exp(-2)), accuracy: 1e-7)
            XCTAssertEqual(white.residual, 70 * (1 - exp(-2)), accuracy: 1e-7)
        }
    }

    func testStateSensorRejectsOneObstructionAndResetsOnCameraHandoff() {
        let state = StateMix()
        for value in [600.0, 0, 600] { state.feed(lux: value, kelvin: 5500) }
        XCTAssertEqual(state.lux, 600)
        state.feed(lux: nil, kelvin: nil)
        XCTAssertNil(state.lux)
        state.feed(lux: 2, kelvin: 3000)
        XCTAssertEqual(state.lux, 2)
        state.resetCamera()
        state.feed(lux: 1000, kelvin: 5500)
        XCTAssertEqual(state.lux, 1000)
    }

    func testUnderlitSeatUsesCheekAndHonoursHighlights() {
        XCTAssertEqual(linearGain(0.12, seat: 0.025), 0.12 * 0.5 / (0.025 * 0.55), accuracy: 1e-7)
        XCTAssertEqual(linearGain(0.12, seat: 0.025, peak: 0.5), 2, accuracy: 1e-7)
    }

    func testHighlightLimitReleasesWhenFaceIsTemporarilyLost() {
        var meter = RoomExposure()
        meter.meter(face: 0.12, seat: 0.025, peak: 2, highlight: 1)
        meter.step(seconds: 100)
        XCTAssertEqual(meter.seatGain, 0.5, accuracy: 1e-8)
        meter.meter(face: nil, seat: 0.025, peak: 0.25, highlight: 1)
        meter.step(seconds: 100)
        XCTAssertEqual(meter.seatGain, 4, accuracy: 1e-8)
    }

    func testWarmPracticalUnderADifferentKeyKeepsWarmth() throws {
        let key = PersonLight.rgb(kelvin: 2700)
        let practical = PersonLight.rgb(kelvin: 3800)
        let balance = SIMD3<Double>(CameraLight().balance(seat: key, roomLight: practical))
        let shown = PersonLight.kelvin(try XCTUnwrap(PersonLight.xy(practical * balance)))
        XCTAssertGreaterThan(shown, 3800)
        XCTAssertLessThan(shown, PersonLight.neutralK)
        let y = SIMD3<Double>(0.2126, 0.7152, 0.0722)
        XCTAssertEqual(simd_dot(key * balance, y), simd_dot(key, y), accuracy: 1e-6)
    }

    func testWarmNightRetainsWarmthEvenWithoutAnEyeReading() {
        var white = CameraLight()
        white.observe(nil)
        white.step(seconds: 3)
        let seat = PersonLight.rgb(kelvin: 2800) * 0.1
        let result = seat * SIMD3<Double>(white.balance(seat: seat, roomLight: seat))
        let mired = 1e6 / PersonLight.kelvin(PersonLight.xy(result)!)
        XCTAssertGreaterThan(mired, PersonLight.neutralM)
        XCTAssertEqual(mired, 1e6 / 2800 - 100, accuracy: 3)
        let weights = SIMD3<Double>(0.2126, 0.7152, 0.0722)
        XCTAssertEqual(simd_dot(result, weights), simd_dot(seat, weights), accuracy: 1e-6)
    }

    func testDaylightSensorCastYieldsToMeasuredNeutralEyes() {
        var light = CameraLight()
        let seat = PersonLight.rgb(kelvin: PersonLight.neutralK)
        func balance(_ daylight: Double, _ ambient: Double?) -> SIMD3<Float> {
            light.balance(seat: seat, roomLight: seat, daylight: daylight, ambientKelvin: ambient)
        }
        let neutral = balance(1, nil)
        XCTAssertEqual(balance(0, 5500), neutral)
        let warm = balance(1, 5500)
        XCTAssertGreaterThan(warm.x / warm.z, neutral.x / neutral.z)
        light.observe(0)
        light.step(seconds: 1)
        let fading = balance(1, 5500)
        XCTAssertLessThan(fading.x / fading.z, warm.x / warm.z)
        XCTAssertGreaterThan(fading.x / fading.z, neutral.x / neutral.z)
        light.step(seconds: 120)
        XCTAssertEqual(balance(1, 5500), neutral)
    }

    func testUncorroboratedOrChromaticEyesDoNotMoveWhite() {
        let warm = PersonLight.rgb(kelvin: 4000)
        XCTAssertNil(CameraLight.residual(left: warm, right: nil))
        XCTAssertNil(CameraLight.residual(left: warm, right: PersonLight.rgb(kelvin: 7000)))
        XCTAssertNil(CameraLight.residual(left: SIMD3(1, 4, 1), right: SIMD3(1, 4, 1)))
        var white = CameraLight()
        white.observe(60)
        white.observe(nil)
        white.step(seconds: 100)
        XCTAssertEqual(white.residual, 60, accuracy: 1e-7)
    }

    func testAgreedEyeWhiteMovesInTheMeasuredDirectionAndIsBounded() {
        let warm = PersonLight.rgb(kelvin: 3200)
        XCTAssertEqual(CameraLight.residual(left: warm, right: warm), 100)
        let cool = PersonLight.rgb(kelvin: 8500)
        XCTAssertLessThan(CameraLight.residual(left: cool, right: cool)!, 0)
    }

    func testUnresolvedAndUniformEyeRegionsAreUnmeasured() {
        let image = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 24, height: 16))
        XCTAssertNil(CameraLight.eyeWhite(image, contour: [], context: CIContext()))
        let eye = [CGPoint(x: 3, y: 4), CGPoint(x: 17, y: 3), CGPoint(x: 20, y: 6), CGPoint(x: 9, y: 8)]
        XCTAssertNil(CameraLight.eyeWhite(image, contour: eye, context: CIContext()))
    }

    func testEyeReadingIgnoresPixelsOutsideTheLandmarks() throws {
        let frame = CGRect(x: 0, y: 0, width: 64, height: 36)
        let eye = CGRect(x: 20, y: 12, width: 20, height: 8)
        let contour = [CGPoint(x: eye.minX, y: eye.minY), CGPoint(x: eye.maxX, y: eye.minY),
                       CGPoint(x: eye.maxX, y: eye.maxY), CGPoint(x: eye.minX, y: eye.maxY)]
        func reading(background: CIColor) throws -> SIMD3<Double> {
            let black = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: eye)
            let sclera = CIImage(color: CIColor(red: 0.70, green: 0.65, blue: 0.60))
                .cropped(to: CGRect(x: eye.midX, y: eye.minY, width: eye.width / 2, height: eye.height))
            let image = sclera.composited(over: black).composited(over: CIImage(color: background).cropped(to: frame))
            return try XCTUnwrap(CameraLight.eyeWhite(image, contour: contour, context: CIContext()))
        }
        let left = try reading(background: .red), right = try reading(background: .blue)
        XCTAssertEqual(left, right)
        XCTAssertGreaterThan(try XCTUnwrap(CameraLight.residual(left: left, right: right)), 0)
    }

    func testUnclippedWarmLampThroughBothAnalyticRoomViews() throws {
        let extent = CGRect(x: 0, y: 0, width: 2, height: 2)
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let context = CIContext()
        let seat = PersonLight.rgb(kelvin: 3500)
        let lamp = PersonLight.rgb(kelvin: 2800)
        let gain = SIMD3<Double>(CameraLight().balance(seat: seat, roomLight: seat))
        for name in ["camera", "pbr_neutral"] {
            let view = try XCTUnwrap(RoomView(field: name, directory: FileManager.default.temporaryDirectory))
            func renderedMired(_ rgb: SIMD3<Double>) throws -> Double {
                let c = rgb * gain
                let color = CIColor(red: c.x, green: c.y, blue: c.z, colorSpace: space)!
                let result = view.render(CIImage(color: color).cropped(to: extent), glare: CIImage(color: .black),
                                         sensor: CIVector(x: 0.7, y: 4, z: 4, w: 0),
                                         center: CIVector(x: 1, y: 1), gain: 1, extent: extent)
                var p = SIMD4<Float>.zero
                context.render(result, toBitmap: &p, rowBytes: 16,
                               bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: space)
                let xy = try XCTUnwrap(PersonLight.xy(SIMD3(Double(p.x), Double(p.y), Double(p.z))))
                return 1e6 / PersonLight.kelvin(xy)
            }
            XCTAssertGreaterThan(try renderedMired(lamp * 0.5), try renderedMired(seat * 0.2), name)
        }
    }

    func testISPWhiteBalanceResidualAcrossLightingAndSensorDisagreement() throws {
        let unity = SIMD3<Double>(1, 1, 1)
        // Settled MacBook Pro in daylight (5450 K ALS, 5504 K ISP, applied == computed): near zero cast.
        let daylight = try XCTUnwrap(CameraLight.ispResidual(ambientKelvin: 5450, cameraCCT: 5504, gainRatio: unity))
        XCTAssertEqual(daylight, 1e6 / 5450 - 1e6 / 5504, accuracy: 0.5)

        // Office fluorescent LED (4100 K ALS, 4150 K ISP): near zero cast.
        let office = try XCTUnwrap(CameraLight.ispResidual(ambientKelvin: 4100, cameraCCT: 4150, gainRatio: unity))
        XCTAssertEqual(office, 1e6 / 4100 - 1e6 / 4150, accuracy: 0.5)

        // Warm tungsten night where camera partially neutralizes (2900 K room, 3400 K camera): warm residual.
        let warmNight = try XCTUnwrap(CameraLight.ispResidual(ambientKelvin: 2900, cameraCCT: 3400, gainRatio: unity))
        XCTAssertEqual(warmNight, 1e6 / 2900 - 1e6 / 3400, accuracy: 0.5)
        XCTAssertGreaterThan(warmNight, 40)

        // Wild disagreement (e.g. cool blue screen hitting lid ALS at 5500 K while warm lamp lights face at 3100 K): rejected.
        XCTAssertNil(CameraLight.ispResidual(ambientKelvin: 5500, cameraCCT: 3100, gainRatio: unity))

        // Desktop Mac without ALS: applied vs computed gain mismatch still reports residual cast; unity stays 0.
        XCTAssertEqual(try XCTUnwrap(CameraLight.ispResidual(ambientKelvin: nil, cameraCCT: 5500, gainRatio: unity)), 0, accuracy: 0.5)
        let warmGains = PersonLight.rgb(kelvin: 4500) / PersonLight.rgb(kelvin: PersonLight.neutralK)
        let desktopWarm = try XCTUnwrap(CameraLight.ispResidual(ambientKelvin: nil, cameraCCT: 3200, gainRatio: warmGains))
        XCTAssertGreaterThan(desktopWarm, 40)

        // USB webcam with neither ALS nor ISP gains: nil (safe neutral fallback).
        XCTAssertNil(CameraLight.ispResidual(ambientKelvin: nil, cameraCCT: nil, gainRatio: nil))
    }

    func testEyelidSkinRimAndPinkCastBelowLocusAreRejected() throws {
        // Pinkish eyelid/skin chromaticity (negative Duv below Planckian locus,
        // measured from a live webcam eye contour) must never read as a warm illuminant.
        let pinkEyelid = SIMD3<Double>(1.307, 0.929, 0.805)
        XCTAssertNil(CameraLight.residual(left: pinkEyelid, right: pinkEyelid))

        // Bright eyelid skin along the outer rim of the eye landmark polygon must
        // be excluded by the contour inset so neutral interior sclera still reads neutral.
        let frame = CGRect(x: 0, y: 0, width: 64, height: 36)
        let eye = CGRect(x: 16, y: 10, width: 32, height: 14)
        let contour = [CGPoint(x: eye.minX, y: eye.minY), CGPoint(x: eye.maxX, y: eye.minY),
                       CGPoint(x: eye.maxX, y: eye.maxY), CGPoint(x: eye.minX, y: eye.maxY)]
        let eyelidSkin = CIImage(color: CIColor(red: 0.85, green: 0.58, blue: 0.48)).cropped(to: frame)
        let inner = eye.insetBy(dx: 4, dy: 2)
        let pupil = CIImage(color: CIColor(red: 0.08, green: 0.08, blue: 0.08))
            .cropped(to: CGRect(x: inner.minX, y: inner.minY, width: inner.width / 2, height: inner.height))
        let sclera = CIImage(color: CIColor(red: 0.62, green: 0.62, blue: 0.62))
            .cropped(to: CGRect(x: inner.midX, y: inner.minY, width: inner.width / 2, height: inner.height))
        let image = sclera.composited(over: pupil).composited(over: eyelidSkin)
        let sample = try XCTUnwrap(CameraLight.eyeWhite(image, contour: contour, context: CIContext()))
        let residual = try XCTUnwrap(CameraLight.residual(left: sample, right: sample))
        XCTAssertEqual(residual, 0, accuracy: 2)
    }

    func testLampStaysWarmerThanRoomWhiteAtBothCorrectionLimits() {
        let neutral = SIMD3<Float>(1, 1, 1)
        let lamp = SIMD3<Float>(1.3, 1, 0.7)
        for delta in [-100.0, 0, 100] {
            var white = CameraLight()
            white.observe(delta)
            white.step(seconds: 100)
            let balance = white.balance(seat: SIMD3<Double>(neutral), roomLight: SIMD3<Double>(neutral))
            let a = lamp * balance, b = neutral * balance
            XCTAssertGreaterThan(a.x/a.z, b.x/b.z)
        }
    }
}
