import Accelerate
import CoreImage
import CoreVideo
import os
import simd
import XCTest
@testable import LiveSplat

final class RoomBandwidthTests: XCTestCase {
    func testBackgroundTextureNeedsTwoBandsAndReturnsWhenEvidenceExpires() {
        var change = CameraGrain.TextureChange()
        let atlas = SIMD3<Float>(0.6, 0.4, 0.3)
        let burst = SIMD2<Float>(0.6, 0.45)
        change.observe(SIMD2(0.7, 0.3), atlas: atlas)
        change.observe(burst, atlas: atlas)
        change.advance(seconds: 0.1)
        XCTAssertEqual(change.scale, SIMD2(repeating: 1))
        change.observe(burst, atlas: atlas)
        change.advance(seconds: 0.1)
        XCTAssertGreaterThan(change.scale.min(), 1)
        XCTAssertLessThan(change.scale.max(), 1.5)
        for _ in 0..<12 {
            change.observe(SIMD2(-1, 0.6), atlas: atlas)
            change.advance(seconds: 0.1)
        }
        XCTAssertEqual(change.scale.max(), 1, accuracy: 0.001)
        change.observe(burst, atlas: atlas)
        change.advance(seconds: 0.1)
        XCTAssertEqual(change.scale.max(), 1, accuracy: 0.001)
    }

    func testQuieterMidtonesLeaveTheBrightBandAlone() {
        var change = CameraGrain.TextureChange()
        let atlas = SIMD3<Float>(0.6, 0.4, 0.3)
        let quiet = SIMD2<Float>(0.32, 0.3)
        for _ in 0..<10 {
            change.observe(quiet, atlas: atlas)
            change.advance(seconds: 0.1)
        }
        XCTAssertEqual(change.scale.x, 0.8, accuracy: 0.001)
        XCTAssertEqual(change.scale.y, 1)
    }

    func testCorroboratedExposureEndsOnTheFirstQuietFrame() {
        var change = CameraGrain.TextureChange()
        let atlas = SIMD3<Float>(0.6, 0.4, 0.3)
        let quiet = SIMD2<Float>(0.32, 0.3)
        change.observe(quiet, atlas: atlas)
        change.advance(seconds: 1.0 / 30)
        change.observe(SIMD2(0.56, 0.42), atlas: atlas)
        change.advance(seconds: 1.0 / 30)
        XCTAssertGreaterThan(change.scale.min(), 1.2)
        change.observe(quiet, atlas: atlas)
        change.advance(seconds: 1.0 / 30)
        XCTAssertEqual(change.scale.y, 1)
        XCTAssertEqual(change.scale.x, 0.8, accuracy: 0.001)
    }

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
        let carried = try XCTUnwrap(fit.camera.median)
        let expected = try XCTUnwrap(next.target(camera: carried))
        fit.aim(reference: next, applied: settled, appliedGrain: 0.5, roomChanged: true)
        XCTAssertEqual(try XCTUnwrap(fit.blur), expected.blur, accuracy: 1e-12)
        XCTAssertEqual(fit.detail, expected.detail, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(fit.amplitude), expected.amplitude, accuracy: 1e-12)
        XCTAssertEqual(fit.camera.median?.noise, carried.noise)

        // Returning to capture in the same room only clears the pending goal.
        fit.interrupt()
        fit.aim(reference: first, applied: expected.blur, appliedGrain: expected.amplitude)
        fit.advance(seconds: 1.0/30, at: 8, valid: false)
        XCTAssertEqual(fit.blur, expected.blur)
        fit.advance(seconds: 1.0/30, at: 8.1, valid: true)
        XCTAssertEqual(try XCTUnwrap(fit.blur), expected.blur - 0.05/30, accuracy: 1e-10)
    }

    func testSettledAtlasRejectsOneSecondOfFabricAndBoundsSustainedChange() throws {
        var fit = RoomBandwidth.Fit()
        let plate = RoomBandwidth.Reference(points: [point(0.8, 0, 0.5), point(1.8, 0, 0.25)])
        acquire(&fit, camera: 0.3, room: plate)
        for i in 0..<55 {
            fit.camera.add(.init(sharp: 0.30, noise: 1))
            fit.aim(reference: plate, applied: fit.blur ?? 0.8, appliedGrain: 0.5)
            fit.advance(seconds: 0.12, at: Double(i)*0.12, valid: true)
        }
        let held = try XCTUnwrap(fit.amplitude)
        for i in 0..<8 {
            fit.camera.add(.init(sharp: 0.6, noise: 2))
            fit.aim(reference: plate, applied: fit.blur!, appliedGrain: held)
            fit.advance(seconds: 0.12, at: 7 + Double(i)*0.12, valid: true)
            XCTAssertEqual(try XCTUnwrap(fit.amplitude), held, accuracy: 0.0001)
        }
        for i in 0..<40 {
            let previous = try XCTUnwrap(fit.amplitude)
            fit.camera.add(.init(sharp: 0.6, noise: 2))
            fit.aim(reference: plate, applied: fit.blur!, appliedGrain: held)
            fit.advance(seconds: 0.12, at: 8 + Double(i)*0.12, valid: true)
            XCTAssertLessThanOrEqual(abs(fit.amplitude! - previous), 0.025*0.12 + 1e-10)
        }
        XCTAssertGreaterThan(fit.amplitude!, held)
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
        // A resumed device can restart its presentation timestamp at zero.
        let beforeResume = try XCTUnwrap(fit.blur)
        fit.interrupt()
        fit.aim(reference: plate, applied: beforeResume, appliedGrain: 0.5)
        fit.advance(seconds: 0, at: 0, valid: false)
        fit.advance(seconds: 1.0/30, at: 1.0/30, valid: true)
        XCTAssertEqual(try XCTUnwrap(fit.blur), beforeResume+0.05/30, accuracy: 1e-12)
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

    func testSingleToneTextureUsesTheIndependentPairMeasurement() {
        let sensor = SIMD3<Double>(1.2, 0.8, 0.7)
        let concentrated = RoomBandwidth.Reading(sharp: 0.7, noise: 1.5,
                                                  brightnessBands: SIMD3(1, 98, 1), midEdgeEnergy: 4)
        let reading = concentrated.cameraReading(sensor: sensor)
        XCTAssertLessThan(reading.noise, 0.75)
        XCTAssertLessThan(reading.sharp, concentrated.sharp)
        let close = RoomBandwidth.Reading(sharp: 0.7, noise: 0.72, brightnessBands: SIMD3(0, 100, 0))
        XCTAssertEqual(close.cameraReading(sensor: sensor).noise, close.noise, accuracy: 0.003)
        let mixed = RoomBandwidth.Reading(sharp: 0.7, noise: 1.5,
                                           brightnessBands: SIMD3(30, 34, 36), midEdgeEnergy: 4)
        XCTAssertEqual(mixed.cameraReading(sensor: sensor).noise, mixed.noise)
        XCTAssertEqual(mixed.cameraReading(sensor: sensor).sharp, mixed.sharp)
    }

    func testCleanupFollowsTheIncomingDetailTrial() {
        func trial(_ detail: Double, _ bare: Double) -> RoomBandwidth.Point {
            .init(blur: 0.8, detail: detail, bare: .init(sharp: 0.3, noise: bare),
                  grained: .init(sharp: 0.4, noise: 2), cleaned: .init(sharp: 0.3, noise: 0.2))
        }
        let neutral = trial(0, 0.5), recovered = trial(1, 1.2)
        let plate = RoomBandwidth.Reference(points: [recovered, neutral])
        XCTAssertEqual(plate.cleanup(at: 0.8, detail: 1, noise: 1), recovered.cleanup(noise: 1))
        XCTAssertEqual(plate.cleanup(at: 0.8, detail: 0.5, noise: 1), recovered.cleanup(noise: 1)/2)
    }

    func testGrainAddsOnlyMissingDisplayVariance() {
        let clean = point(1,0,0.25,noise: 0.3).match(noise: 0.5)
        XCTAssertEqual(clean.amplitude, 0.4, accuracy: 1e-9)
        XCTAssertEqual(point(1,0,0.25,noise: 0.7).match(noise: 0.5).amplitude, 0)
    }

    func testGrainBudgetUsesMeasuredBrightnessBandsIndependently() {
        let point = RoomBandwidth.Point(
            blur: 1, detail: 0,
            bare: .init(sharp: 0.3, noise: 1, bandNoise: SIMD3(0.3, 0.5, 1.2)),
            grained: .init(sharp: 0.3, noise: 2, bandNoise: SIMD3(hypot(0.3, 2), hypot(0.5, 2), hypot(1.2, 2))),
            cleaned: .init(sharp: 0.3, noise: 0.7, bandNoise: SIMD3(0.3, 0.5, 0.6)))
        let camera = RoomBandwidth.Reading(sharp: 0.3, noise: 0.8, bandNoise: SIMD3(-1, 1.3, 0.9))
        let plate = RoomBandwidth.Reference(points: [point])
        let limits = plate.grainLimits(at: 1, detail: 0, cleanup: 0, camera: camera)
        XCTAssertEqual(limits.x, .infinity)
        XCTAssertEqual(limits.y, 1.2, accuracy: 1e-9)
        XCTAssertEqual(limits.z, 0)
        let cleaned = plate.grainLimits(at: 1, detail: 0, cleanup: 1, camera: camera)
        XCTAssertEqual(cleaned.y, limits.y)
        XCTAssertEqual(cleaned.z, sqrt(0.9*0.9 - 0.6*0.6), accuracy: 1e-9)
    }

    func testMeasuredSensorBandFillsMissingCameraToneWithoutExtrapolating() {
        let camera = RoomBandwidth.Reading(sharp: 0.3, noise: 1, brightnessBands: SIMD3(0, 99, 0),
                                           bandNoise: SIMD3(-1, 1, -1))
        let measured = camera.cameraReading(sensor: SIMD3(2, 2, 2), measured: SIMD3(-1, 0.5, 0.75))
        XCTAssertEqual(measured.bandNoise.x, -1)
        XCTAssertEqual(measured.bandNoise.y, 0.872 * 0.5, accuracy: 1e-9)
        XCTAssertEqual(measured.bandNoise.z, 0.872 * 0.75, accuracy: 1e-9)
    }

    func testGrainIgnoresSmoothGradientsAndRejectsAnEdge() throws {
        var scratch = [SIMD4<Float>](repeating: .zero, count: 8)
        let ramp = (0..<64).map { 100 + 0.25*Float($0 % 8) }
        let steeperRamp = (0..<64).map { 100 + 0.5*Float($0 % 8) }
        let edge = (0..<64).map { $0 % 8 < 4 ? Float(100) : 110 }
        XCTAssertEqual(try XCTUnwrap(CameraGrain.patchNoise(ramp, scratch: &scratch)), 0, accuracy: 0.0001)
        XCTAssertNotNil(CameraGrain.patchNoise(ramp, scratch: &scratch, provisional: true))
        XCTAssertNotNil(CameraGrain.patchNoise(steeperRamp, scratch: &scratch))
        XCTAssertNil(CameraGrain.patchNoise(steeperRamp, scratch: &scratch, provisional: true))
        XCTAssertNil(CameraGrain.patchNoise(edge, scratch: &scratch))
    }

    func testCorrelatedBackgroundGrainAndIndependentHighlightLimit() throws {
        let width = 640, height = 360
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        func frame(highlightLevel: Int, perturb: Bool) -> CIImage {
            var rng = SeededGenerator(71)
            var bytes = [UInt8](repeating: 255, count: width*height*4)
            for i in 0..<(width*height) {
                let highlight = i % width >= width/2
                // Most highlight blocks have zero noise. The pooled spatial
                // RMS must still account for the remaining noisy blocks.
                let quietHighlight = highlight && (i % width)/8 % 5 < 3
                let range: UInt64 = quietHighlight ? 1 : 5
                let noise = Int(rng.next() % range) - Int(range/2)
                let change = perturb && (i % 61 == 0) ? 1 : 0
                let level = UInt8((highlight ? highlightLevel : 190) + noise + change)
                let offset = 4*i
                bytes[offset] = level; bytes[offset+1] = level; bytes[offset+2] = level
            }
            return CIImage(bitmapData: Data(bytes), bytesPerRow: width*4, size: bounds.size,
                           format: .RGBA8, colorSpace: color)
        }
        let mask = CIImage(color: .black).cropped(to: bounds)
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])
        func calibrate(_ level: Int) -> CameraGrain {
            let camera = [frame(highlightLevel: level, perturb: false), frame(highlightLevel: level, perturb: true)]
            var grain = CameraGrain()
            for i in 0..<18 {
                _ = grain.apply(to: camera[0], camera: camera[i%2], people: mask, frame: i, vignette: 0,
                                protectToe: true, valid: false, reportedGain: 100, captureAtlas: true,
                                context: context, settled: false, provisionalBackground: true)
            }
            return grain
        }
        let control = calibrate(231), lifted = calibrate(239)
        let standardAtlas = try XCTUnwrap(control.atlas)
        let liftedAtlas = try XCTUnwrap(lifted.atlas)
        XCTAssertEqual(standardAtlas.shoulderEnd, 232)
        XCTAssertEqual(liftedAtlas.shoulderEnd, 239, accuracy: 0.25)
        for grain in [control, lifted] {
            // The exposures share almost all their noise. Keep the spatial estimate.
            XCTAssertGreaterThan(grain.rms, 0.8)
            XCTAssertEqual(grain.chromaRMS, .zero)
            let scale = try XCTUnwrap(grain.atlas).bandScales
            XCTAssertEqual(scale.z, 1)
            XCTAssertLessThan(scale.w, 0.92)
            XCTAssertGreaterThan(scale.w, 0.45)
        }
        XCTAssertEqual(standardAtlas.bandScales.w, liftedAtlas.bandScales.w, accuracy: 0.01)

        // One complete atlas tile cancels the random phase. The ratio cancels
        // the common noise amplitude and checks only the CI shoulder curve.
        let tile = CGRect(x: 0, y: 0, width: 128, height: 128)
        func rms(_ grain: CameraGrain, at code: Int) -> Float {
            let value = CGFloat(code) / 255
            let flat = CIImage(color: CIColor(red: value, green: value, blue: value, colorSpace: color)!).cropped(to: tile)
            let image = grain.applyOnly(to: flat, vignette: 0, protectToe: true, applyBandLimits: true)
            var rgba = [SIMD4<Float>](repeating: .zero, count: 128*128)
            context.render(image, toBitmap: &rgba, rowBytes: 128*16, bounds: tile, format: .RGBAf, colorSpace: color)
            let mean = rgba.reduce(Float.zero) { $0 + $1.x } / Float(rgba.count)
            return sqrt(rgba.reduce(Float.zero) { $0 + ($1.x - mean)*($1.x - mean) } / Float(rgba.count))
        }
        let controlRatio = rms(control, at: 231) / rms(control, at: 239)
        let liftedRatio = rms(lifted, at: 231) / rms(lifted, at: 239)
        XCTAssertEqual(controlRatio, 1, accuracy: 0.02)
        XCTAssertGreaterThan(liftedRatio, controlRatio)
        XCTAssertEqual(rms(lifted, at: 239), rms(control, at: 239), accuracy: 0.02/255)

        // A global cut can leave the dark band too clean. Only restore
        // measured headroom and keep the independent highlight rolloff.
        func attenuated(shadowLimit: Double) -> CameraGrain {
            var grain = control
            let image = frame(highlightLevel: 231, perturb: false)
            _ = grain.apply(to: image, camera: image, people: mask, frame: 18, vignette: 0,
                            protectToe: true, valid: false, reportedGain: 100, seconds: 0.15,
                            captureAtlas: true, context: context, settled: false,
                            targetAmplitude: Double(control.rms) / 2,
                            bandLimits: SIMD3(shadowLimit, .infinity, .infinity))
            return grain
        }
        let unknown = attenuated(shadowLimit: .infinity)
        let measured = attenuated(shadowLimit: Double(control.rms) * 2)
        let limited = attenuated(shadowLimit: Double(control.rms) / 4)
        XCTAssertEqual(try XCTUnwrap(unknown.atlas).bandScales.x, 1)
        XCTAssertEqual(try XCTUnwrap(limited.atlas).bandScales.x, 0.5, accuracy: 0.001)
        let restoredScale = try XCTUnwrap(measured.atlas).bandScales.x
        XCTAssertEqual(restoredScale, 2 - exp(-0.15 / 0.25), accuracy: 0.001)
        XCTAssertEqual(rms(measured, at: 65) / rms(unknown, at: 65), restoredScale, accuracy: 0.02)
        for code in [112, 144, 225, 239] {
            XCTAssertEqual(rms(measured, at: code), rms(unknown, at: code), accuracy: 0.001/255)
        }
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
        context.render(roomTexture(image, amount: -1), toBitmap: &result, rowBytes: w*16,
                         bounds: bounds, format: .RGBAf, colorSpace: linear)
        XCTAssertLessThan(abs(result[4*10]-result[4*11]), 0.001)
        for x in 30...33 { XCTAssertEqual(result[4*x], pixels[4*x], accuracy: 0.001) }
    }

    func testTextureFitPreservesThinLeavesLampHighlightsAndColorBoundaries() {
        let width = 96, height = 32
        let green = SIMD4<Float>(0.02, 0.31, 0.04, 1)
        let pixels = (0..<width*height).map { index -> SIMD4<Float> in
            let x = index % width
            if x == 12 { return SIMD4(0.004, 0.012, 0.002, 1) }
            if x == 36 { return SIMD4(4, 3, 1.5, 1) }
            if x >= 64 { return SIMD4(0.96, 0.025, 0.04, 1) }
            return green
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let input = pixels.withUnsafeBytes {
            CIImage(bitmapData: Data($0), bytesPerRow: width*16, size: bounds.size,
                    format: .RGBAf, colorSpace: space)
        }
        let context = CIContext(options: [.workingColorSpace: space, .workingFormat: CIFormat.RGBAf])
        for amount in [-1.0, 3.0] {
            var output = pixels
            context.render(roomTexture(input, amount: amount), toBitmap: &output, rowBytes: width*16,
                           bounds: bounds, format: .RGBAf, colorSpace: space)
            let worst = zip(pixels, output).map { simd_abs($0 - $1).max() }.max()!
            XCTAssertLessThan(worst, 0.001, "Texture correction changed a resolved edge at amount \(amount)")
        }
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

    func testAlreadySoftPlateCannotGainFocusByAddingBlur() throws {
        // Sensor grain can raise the measured fine/mid ratio as edges disappear.
        let reference = RoomBandwidth.Reference(points: [
            point(1.2, 1, 0.19), point(1.2, 0, 0.20),
            point(2.1, 0, 0.22), point(6.7, 0, 0.31)
        ])
        let target = try XCTUnwrap(reference.target(camera: .init(sharp: 0.76, noise: 1)))
        XCTAssertEqual(target.blur, 1.2)
        XCTAssertEqual(target.detail, 0)
    }

    func testSharpeningUsesTheMeasuredFloorAndNeverAddsWallDefocus() {
        let sharpener = RoomBandwidth.Reference(points: [point(0.7,1,0.5),point(0.7,0,0.4)])
        let target = sharpener.target(camera: .init(sharp: 0.5,noise: 1))!
        XCTAssertEqual(target.blur, 0.7)
        XCTAssertEqual(target.detail, 1, accuracy: 1e-12)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: 0.7, lens: 2.8, matched: 4.1, wall: 2.8), 2.8)
    }

    // MARK: - Verbatim full-frame reference for RoomBandwidth.read (ZERO_PIXEL_CHANGE verification)

    private static func referenceRegions(_ mask: [UInt8], columns: Int, rows: Int, width: Int, height: Int) -> [UInt8] {
        let rx = max(1, Int((12 * Double(columns) / Double(width)).rounded()))
        let ry = max(1, Int((12 * Double(rows) / Double(height)).rounded()))
        let stride = columns + 1
        var integral = [Int](repeating: 0, count: stride * (rows + 1))
        for y in 0..<rows {
            var occupied = 0
            for x in 0..<columns {
                if mask[y * columns + x] >= 128 { occupied += 1 }
                integral[(y + 1) * stride + x + 1] = integral[y * stride + x + 1] + occupied
            }
        }
        var result = [UInt8](repeating: 0, count: mask.count)
        for y in 0..<rows {
            let y0 = max(0, y - ry), y1 = min(rows, y + ry + 1)
            for x in 0..<columns {
                let x0 = max(0, x - rx), x1 = min(columns, x + rx + 1)
                let total = integral[y1 * stride + x1] - integral[y0 * stride + x1] - integral[y1 * stride + x0] + integral[y0 * stride + x0]
                if total == 0 { result[y * columns + x] = 2 }
                if total == (y1 - y0) * (x1 - x0) { result[y * columns + x] = 1 }
            }
        }
        return result
    }

    private static func referenceBlur(_ pixels: [Float], width: Int, height: Int, sigma: Double) -> [Float]? {
        let radius = Int(ceil(3 * sigma))
        var taps = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
        let sum = taps.reduce(0, +)
        taps = taps.map { $0 / sum }
        var result = [Float](repeating: 0, count: pixels.count)
        let code = pixels.withUnsafeBufferPointer { input in
            result.withUnsafeMutableBytes { output in
                var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: input.baseAddress!),
                                        height: UInt(height), width: UInt(width), rowBytes: width * 4)
                var dst = vImage_Buffer(data: output.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                return vImageSepConvolve_PlanarF(&src, &dst, nil, 0, 0, taps, UInt32(taps.count), taps, UInt32(taps.count),
                                                 0, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }
        return code == kvImageNoError ? result : nil
    }

    private static func referenceRead(luma: [Float], width w: Int, height h: Int, coverage: [UInt8],
                                      columns: Int, rows: Int, person: Bool,
                                      saveFlatPixels: Bool = false, flatPixels: [Int]? = nil) -> RoomBandwidth.Reading? {
        guard w >= 64, h >= 64, columns > 0, rows > 0, luma.count == w * h,
              coverage.count == columns * rows else { return nil }
        let region = referenceRegions(coverage, columns: columns, rows: rows, width: w, height: h)
        guard let fine = referenceBlur(luma, width: w, height: h, sigma: 0.8),
              let noiseBase = referenceBlur(luma, width: w, height: h, sigma: 1),
              let grad = referenceBlur(luma, width: w, height: h, sigma: 1.5),
              let middle = referenceBlur(luma, width: w, height: h, sigma: 2),
              let broad = referenceBlur(luma, width: w, height: h, sigma: 4) else { return nil }
        var samples: [(gradient: Float, index: Int)] = []
        for y in stride(from: 4, to: h - 4, by: 4) {
            let cell = (y * rows / h) * columns
            for x in stride(from: 4 + (y / 4) % 4, to: w - 4, by: 4) where region[cell + x * columns / w] == (person ? 1 : 2) {
                let i = y * w + x
                let dx = (grad[i - w + 1] - grad[i - w - 1]) + 2 * (grad[i + 1] - grad[i - 1]) + (grad[i + w + 1] - grad[i + w - 1])
                let dy = (grad[i + w - 1] - grad[i - w - 1]) + 2 * (grad[i + w] - grad[i - w]) + (grad[i + w + 1] - grad[i - w + 1])
                samples.append((dx * dx + dy * dy, i))
            }
        }
        guard samples.count >= 200 else { return nil }
        let gradients = samples.map(\.gradient).sorted()
        let edge = gradients[gradients.count * 9 / 10], flat = gradients[gradients.count * 3 / 10]
        var high = 0.0, mid = 0.0, sum = 0.0, power = 0.0, count = 0
        var edgeCount = 0
        var selected: [Int] = []
        var bands = SIMD3<Double>.zero
        func addResidual(_ i: Int) {
            let residual = Double(luma[i] - noiseBase[i])
            sum += residual
            power += residual * residual
            count += 1
            if person { bands[luma[i] < 96 ? 0 : luma[i] < 144 ? 1 : 2] += 1 }
        }
        for (gradient, i) in samples {
            if gradient > edge {
                edgeCount += 1
                high += Double(abs(luma[i] - fine[i]))
                mid += Double(abs(middle[i] - broad[i]))
            } else if flatPixels == nil, gradient < flat, luma[i] > 30, luma[i] < 220 {
                addResidual(i)
                if saveFlatPixels { selected.append(i) }
            }
        }
        if let flatPixels { for i in flatPixels { addResidual(i) } }
        guard mid > 80, high > 0, count > 30 else { return nil }
        let n = Double(count)
        return RoomBandwidth.Reading(sharp: high / mid, noise: sqrt(max(0, power / n - pow(sum / n, 2))),
                                     flatPixels: selected, brightnessBands: bands, midEdgeEnergy: mid / Double(edgeCount))
    }

    private static func makeSynthetic1080pImages() -> (sharp: [Float], soft: [Float], noisy: [Float], mask: [UInt8], cols: Int, rows: Int) {
        let w = 1920, h = 1080
        let cols = w / 4, rows = h / 4
        var sharp = [Float](repeating: 0, count: w * h)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        @inline(__always) func nextUnit() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float((state >> 40) & 0xFFFFFF) / Float(0x1000000)
        }
        sharp.withUnsafeMutableBufferPointer { buf in
            for y in 0..<h {
                let row = y * w
                let fy = Float(y) / Float(h)
                for x in 0..<w {
                    let fx = Float(x) / Float(w)
                    // Smooth base spanning dark (<96), mid (96..144), and bright (>144) tones
                    var v: Float = 55.0 + 135.0 * fx + 25.0 * sin(fy * 6.2831853)
                    // Crisp bookshelf / architectural edges at multiple spatial frequencies
                    if ((x + y / 3) % 73) < 19 { v += 38.0 }
                    if ((y * 2 + x / 5) % 97) < 23 { v -= 24.0 }
                    // Border transition near edges to exercise kvImageEdgeExtend clamping
                    if x < 10 || x >= w - 10 || y < 10 || y >= h - 10 { v += 18.0 }
                    // Subtle micro-variation so gradient percentiles have no artificial ties
                    v += (nextUnit() - 0.5) * 0.4
                    buf[row + x] = min(250, max(5, v))
                }
            }
        }
        let soft = referenceBlur(sharp, width: w, height: h, sigma: 2.5)!
        var noisy = [Float](repeating: 0, count: w * h)
        state = 0xCAFE_BABE_DEAD_BEEF
        noisy.withUnsafeMutableBufferPointer { dst in
            sharp.withUnsafeBufferPointer { src in
                for i in 0..<(w * h) {
                    // Approximate Gaussian noise via sum of 3 uniforms (~4.5 RMS)
                    let g = (nextUnit() + nextUnit() + nextUnit() - 1.5) * 9.0
                    dst[i] = min(255, max(0, src[i] + g))
                }
            }
        }
        var mask = [UInt8](repeating: 0, count: cols * rows)
        for gy in 0..<rows {
            let dy = (Double(gy) / Double(rows) - 0.58) / 0.38
            for gx in 0..<cols {
                let dx = (Double(gx) / Double(cols) - 0.50) / 0.24
                if dx * dx + dy * dy <= 1.0 {
                    mask[gy * cols + gx] = 255
                }
            }
        }
        return (sharp, soft, noisy, mask, cols, rows)
    }

    func testOptimizedReadMatchesFullFrameReferenceOn1080pImages() throws {
        let w = 1920, h = 1080
        let synth = Self.makeSynthetic1080pImages()
        let cases: [(name: String, luma: [Float])] = [
            ("sharp", synth.sharp),
            ("soft", synth.soft),
            ("noisy", synth.noisy),
        ]
        for (name, luma) in cases {
            for person in [false, true] {
                let ref = try XCTUnwrap(Self.referenceRead(luma: luma, width: w, height: h,
                                                           coverage: synth.mask, columns: synth.cols, rows: synth.rows,
                                                           person: person, saveFlatPixels: !person),
                                        "Reference failed on \(name) person=\(person)")
                let opt = try XCTUnwrap(RoomBandwidth.read(luma: luma, width: w, height: h,
                                                           coverage: synth.mask, columns: synth.cols, rows: synth.rows,
                                                           person: person, saveFlatPixels: !person),
                                        "Optimized failed on \(name) person=\(person)")
                XCTAssertEqual(opt.sharp, ref.sharp, accuracy: 1e-5, "\(name) person=\(person) sharp mismatch")
                XCTAssertEqual(opt.noise, ref.noise, accuracy: 1e-5, "\(name) person=\(person) noise mismatch")
                XCTAssertEqual(opt.midEdgeEnergy, ref.midEdgeEnergy, accuracy: 1e-5, "\(name) person=\(person) midEdgeEnergy mismatch")
                XCTAssertEqual(opt.brightnessBands.x, ref.brightnessBands.x, accuracy: 1e-5, "\(name) person=\(person) band.x mismatch")
                XCTAssertEqual(opt.brightnessBands.y, ref.brightnessBands.y, accuracy: 1e-5, "\(name) person=\(person) band.y mismatch")
                XCTAssertEqual(opt.brightnessBands.z, ref.brightnessBands.z, accuracy: 1e-5, "\(name) person=\(person) band.z mismatch")
                let refSet = Set(ref.flatPixels)
                let optSet = Set(opt.flatPixels)
                let symDiff = refSet.symmetricDifference(optSet).count
                let maxAllowed = max(2, ref.flatPixels.count / 1000)
                XCTAssertLessThanOrEqual(symDiff, maxAllowed, "\(name) person=\(person) flatPixels symDiff=\(symDiff)/\(ref.flatPixels.count)")
                XCTAssertEqual(opt.flatPixels, opt.flatPixels.sorted(), "\(name) flatPixels must stay sorted")

                if !person {
                    // Verify explicit flatPixels reuse (including arbitrary/unsorted + border coordinates)
                    var customFlat = Array(ref.flatPixels.prefix(500).reversed())
                    customFlat.append(contentsOf: [0, 1, w - 1, (h - 1) * w, h * w - 1])
                    let ref2 = try XCTUnwrap(Self.referenceRead(luma: luma, width: w, height: h,
                                                                coverage: synth.mask, columns: synth.cols, rows: synth.rows,
                                                                person: false, flatPixels: customFlat))
                    let opt2 = try XCTUnwrap(RoomBandwidth.read(luma: luma, width: w, height: h,
                                                                coverage: synth.mask, columns: synth.cols, rows: synth.rows,
                                                                person: false, flatPixels: customFlat))
                    XCTAssertEqual(opt2.sharp, ref2.sharp, accuracy: 1e-5, "\(name) explicit flatPixels sharp mismatch")
                    XCTAssertEqual(opt2.noise, ref2.noise, accuracy: 1e-5, "\(name) explicit flatPixels noise mismatch")
                    XCTAssertEqual(opt2.midEdgeEnergy, ref2.midEdgeEnergy, accuracy: 1e-5, "\(name) explicit flatPixels mid mismatch")
                }
            }
        }
    }

    func testOptimizedReadThreadSafetyConcurrentCalls() throws {
        let w = 640, h = 360, cols = 160, rows = 90
        var luma = [Float](repeating: 0, count: w * h)
        var state: UInt64 = 0x9988_7766_5544_3322
        for y in 0..<h {
            for x in 0..<w {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let noise = Float((state >> 40) & 0xFFFF) / 65535.0 * 6.0 - 3.0
                let base: Float = ((x / 20 + y / 20) % 2 == 0 ? 75 : 165) + noise
                luma[y * w + x] = min(250, max(5, base))
            }
        }
        let mask = (0..<(cols * rows)).map { UInt8(($0 % cols) < cols / 2 ? 255 : 0) }
        let lumaConst = luma
        let refRoom = try XCTUnwrap(Self.referenceRead(luma: lumaConst, width: w, height: h, coverage: mask, columns: cols, rows: rows, person: false))
        let refPerson = try XCTUnwrap(Self.referenceRead(luma: lumaConst, width: w, height: h, coverage: mask, columns: cols, rows: rows, person: true))

        let failures = OSAllocatedUnfairLock(initialState: [String]())
        DispatchQueue.concurrentPerform(iterations: 12) { iter in
            let person = iter % 2 == 1
            let expected = person ? refPerson : refRoom
            guard let got = RoomBandwidth.read(luma: lumaConst, width: w, height: h, coverage: mask, columns: cols, rows: rows, person: person) else {
                failures.withLock { $0.append("nil on iter \(iter)") }
                return
            }
            if abs(got.sharp - expected.sharp) > 1e-5 || abs(got.noise - expected.noise) > 1e-5 || abs(got.midEdgeEnergy - expected.midEdgeEnergy) > 1e-5 {
                failures.withLock { $0.append("mismatch on iter \(iter)") }
            }
        }
        let capturedFailures = failures.withLock { $0 }
        XCTAssertTrue(capturedFailures.isEmpty, "Concurrent RoomBandwidth.read failures: \(capturedFailures)")
    }

    func testLensEdgesLumaConversionBitIdenticalToReference() throws {
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(options: [.workingColorSpace: linear])

        func referenceRenderLuma(_ image: CIImage, rx0: Int, ry0: Int, rw: Int, rh: Int, fullH: Int, displayWeights: Bool) -> [Float] {
            var rgba = [UInt8](repeating: 0, count: 4 * rw * rh)
            context.render(image, toBitmap: &rgba, rowBytes: 4 * rw,
                           bounds: CGRect(x: rx0, y: fullH - (ry0 + rh), width: rw, height: rh),
                           format: .RGBA8, colorSpace: srgb)
            let count = rw * rh
            var lum = [Float](repeating: 0, count: count)
            let weights = displayWeights ? (77, 150, 29) : (54, 183, 19)
            for i in 0..<count {
                let o = 4 * i
                lum[i] = Float(weights.0 * Int(rgba[o]) + weights.1 * Int(rgba[o + 1]) + weights.2 * Int(rgba[o + 2])) * (1.0 / 256.0)
            }
            return lum
        }

        // 1. Linear RGBAf CIImage (non-pixelBuffer path) across full image and odd-width sub-rect
        let w = 259, h = 131
        var floats = [Float](repeating: 0, count: 4 * w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = 4 * (y * w + x)
                floats[i] = Float(x) / Float(w - 1)
                floats[i + 1] = Float(y) / Float(h - 1)
                floats[i + 2] = Float((x * 7 + y * 13) % 256) / 255.0
                floats[i + 3] = 1.0
            }
        }
        let linImage = floats.withUnsafeBytes {
            CIImage(bitmapData: Data($0), bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linear)
        }
        for displayWeights in [false, true] {
            let refFull = referenceRenderLuma(linImage, rx0: 0, ry0: 0, rw: w, rh: h, fullH: h, displayWeights: displayWeights)
            let optFull = LensEdges.renderLuma(linImage, rx0: 0, ry0: 0, rw: w, rh: h, fullH: h, displayWeights: displayWeights, context: context)
            XCTAssertEqual(optFull, refFull, "CIImage full-frame luma must be bit-identical (displayWeights=\(displayWeights))")

            let refSub = referenceRenderLuma(linImage, rx0: 13, ry0: 19, rw: 117, rh: 73, fullH: h, displayWeights: displayWeights)
            let optSub = LensEdges.withRenderedLuma(linImage, rx0: 13, ry0: 19, rw: 117, rh: 73, fullH: h, displayWeights: displayWeights, context: context) { Array($0) }
            XCTAssertEqual(optSub, refSub, "CIImage sub-rect luma must be bit-identical (displayWeights=\(displayWeights))")
        }

        // 2. Direct CVPixelBuffer (32BGRA sRGB) covering all 256 channel codes 0...255
        let pbW = 256, pbH = 64
        var pbOpt: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, pbW, pbH, kCVPixelFormatType_32BGRA, nil, &pbOpt)
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pbOpt)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<pbH {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
            for x in 0..<pbW {
                // BGRA bytes: B, G, R, A
                row[4 * x + 0] = UInt8((x + y * 5) & 0xFF)
                row[4 * x + 1] = UInt8((255 - x + y * 3) & 0xFF)
                row[4 * x + 2] = UInt8(x & 0xFF)
                row[4 * x + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let pbImage = CIImage(cvPixelBuffer: pb, options: [.colorSpace: srgb])
        for displayWeights in [false, true] {
            let refPB = referenceRenderLuma(pbImage, rx0: 0, ry0: 0, rw: pbW, rh: pbH, fullH: pbH, displayWeights: displayWeights)
            let optPB = LensEdges.renderLuma(pbImage, rx0: 0, ry0: 0, rw: pbW, rh: pbH, fullH: pbH, displayWeights: displayWeights, context: context)
            let maxDiff = zip(refPB, optPB).map { abs($0 - $1) }.max() ?? 0
            XCTAssertLessThan(maxDiff, 1e-6, "Direct CVPixelBuffer luma max diff was \(maxDiff) (displayWeights=\(displayWeights))")

            let refPBSub = referenceRenderLuma(pbImage, rx0: 7, ry0: 11, rw: 123, rh: 37, fullH: pbH, displayWeights: displayWeights)
            let optPBSub = LensEdges.withRenderedLuma(pbImage, rx0: 7, ry0: 11, rw: 123, rh: 37, fullH: pbH, displayWeights: displayWeights, context: context) { Array($0) }
            let maxSubDiff = zip(refPBSub, optPBSub).map { abs($0 - $1) }.max() ?? 0
            XCTAssertLessThan(maxSubDiff, 1e-6, "Direct CVPixelBuffer sub-rect luma max diff was \(maxSubDiff)")
        }

        // 2b. Verify non-opaque premultiplied alpha BGRA CVPixelBuffer matches reference too
        var alphaPBOpt: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 64, 32, kCVPixelFormatType_32BGRA, nil, &alphaPBOpt), kCVReturnSuccess)
        let alphaPB = try XCTUnwrap(alphaPBOpt)
        CVPixelBufferLockBaseAddress(alphaPB, [])
        let alphaBase = CVPixelBufferGetBaseAddress(alphaPB)!
        let alphaBpr = CVPixelBufferGetBytesPerRow(alphaPB)
        for y in 0..<32 {
            let row = alphaBase.advanced(by: y * alphaBpr).assumingMemoryBound(to: UInt8.self)
            for x in 0..<64 {
                let a: UInt8 = 128
                row[4 * x + 0] = UInt8((x * 2) & 0x7F)
                row[4 * x + 1] = UInt8((y * 4) & 0x7F)
                row[4 * x + 2] = UInt8(((x + y) * 2) & 0x7F)
                row[4 * x + 3] = a
            }
        }
        CVPixelBufferUnlockBaseAddress(alphaPB, [])
        let alphaImage = CIImage(cvPixelBuffer: alphaPB, options: [.colorSpace: srgb])
        let refAlpha = referenceRenderLuma(alphaImage, rx0: 0, ry0: 0, rw: 64, rh: 32, fullH: 32, displayWeights: true)
        let optAlpha = LensEdges.renderLuma(alphaImage, rx0: 0, ry0: 0, rw: 64, rh: 32, fullH: 32, displayWeights: true, context: context)
        let maxAlphaDiff = zip(refAlpha, optAlpha).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(maxAlphaDiff, 1e-6, "Direct CVPixelBuffer premul-alpha max diff was \(maxAlphaDiff)")

        // 3. Thread safety of LumaScratch pool under concurrent rendering
        let expected = referenceRenderLuma(linImage, rx0: 0, ry0: 0, rw: w, rh: h, fullH: h, displayWeights: true)
        let mismatch = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let got = LensEdges.renderLuma(linImage, rx0: 0, ry0: 0, rw: w, rh: h, fullH: h, displayWeights: true, context: context)
            if got != expected {
                mismatch.withLock { $0 = true }
            }
        }
        XCTAssertFalse(mismatch.withLock { $0 }, "Concurrent LensEdges.renderLuma produced mismatched output")
    }
}
