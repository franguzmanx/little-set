import CoreImage
import XCTest
@testable import LiveSplat

final class CaptureLumaTests: XCTestCase {
    func testOpeningRequiresWideBrightUnmaskedBackgroundOnTheMeasuredSide() {
        for right in [false, true] {
            var codes = [UInt8](repeating: 90, count: 32 * 18)
            var matte = [UInt8](repeating: 0, count: codes.count)
            let column = right ? 30 : 0
            func sample() -> CaptureLuma.Sample { .init(codes: codes, matte: matte, sRGB: true) }
            for row in 0..<12 { codes[32 * row + column] = 245 }
            XCTAssertFalse(sample().brightOpening(onRight: right))
            for row in 0..<5 { codes[32 * row + column + 1] = 235 }
            XCTAssertTrue(sample().brightOpening(onRight: right))
            XCTAssertFalse(sample().brightOpening(onRight: !right))
            matte[column] = 255
            XCTAssertFalse(sample().brightOpening(onRight: right))
        }
    }

    func testRimIgnoresBrightBackgroundAndRequiresOpaquePairs() throws {
        func buffer(_ format: OSType, width: Int, height: Int, fill: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
            var result: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, nil, &result), kCVReturnSuccess)
            let pb = try XCTUnwrap(result)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pb, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let bytes = format == kCVPixelFormatType_32BGRA ? 4 : 1
            for row in 0..<height {
                let start = pixels + row * CVPixelBufferGetBytesPerRow(pb)
                for x in 0..<width {
                    for c in 0..<bytes { start[x*bytes+c] = fill(x, row) }
                }
            }
            return pb
        }
        let face = CGRect(x: 0.3, y: 0.45, width: 0.4, height: 0.4)
        let mask = try buffer(kCVPixelFormatType_OneComponent8, width: 100, height: 80) { x, _ in
            (30..<70).contains(x) ? 255 : 0
        }
        for side in [-1, 0, 1] {
            let camera = try buffer(kCVPixelFormatType_32BGRA, width: 200, height: 160) { x, y in
                if x >= 140 { return 255 }
                guard y < 80 else { return 70 }
                return (x < 100 ? -1 : 1) == side ? 170 : 70
            }
            XCTAssertEqual(CaptureLuma.rimVote(camera: camera, people: mask, face: face), side)
            let partial = try buffer(kCVPixelFormatType_OneComponent8, width: 100, height: 80) { x, _ in
                (30..<70).contains(x) ? 230 : 0
            }
            XCTAssertNil(CaptureLuma.rimVote(camera: camera, people: partial, face: face))
        }
    }

    func testOnlyUnmaskedPaleBackgroundCanDriveWarmth() throws {
        func make(_ format: OSType) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 32, 18, format, nil, &buffer), kCVReturnSuccess)
            return try XCTUnwrap(buffer)
        }
        let camera = try make(kCVPixelFormatType_32BGRA)
        let mask = try make(kCVPixelFormatType_OneComponent8)
        func sample(_ visible: Int, measure: Bool = true) throws -> CaptureLuma.Sample {
            for buffer in [camera, mask] {
                XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
                for y in 0..<18 {
                    let row = bytes + y * CVPixelBufferGetBytesPerRow(buffer)
                    for x in 0..<32 {
                        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8 {
                            row[x] = x < visible ? 0 : 255
                        } else {
                            row[4*x] = x < 10 ? 160 : 190
                            row[4*x+1] = 175
                            row[4*x+2] = x < 10 ? 190 : 160
                            row[4*x+3] = 255
                        }
                    }
                }
            }
            return try XCTUnwrap(CaptureLuma.Sample(camera: camera, people: mask, measureColor: measure))
        }
        XCTAssertNil(try sample(1).backgroundWarmth)
        XCTAssertNil(try sample(10, measure: false).backgroundWarmth)
        XCTAssertEqual(try XCTUnwrap(sample(10).backgroundWarmth), 30.0 / 255, accuracy: 0.0001)
        XCTAssertLessThan(try XCTUnwrap(sample(32).backgroundWarmth), 0)
    }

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
