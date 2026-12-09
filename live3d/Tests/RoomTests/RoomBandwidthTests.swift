import XCTest
import CoreVideo
@testable import LiveSplat

final class RoomBandwidthTests: XCTestCase {
    func testNaturalFloorAndIndependentCameraVariances() {
        let floor = CameraLensFit.naturalFloor(wallMetres: 3.8)
        XCTAssertEqual(floor, 0.70, accuracy: 1e-12)
        XCTAssertGreaterThan(CameraLensFit.naturalFloor(wallMetres: 0.66), 0)
        let resolution = CameraLensFit.upscaleSigma(cameraSize: CGSize(width:640, height:480))
        let denoise = CameraLensFit.lowLightSigma(grainRMS:4, lux:10, iso:2000)
        let applied = CameraLensFit.combineBlur(dofFloor:floor, cameraResolutionSigma:resolution, lowLightSigma:denoise)
        XCTAssertEqual(applied * applied, floor * floor + resolution * resolution + denoise * denoise, accuracy:1e-10)
        XCTAssertGreaterThan(applied, 0.9)
        XCTAssertEqual(CameraLensFit.combineBlur(dofFloor:floor, cameraResolutionSigma:resolution, lowLightSigma:denoise,
                                                measuredBlur:3.2, measuredIncludesWallDoF:true), 3.2)
    }

    func testOutputFeedbackStopsAtTheOpticalFloorAndHoldsAMatch() {
        let target = RoomBandwidth.Reading(sharpness:0.32, noise:0.5, chroma:0.5)
        func next(_ sharp: Double, floor: Double) -> Double {
            RoomBandwidth.nextBlur(applied:floor, pair:.init(person:target, room:.init(sharpness:sharp,noise:0.5,chroma:0.5)), floor:floor)
        }
        XCTAssertGreaterThan(next(0.49, floor:0.9), 1.2)
        XCTAssertEqual(next(0.22, floor:0.70), 0.70)
        XCTAssertEqual(next(0.32, floor:2.8), 2.8)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline:0.7, lens:2.8, matched:4.1, wall:2.8), 2.8)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline:0.7, lens:2.8, matched:1.1, wall:2.8), 2.8)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline:0.7, lens:1.3, matched:0.2, wall:nil), 0.7)
    }

    func testDetailCorrectionNeedsPersistentEvidenceAtTheFloor() {
        var fit = RoomBandwidth.DetailEvidence()
        XCTAssertFalse(fit.observe(ratio:0.7, at:0, atFloor:true))
        XCTAssertTrue(fit.observe(ratio:0.7, at:0.2, atFloor:true))
        XCTAssertFalse(fit.observe(ratio:0.7, at:0.4, atFloor:false))
        XCTAssertFalse(fit.observe(ratio:0.7, at:0.6, atFloor:true))
        XCTAssertFalse(fit.observe(ratio:1.0, at:0.8, atFloor:true))
        XCTAssertFalse(fit.observe(ratio:0.92, at:1.0, atFloor:true))
        XCTAssertFalse(fit.observe(ratio:0.92, at:1.2, atFloor:true))
        XCTAssertFalse(fit.observe(ratio:0.7, at:2.5, atFloor:true))
    }

    func testSyntheticGrainSuppliesOnlyMissingVariance() {
        XCTAssertEqual(CameraGrain.matchedAmplitude(applied:0, desired:0.3, observed:0.4), 0)
        XCTAssertEqual(CameraGrain.matchedAmplitude(applied:0.4, desired:0.4, observed:0.4), 0.4)
        let missing = CameraGrain.matchedAmplitude(applied:0, desired:2, observed:0.5)
        XCTAssertGreaterThan(missing, 1.5)
        XCTAssertLessThan(CameraGrain.matchedAmplitude(applied:missing, desired:1, observed:2), missing)
        XCTAssertEqual(CameraGrain.matchedAmplitude(applied:0.4, desired:.nan, observed:0.4), 0.4)
    }

    func testMeasuredCameraBandsSurviveOutputMatching() {
        XCTAssertEqual(CameraGrain.outputBands(peak:3, measured:SIMD4(1,2,4,0.5)), SIMD4(0.75,1.5,3,0.5))
        XCTAssertEqual(CameraGrain.outputBands(peak:0.5, measured:.zero), SIMD4(0.5,0.5,0.5,0))
        XCTAssertEqual(CameraGrain.outputBands(peak:0, measured:.zero), .zero)
    }

    func testMeterReadsIdenticalRegionsAndRejectsAnEmptyMatte() throws {
        let w = 640, h = 360
        var surface: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,nil,&surface),kCVReturnSuccess)
        let pb = try XCTUnwrap(surface)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb))
        for row in 0..<h {
            let p = base.advanced(by:row*CVPixelBufferGetBytesPerRow(pb)).assumingMemoryBound(to:UInt8.self)
            for x in 0..<w {
                let bar = (x % 40 < 20 ? 70 : 150)
                let value = UInt8(bar + (x + row) % 3)
                for i in 0..<3 { p[4*x+i] = value }
                p[4*x+3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let gridWidth = 160, gridHeight = 90
        let mask = (0..<gridWidth*gridHeight).map { UInt8($0%gridWidth < gridWidth/2 ? 255 : 0) }
        let match = try XCTUnwrap(RoomBandwidth.measure(pb,coverage:mask,columns:gridWidth,rows:gridHeight))
        XCTAssertEqual(match.room.sharpness / match.person.sharpness, 1, accuracy:0.08)
        XCTAssertEqual(try XCTUnwrap(match.room.noise) / XCTUnwrap(match.person.noise), 1, accuracy:0.08)
        XCTAssertEqual(match.room.chroma, 0)
        XCTAssertNil(RoomBandwidth.measure(pb,coverage: [UInt8](repeating:0,count:mask.count),columns:gridWidth,rows:gridHeight))
    }
}
