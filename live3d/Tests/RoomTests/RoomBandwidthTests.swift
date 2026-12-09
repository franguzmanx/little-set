import CoreImage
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

    private func point(_ blur: Double, _ detail: Double, _ sharp: Double, noise: Double = 0.3) -> RoomBandwidth.Point {
        .init(blur: blur, detail: detail, bare: .init(sharp: sharp, noise: noise),
              grained: .init(sharp: sharp, noise: hypot(noise,2)))
    }

    private func acquire(_ fit: inout RoomBandwidth.Fit, camera: Double, room: RoomBandwidth.Reference) {
        for _ in 0..<3 { fit.camera.add(.init(sharp: camera, noise: 1)) }
        fit.aim(reference: room, applied: fit.blur ?? 0.8, appliedGrain: 0.5)
    }

    func testRoomHandoffUsesHeldCameraAndNewPlateCurve() throws {
        var fit = RoomBandwidth.Fit()
        let first = RoomBandwidth.Reference(points: [point(0.8,0,0.5),point(1.8,0,0.25)])
        acquire(&fit, camera: 0.30, room: first)
        for i in 0..<240 { fit.advance(seconds: 1.0/30, at: Double(i)/30, valid: true) }
        let settled = try XCTUnwrap(fit.blur)
        XCTAssertEqual(settled, 1.6, accuracy: 0.001)
        fit.interrupt()
        let next = RoomBandwidth.Reference(points: [point(0.8,0,0.6),point(2.8,0,0.25)])
        fit.aim(reference: next, applied: settled, appliedGrain: 0.5)
        fit.advance(seconds: 1.0/30, at: 8, valid: false)
        XCTAssertEqual(fit.blur, settled)
        fit.advance(seconds: 1.0/30, at: 8.1, valid: true)
        XCTAssertEqual(try XCTUnwrap(fit.blur), settled + 0.05/30, accuracy: 1e-10)
    }

    func testLateAcquisitionObeysSettledSlew() throws {
        var fit = RoomBandwidth.Fit()
        fit.advance(seconds: 0, at: 0, valid: false)
        let plate = RoomBandwidth.Reference(points: [point(0.8,0,0.45),point(2.2,0,0.18)])
        acquire(&fit, camera: 0.2, room: plate)
        fit.advance(seconds: 1.0/30, at: 6, valid: false)
        XCTAssertEqual(fit.blur, 0.8)
        fit.advance(seconds: 1.0/30, at: 6.1, valid: true)
        XCTAssertEqual(try XCTUnwrap(fit.blur), 0.8+0.05/30, accuracy: 1e-12)
    }

    func testIsolatedCameraOutliersDoNotIntegrateIntoTheSettledFit() throws {
        var fit = RoomBandwidth.Fit()
        let plate = RoomBandwidth.Reference(points: [point(0.8,0,0.5),point(2,0,0.2)])
        acquire(&fit, camera: 0.3, room: plate)
        for i in 0..<900 { fit.advance(seconds: 1.0/30, at: Double(i)/30, valid: true) }
        let locked = try XCTUnwrap(fit.blur)
        for i in 0..<240 {
            fit.camera.add(.init(sharp: i.isMultiple(of: 5) ? 0.12 : 0.30, noise: 1))
            fit.aim(reference: plate, applied: locked, appliedGrain: 0.5)
            fit.advance(seconds: 1.0/30, at: 30+Double(i)/30, valid: true)
        }
        XCTAssertEqual(try XCTUnwrap(fit.blur), locked, accuracy: 1e-9)
    }

    func testGrainAddsOnlyMissingDisplayVariance() {
        let clean = point(1,0,0.25,noise: 0.3).match(noise: 0.5)
        XCTAssertEqual(clean.amplitude, 0.4, accuracy: 1e-9)
        XCTAssertEqual(point(1,0,0.25,noise: 0.7).match(noise: 0.5).amplitude, 0)
    }

    func testFlatResidualFilterRemovesTextureAndKeepsStrongEdges() {
        let w = 64, h = 32
        let pixels: [Float] = (0..<w*h).flatMap { i in
            let x = i % w
            let level: Float = (x < w/2 ? 0.08 : 0.75) + (i.isMultiple(of: 2) ? 0.002 : -0.002)
            return [level, level, level, 1]
        }
        let bounds = CGRect(x: 0,y: 0,width: w,height: h)
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let image = pixels.withUnsafeBytes {
            CIImage(bitmapData: Data($0), bytesPerRow: w*16, size: bounds.size, format: .RGBAf, colorSpace: linear)
        }
        var result = pixels
        let context = CIContext(options: [.workingColorSpace: linear])
        context.render(roomFlatResidual(image, strength: 1), toBitmap: &result, rowBytes: w*16,
                         bounds: bounds, format: .RGBAf, colorSpace: linear)
        XCTAssertLessThan(abs(result[4*10]-result[4*11]), 0.001)
        for x in [31,32] { XCTAssertEqual(result[4*x], pixels[4*x], accuracy: 0.001) }
    }

    func testResidualTransferUsesTheSamePlatePixels() throws {
        let w = 256, h = 160
        let mask = [UInt8](repeating: 0, count: 16*10)
        let pixels: [Float] = (0..<w*h).map { i in
            let x = i % w, y = i / w
            let base: Float = (x/30).isMultiple(of: 2) ? 80 : 140
            return base + (x < w/2 ? ((x+y).isMultiple(of: 2) ? 3 : -3) : 0)
        }
        func residual(at x: Int) throws -> Double {
            let coordinates = (20..<140).map { $0*w+x }
            return try XCTUnwrap(RoomBandwidth.read(luma: pixels,width: w,height: h,coverage: mask,
                                                    columns: 16,rows: 10,person: false,flatPixels: coordinates)).noise
        }
        XCTAssertGreaterThan(try residual(at: 12), 2)
        XCTAssertLessThan(try residual(at: 192), 0.01)
    }

    func testIndependentInputRegionsAndEmptyMatte() throws {
        let w = 640, h = 360, columns = 80, rows = 45
        let y = (0..<w*h).map { Float(($0 % w) % 40 < 20 ? 70 : 150) + Float($0 % 3) }
        let mask = (0..<columns*rows).map { UInt8($0%columns < columns/2 ? 255 : 0) }
        func read(_ mask: [UInt8], _ person: Bool) -> Double? {
            RoomBandwidth.read(luma: y, width: w, height: h, coverage: mask, columns: columns, rows: rows, person: person)?.sharp
        }
        let room = try XCTUnwrap(read(mask, false)), presenter = try XCTUnwrap(read(mask, true))
        XCTAssertEqual(room/presenter, 1, accuracy: 0.08)
        XCTAssertNil(read([UInt8](repeating: 0, count: mask.count), true))
    }

    func testSharpeningUsesTheMeasuredFloorAndNeverAddsWallDefocus() {
        let sharpener = RoomBandwidth.Reference(points: [point(0.7,1,0.5),point(0.7,0,0.4)])
        let target = sharpener.target(camera: .init(sharp: 0.5,noise: 1))!
        XCTAssertEqual(target.blur, 0.7)
        XCTAssertEqual(target.detail, 1, accuracy: 1e-12)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: 0.7, lens: 2.8, matched: 4.1, wall: 2.8), 2.8)
    }
}
