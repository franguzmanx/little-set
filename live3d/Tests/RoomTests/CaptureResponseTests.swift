import XCTest
@testable import LiveSplat

final class CaptureResponseTests: XCTestCase {
    func sample(person: SIMD4<Float>, wall: SIMD4<Float>) -> CaptureResponse.Sample {
        .init(pixels: Array(repeating: person, count: 64) + Array(repeating: wall, count: 64),
              matte: Array(repeating: 1, count: 64) + Array(repeating: 0, count: 64))
    }

    func testExposureEvidenceForChromaRejectsAWallOnlyChange() {
        var meter = CaptureResponse()
        let a = SIMD4<Float>(0.2, 0.12, 0.08, 1), b = SIMD4<Float>(0.3, 0.2, 0.4, 1)
        meter.observe(sample(person: a, wall: b))
        XCTAssertEqual(meter.exposureEV, 0)
        for factor: Float in [2, 0.5, 1] {
            meter.observe(sample(person: a * factor, wall: b * factor))
            XCTAssertEqual(meter.exposureEV, Double(log2(factor)), accuracy: 0.00001)
        }
        meter.observe(sample(person: a, wall: b / 4))
        XCTAssertEqual(meter.exposureEV, 0)
    }

    func testCastNeedsNoEyeOrNeutralSurfaceAndPreservesSeatLuma() {
        var meter = CaptureResponse()
        let a = SIMD4<Float>(0.2, 0.12, 0.08, 1), b = SIMD4<Float>(0.3, 0.2, 0.4, 1)
        meter.observe(sample(person: a, wall: b))
        let change = SIMD4<Float>(1.3, 1, 0.6, 1)
        meter.observe(sample(person: a * change, wall: b * change))
        meter.step(seconds: 30)
        let colour = meter.balance(.one, seat: .one)
        XCTAssertEqual(colour.x / colour.y, 1.3, accuracy: 0.001)
        XCTAssertEqual(colour.z / colour.y, 0.6, accuracy: 0.001)
        XCTAssertEqual(colour.x * 0.2126 + colour.y * 0.7152 + colour.z * 0.0722, 1, accuracy: 0.001)
    }

    func testWallRepaintAndAbsentPresenterKeepTheMeasuredWhite() {
        var meter = CaptureResponse()
        let base = SIMD4<Float>(0.20, 0.15, 0.10, 1)
        let warm = base * SIMD4(1.3, 1, 0.65, 1)
        meter.observe(sample(person: base, wall: base))
        meter.observe(sample(person: base, wall: warm))
        XCTAssertEqual(meter.castTarget, .zero)
        meter.observe(sample(person: warm, wall: warm))
        let accepted = meter.castTarget
        XCTAssertNotEqual(accepted, .zero)
        meter.observe(.init(pixels: Array(repeating: base, count: 128), matte: Array(repeating: 0, count: 128)))
        XCTAssertEqual(meter.castTarget, accepted)
    }

    func testChromaCanChangeWithoutExposure() {
        var meter = CaptureResponse()
        let base = SIMD4<Float>(0.25, 0.18, 0.12, 1)
        let grey = SIMD4<Float>(repeating: 0.2126 * base.x + 0.7152 * base.y + 0.0722 * base.z)
        let wall = SIMD4<Float>(0.10, 0.18, 0.28, 1)
        let wallGrey = SIMD4<Float>(repeating: 0.2126 * wall.x + 0.7152 * wall.y + 0.0722 * wall.z)
        meter.observe(sample(person: base, wall: wall))
        let muted = grey + (base - grey) * 0.6
        meter.observe(sample(person: muted, wall: wallGrey + (wall - wallGrey) * 0.6))
        XCTAssertEqual(meter.saturation, 0.6, accuracy: 0.02)
        XCTAssertEqual(meter.exposureEV, 0, accuracy: 0.001)
    }

    func testLargeTemporalDifferencesCannotQualifyATexturedPatchAsFlat() {
        XCTAssertFalse(CameraGrain.flat(range: 31, temporalRMS: 6))
        XCTAssertFalse(CameraGrain.flat(range: 31, temporalRMS: 0.8))
        XCTAssertFalse(CameraGrain.flat(range: 100, temporalRMS: 6))
        XCTAssertTrue(CameraGrain.flat(range: 4, temporalRMS: 0.5))
        XCTAssertFalse(CameraGrain.flat(range: 4, temporalRMS: 8))
        XCTAssertEqual(CameraGrain.deepNoiseScale(measured: Array(repeating: 12, count: 20), atlasRMS: 1), 1)
    }

    func testNoPresenterHoldsTheLastReading() {
        var meter = CaptureResponse()
        let c = SIMD4<Float>(repeating: 0.15)
        meter.observe(sample(person: c, wall: c))
        meter.observe(sample(person: 2*c, wall: 2*c))
        meter.observe(.init(pixels: Array(repeating: c, count: 128), matte: Array(repeating: 0, count: 128)))
        XCTAssertEqual(meter.exposureEV, 1)
    }
}
