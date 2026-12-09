import XCTest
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

    private let plate = RoomBandwidth.Reference(floor: 0.8, neutral: 0.45, trial: 0.24, sharpen: false)

    private func observe(_ fit: inout RoomBandwidth.Fit, _ reading: Double) {
        if let camera = fit.camera.median(adding: reading) { fit.aim(cameraMedian: camera, reference: plate, applied: fit.blur ?? 0.8) }
    }

    func testConfirmedCameraFitSurvivesRoomHandoffAndTransient() throws {
        var fit = RoomBandwidth.Fit()
        for reading in [0.26, 0.26, 0.26] { observe(&fit, reading) }
        for i in 0..<900 { fit.advance(seconds: 1.0/30, at: Double(i)/30, valid: true) }
        let settled = try XCTUnwrap(fit.blur)
        XCTAssertGreaterThan(settled, 1.2)
        var nextRoom = fit
        nextRoom.interrupt()
        for _ in 0..<60 { nextRoom.advance(seconds: 1.0/30, at: 40, valid: false) }
        XCTAssertEqual(nextRoom.blur, settled)
        observe(&nextRoom, 1.0)
        nextRoom.advance(seconds: 1.0/30, at: 40, valid: false)
        XCTAssertEqual(nextRoom.blur, settled)
    }

    func testNoisyInputCannotIntegrateOrOvershoot() throws {
        var fit = RoomBandwidth.Fit()
        for _ in 0..<5 { observe(&fit, 0.32) }
        for i in 0..<900 { fit.advance(seconds: 1.0/30, at: Double(i)/30, valid: true) }
        let initial = try XCTUnwrap(fit.blur)
        for i in 0..<240 {
            observe(&fit, i.isMultiple(of: 5) ? 0.12 : 0.32)
            fit.advance(seconds: 1.0/30, at: 40, valid: true)
        }
        XCTAssertEqual(try XCTUnwrap(fit.blur), initial, accuracy: 1e-8)
        var previous = initial
        let target = plate.target(camera: 0.25).blur
        for _ in 0..<900 {
            observe(&fit, 0.25)
            fit.advance(seconds: 1.0/30, at: 40, valid: true)
            let current = try XCTUnwrap(fit.blur)
            XCTAssertGreaterThanOrEqual(current, previous)
            XCTAssertLessThanOrEqual(current, target)
            XCTAssertLessThanOrEqual((current-previous)*30, 0.05 + 1e-12)
            previous = current
        }
        XCTAssertEqual(previous, target, accuracy: 0.001)
    }

    func testLateFirstReadingStartsAtDisplayedBlur() throws {
        var fit = RoomBandwidth.Fit()
        fit.advance(seconds: 0, at: 0, valid: false)
        for _ in 0..<3 { observe(&fit, 0.2) }
        XCTAssertEqual(fit.blur, 0.8)
        fit.advance(seconds: 1.0/30, at: 6, valid: false)
        XCTAssertEqual(fit.blur, 0.8)
        fit.advance(seconds: 1.0/30, at: 6.1, valid: true)
        XCTAssertEqual(try XCTUnwrap(fit.blur), 0.8+0.05/30, accuracy: 1e-12)
    }

    func testIndependentInputRegionsAndEmptyMatte() throws {
        let w = 640, h = 360, columns = 80, rows = 45
        let y = (0..<w*h).map { Float(($0 % w) % 40 < 20 ? 70 : 150) + Float($0 % 3) }
        let mask = (0..<columns*rows).map { UInt8($0%columns < columns/2 ? 255 : 0) }
        func read(_ mask: [UInt8], _ person: Bool) -> Double? {
            RoomBandwidth.sharpness(luma: y, width: w, height: h, coverage: mask, columns: columns, rows: rows, person: person)
        }
        let room = try XCTUnwrap(read(mask, false)), presenter = try XCTUnwrap(read(mask, true))
        XCTAssertEqual(room/presenter, 1, accuracy: 0.08)
        XCTAssertNil(read([UInt8](repeating: 0, count: mask.count), true))
    }

    func testSharpeningUsesTheMeasuredFloorAndNeverAddsWallDefocus() {
        let sharpener = RoomBandwidth.Reference(floor: 0.7, neutral: 0.4, trial: 0.5, sharpen: true)
        let target = sharpener.target(camera: 0.5)
        XCTAssertEqual(target.blur, 0.7)
        XCTAssertEqual(target.detail, 1, accuracy: 1e-12)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: 0.7, lens: 2.8, matched: 4.1, wall: 2.8), 2.8)
    }
}
