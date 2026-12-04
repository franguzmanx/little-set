import CoreImage
import XCTest
@testable import LiveSplat

final class RoomExposureAssetTests: XCTestCase {
    // Scene-linear measurements of each original recipe. A fixed central 1280 × 720
    // view, sampled on the renderer's 64 × 36 grid, keeps this independent of a clip,
    // the ambient sensor and the user's framing. The LUT still comes from the set.
    private let recipes: [(room: String, state: String, seat: Double, peak: Double, gain: Double)] = [
        ("b12_it20_tall", "blue hour", 0.059491765, 0.899140543, 2.44769136),
        ("b12_it20_tall", "day", 0.236098449, 0.784285526, 1.00000000),
        ("b12_it20_tall", "hard sun left", 0.067253983, 0.742867794, 2.43311047),
        ("b12_it20_tall", "hard sun right", 0.113188011, 0.906828980, 1.44570409),
        ("b12_it20_tall", "night", 0.022424705, 0.544236823, 4.04386187),
        ("b12_it20_tall", "overcast", 0.276194445, 0.887860521, 1.00000000),
        ("b13_08_r8", "day", 0.222122112, 8.943170843, 1.00000000),
        ("b13_08_r8", "night", 0.020123282, 3.417307790, 2.96004227),
        ("b13_08_r8", "overcast", 0.216879580, 2.228018143, 1.00000000),
        ("b14_10_r8", "day", 0.117924485, 1.370727298, 1.24981759),
        ("b14_10_r8", "evening", 0.624180312, 1.784742655, 0.95989138),
    ]

    // The neutral-axis readings are for a display-linear face of 0.18 and a
    // highlight of 0.95. These fixtures also run when the original EXRs are absent.
    func testAuthoredStateGainsWithoutAmbientReadings() {
        let readings = [
            "b12_it20_tall": (face: 0.180000007, highlight: 2.200818539),
            "b13_08_r8": (face: 0.179562747, highlight: 10.115375519),
            "b14_10_r8": (face: 0.220000014, highlight: 1.713159084),
        ]
        for sample in recipes {
            guard let reading = readings[sample.room] else { return XCTFail(sample.room) }
            var exposure = RoomExposure()
            exposure.meter(face: reading.face, seat: sample.seat, peak: sample.peak, highlight: reading.highlight)
            exposure.step(seconds: 120)
            XCTAssertEqual(exposure.seatGain, sample.gain, accuracy: 1e-6, sample.room + " " + sample.state)
        }
    }

    func testDirectionalCheeksInReadingDaylightAndLamplight() throws {
        guard let places = ProcessInfo.processInfo.environment["EXPOSURE_TEST_PLACES"] else {
            throw XCTSkip("Reading Room view is installed separately")
        }
        let directory = URL(fileURLWithPath: places).appendingPathComponent("b13_08_r8")
        let json = try XCTUnwrap(RoomCatalog.metadata(in: directory))
        let view = try XCTUnwrap(RoomView(field: json["view"], directory: directory))
        let response = RoomView.ExposureResponse(view: view, whitePoint: .infinity, context: CIContext())
        let highlight = try XCTUnwrap(response.sceneLevel(0.95))
        for (display, contrast): (Float, Float) in [(0.28, 0.47), (0.345, 0.31), (0.347, 0.36), (0.35, 0), (0.35, 0.20)] {
            let face = RoomMatch.Face(luminance: display, side: contrast)
            let old = try XCTUnwrap(response.sceneLevel(display))
            let revised = try XCTUnwrap(face.exposureLevel(confirmedSide: Double(contrast), daylight: 1, sceneLevel: response.sceneLevel))
            XCTAssertEqual(face.exposureLevel(confirmedSide: Double(contrast), daylight: 0, sceneLevel: response.sceneLevel), old)
            if contrast <= 0.20 { XCTAssertEqual(revised, old) } else { XCTAssertGreaterThan(revised, old) }
            for sample in recipes where sample.room == "b13_08_r8" && ["day", "overcast"].contains(sample.state) {
                var original = RoomExposure(), candidate = RoomExposure()
                original.meter(face: old, seat: sample.seat, peak: sample.peak, highlight: highlight)
                candidate.meter(face: revised, seat: sample.seat, peak: sample.peak, highlight: highlight)
                original.step(seconds: 120)
                candidate.step(seconds: 120)
                print("Directional cheek gain", sample.state, display, contrast, old, revised, original.seatGain, candidate.seatGain, highlight / sample.peak)
            }
        }
    }

    func testSettledGainForEveryAuthoredRecipeAtFixedFaceLevelWithoutSensors() throws {
        guard let places = ProcessInfo.processInfo.environment["EXPOSURE_TEST_PLACES"] else {
            throw XCTSkip("Set EXPOSURE_TEST_PLACES to the three original room sets.")
        }
        let context = CIContext()
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        for (room, samples) in Dictionary(grouping: recipes, by: { $0.room }) {
            let directory = URL(fileURLWithPath: places).appendingPathComponent(room)
            let json = try XCTUnwrap(RoomCatalog.metadata(in: directory))
            let states = try XCTUnwrap(json["states"] as? [String: Any])
            XCTAssertEqual(Set(samples.map { $0.state }), Set(states.keys))
            let view = try XCTUnwrap(RoomView(field: json["view"], directory: directory))
            let response = RoomView.ExposureResponse(view: view, whitePoint: .infinity, context: context)
            let highlight = try XCTUnwrap(response.sceneLevel(0.95))
            for display: Float in [0.04, 0.18, 0.6] {
                let face = try XCTUnwrap(response.sceneLevel(display))
                // Verify the inverse independently by sending a neutral patch through
                // the actual authored camera curve, AgX cube or PBR Neutral transform.
                let grey = CIColor(red: face, green: face, blue: face, colorSpace: space)!
                let extent = CGRect(x: 0, y: 0, width: 1, height: 1)
                let rendered = view.render(CIImage(color: grey).cropped(to: extent), glare: CIImage(color: .black),
                    sensor: CIVector(x: 0.7, y: CGFloat.infinity, z: 4, w: 0),
                    center: CIVector(x: 0.5, y: 0.5), gain: 1, extent: extent)
                var pixel = SIMD4<Float>.zero
                context.render(rendered, toBitmap: &pixel, rowBytes: 16, bounds: extent, format: .RGBAf, colorSpace: space)
                XCTAssertEqual(pixel.x * 0.2126 + pixel.y * 0.7152 + pixel.z * 0.0722, display, accuracy: 0.002)
                for sample in samples {
                    var exposure = RoomExposure()
                    exposure.meter(face: face, seat: sample.seat, peak: sample.peak, highlight: highlight)
                    exposure.step(seconds: 120)
                    let low = face * 0.5 / (sample.seat * 0.55)
                    let high = face * 0.5 / (sample.seat * 0.12)
                    let expected = min(max(low, min(1, high)), highlight / sample.peak)
                    XCTAssertEqual(exposure.seatGain, expected, accuracy: 1e-7, room + " " + sample.state)
                    if display == 0.18 {
                        XCTAssertEqual(exposure.seatGain, sample.gain, accuracy: 0.002)
                        print("GAIN27 | \(room) | \(sample.state) | \(exposure.seatGain) | \(face) | \(highlight)")
                    }
                }
            }
        }
    }
}
