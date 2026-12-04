import CoreImage
import XCTest
@testable import LiveSplat

final class CaptureLumaTests: XCTestCase {
    private let codes = (0..<128).map { UInt8(30 + (37*$0 % 125)) }
    private let matte = (0..<128).map { UInt8($0 < 64 ? 255 : 0) }

    private func shifted(_ c: UInt8, by ev: Double) -> UInt8 {
        let x = Double(c)/255
        let linear = (x < 0.081 ? x / 4.5 : pow((x+0.099)/1.099, 1/0.45)) * exp2(ev)
        return UInt8(clamping: Int(((linear < 0.018 ? 4.5*linear : 1.099*pow(linear,0.45)-0.099)*255).rounded()))
    }
    private func sample(_ values: [UInt8]) -> CaptureLuma.Sample {
        .init(codes: values, matte: matte, sRGB: false)
    }

    func testCorroboratedExposureAndImmediateNeutralReturn() {
        for ev in [-1.0, 1.0] {
            var meter = CaptureLuma()
            meter.observe(sample(codes), seconds: 1)
            meter.observe(sample(codes.map { shifted($0, by: ev) }), seconds: 10)
            XCTAssertEqual(meter.exposureEV, ev, accuracy: 0.025)
            meter.observe(sample(codes), seconds: 1/30)
            XCTAssertEqual(meter.exposureEV, 0)
        }
    }

    func testMovingPresenterDoesNotDropEstablishedGainOnAnUnchangedTake() {
        var meter = CaptureLuma()
        meter.observe(sample(codes), seconds: 1)
        let brighter = codes.map { shifted($0, by: 1) }
        meter.observe(sample(brighter), seconds: 10)
        var pose = brighter
        for step in 0..<20 {
            for i in 0..<64 where i % 20 == step { pose[i] = brighter[(i+19)%64] }
            meter.observe(sample(pose), seconds: 1/30)
            XCTAssertGreaterThan(meter.exposureEV, 0.95)
        }
        meter.observe(sample(codes), seconds: 1/30)
        XCTAssertEqual(meter.exposureEV, 0)
    }

    func testBlackPointRequiresBothRegionsAndClearsOnNeutralOrSceneCut() {
        let ramp = (0..<256).map { UInt8(12 + ($0 % 128)*215/127) }
        let labels = ramp.indices.map { UInt8($0 < 128 ? 255 : 0) }
        let lifted = ramp.map { UInt8((0.82*Double($0)+22).rounded()) }
        let base = CaptureLuma.Sample(codes:ramp, matte:labels, sRGB:false)
        var meter = CaptureLuma()
        meter.observe(base, seconds:1)
        for onlyPerson in [true,false] {
            let mixed = ramp.indices.map { ($0<128) == onlyPerson ? lifted[$0] : ramp[$0] }
            meter.observe(.init(codes:mixed,matte:labels,sRGB:false), seconds:10)
            XCTAssertNil(meter.black.confirmed)
            meter.observe(base, seconds:1)
        }
        let both = CaptureLuma.Sample(codes:lifted,matte:labels,sRGB:false)
        meter.observe(both, seconds:10)
        XCTAssertEqual(meter.black.confirmed?.offset ?? 0, 22, accuracy:1)
        XCTAssertEqual(meter.black.confirmed?.slope ?? 1, 0.82, accuracy:0.015)
        XCTAssertEqual(meter.exposureEV, 0)
        meter.observe(base, seconds:1/30)
        XCTAssertNil(meter.black.confirmed)
        meter.observe(both, seconds:10)
        meter.observe(.init(codes:Array(ramp.reversed()),matte:labels,sRGB:false), seconds:1/30)
        XCTAssertNil(meter.black.confirmed)
        XCTAssertEqual(meter.exposureEV, 0)
    }

    func testSceneCutDiscardsGainAndSeedsTheNewTake() {
        let other = Array(codes.reversed())
        var meter = CaptureLuma()
        meter.observe(sample(codes), seconds: 1)
        meter.observe(sample(codes.map { shifted($0, by: 1) }), seconds: 10)
        meter.observe(sample(other), seconds: 1/30)
        XCTAssertEqual(meter.exposureEV, 0)
        meter.observe(sample(other.map { shifted($0, by: -1) }), seconds: 10)
        XCTAssertEqual(meter.exposureEV, -1, accuracy: 0.025)
        meter.observe(nil, seconds: 1/30)
        XCTAssertEqual(meter.exposureEV, 0)
    }

    func testOneSidedChangeAndFeaturelessBackdropCannotEstablishGain() {
        for alterPerson in [true,false] {
            var meter = CaptureLuma()
            meter.observe(sample(codes), seconds: 1)
            let mixed = codes.indices.map { ($0 < 64) == alterPerson ? shifted(codes[$0], by: 1) : codes[$0] }
            meter.observe(sample(mixed), seconds: 10)
            XCTAssertEqual(meter.exposureEV, 0)
        }
        let flat = codes.indices.map { $0 < 64 ? codes[$0] : 90 }
        var meter = CaptureLuma()
        meter.observe(sample(flat), seconds: 1)
        meter.observe(sample(flat.map { shifted($0, by: -1) }), seconds: 10)
        XCTAssertEqual(meter.exposureEV, 0)
    }
}
