import XCTest
@testable import LiveSplat

final class PresenterBlurConfirmationTests: XCTestCase {
    func testContinuousOpticalSoftnessIgnoresSharpCamerasAndSoftensSofterWebcams() {
        // Sharp or near-matched cameras stay completely untouched (0 px blur).
        for (presenter, room) in [(1.76, 1.74), (2.10, 1.85), (2.62, 2.14)] {
            XCTAssertFalse(CameraLensFit.required(target: presenter, source: room, disk: nil))
        }
        // Softer laptop webcams enter confirmation and rise continuously above the floor.
        for (presenter, room) in [(2.95, 1.85), (3.03, 2.10), (4.20, 1.96)] {
            XCTAssertTrue(CameraLensFit.required(target: presenter, source: room, disk: nil))
            let eff = CameraLensFit.blurTarget(target: presenter, source: room, disk: nil)
            XCTAssertGreaterThan(eff, room)
            XCTAssertLessThan(eff, presenter)
        }
        // When EXIF optical defocus is known, target is used directly without floor subtraction.
        XCTAssertFalse(CameraLensFit.required(target: 4.20, source: 1.96, disk: 1))
        XCTAssertEqual(CameraLensFit.blurTarget(target: 4.20, source: 1.96, disk: 1), 4.20, accuracy: 1e-9)
    }

    func testTheRealRoomBehindThePersonCanProveASharperCamera() {
        // 2026-11-28, bare skin: the person read 3.85 px, the real room behind 1.76 px. The rendered room stood at 1.74 px.
        let onPerson = (camera: 3.85, room: 1.74), behind = (camera: 1.76, room: 1.74)
        let observed = LensEdges.sharper(onPerson, behind)
        XCTAssertEqual(observed?.camera, 1.76)
        XCTAssertFalse(CameraLensFit.required(target: observed!.camera, source: observed!.room, disk: nil))
        // A real room in defocus (or blurred by a system effect) proves nothing: the person's reading stands.
        XCTAssertEqual(LensEdges.sharper(onPerson, (camera: 6.65, room: 1.74))?.camera, 3.85)
        XCTAssertEqual(LensEdges.sharper(onPerson, nil)?.camera, 3.85)
        XCTAssertEqual(LensEdges.sharper(nil, behind)?.camera, 1.76)
        XCTAssertNil(LensEdges.sharper(nil, nil))
    }

    func testLargeFitConfirmsOnlyTheSharpnessSupportedBySuccessiveFrames() {
        var fit = CameraLensFit()
        XCTAssertNil(fit.confirmedWidth(3.92, at: 0))
        XCTAssertNil(fit.confirmedWidth(5.80, at: 0.25))
        XCTAssertEqual(fit.confirmedWidth(4.12, at: 0.52), 3.92)
        XCTAssertNil(fit.confirmedWidth(4.12, at: 1))
        XCTAssertNil(fit.confirmedWidth(4.12, at: 4))
        XCTAssertNil(fit.confirmedWidth(4.12, at: 4.25))
        fit.accept(radius: 1.5)
        fit.discardSamples()
        XCTAssertNil(fit.confirmedWidth(4.1, at: 4.5))
        XCTAssertEqual(fit.goal, 1.5)
    }

    func testSharpDetailsSetTheBoundUnlessARealLensSupportsDefocus() throws {
        // One noise edge, a resolved collar and hairline, then broad skin edges.
        let widths: [Float] = [0.5] + Array(repeating: 2.25, count: 19) + Array(repeating: 5, count: 80)
        let detail = LensEdges.resolvedWidth(widths)
        XCTAssertEqual(detail, 2.25)
        var photo = CapturePhotometry()
        photo.focalMM = 4
        photo.subjectMetres = 1
        let missing = photo.diskPixels(focalPixels: 1000, distance: 4)
        XCTAssertNil(missing)
        XCTAssertEqual(CameraLensFit.targetWidth(presenter: detail, disk: missing), detail)
        photo.aperture = 4
        let disk = try XCTUnwrap(photo.diskPixels(focalPixels: 1000, distance: 4))
        XCTAssertEqual(disk, 0.75 / 0.996, accuracy: 1e-9)
        XCTAssertEqual(CameraLensFit.targetWidth(presenter: detail, disk: disk),
                       hypot(detail, disk * sqrt(2 * .pi) / 4), accuracy: 1e-9)
    }

    func testCaptureRestartKeepsAppliedOpticsUntilTheCameraChanges() {
        var lens = CameraLensFit()
        lens.selectCamera("first")
        lens.softness = 1.7
        lens.detail = 0.12
        lens.sigma = 2
        lens.hasReading = true
        lens.accept(radius: 1.8)
        lens.discardSamples()
        lens.selectCamera("first")
        XCTAssertEqual(lens.softness, 1.7)
        XCTAssertEqual(lens.detail, 0.12)
        XCTAssertEqual(lens.sigma, 2)
        XCTAssertEqual(lens.goal, 1.8)
        XCTAssertTrue(lens.hasReading)
        lens.selectCamera("second")
        XCTAssertEqual(lens.softness, 0)
        XCTAssertEqual(lens.detail, 0)
        XCTAssertEqual(lens.sigma, 1)
        XCTAssertNil(lens.goal)
        XCTAssertFalse(lens.hasReading)
    }

    func testNeutralHoldHysteresisAndBoundedEase() {
        var confirmation = CameraLensFit()
        XCTAssertEqual(confirmation.advance(0, seconds: 1), 0)
        XCTAssertEqual(confirmation.advance(0.60, seconds: 1), 0.60)
        // Recorded night blur settings. The 0.03 px difference is inside the dead band.
        confirmation.accept(radius: 0.55)
        confirmation.accept(radius: 0.58)
        XCTAssertEqual(confirmation.goal, 0.55)
        confirmation.accept(radius: 4.20)
        XCTAssertEqual(confirmation.goal, 4.20)
        var radius = confirmation.advance(0.60, seconds: 1.0/30)
        XCTAssertGreaterThan(radius, 0.60)
        XCTAssertEqual(radius, 0.60 + 3.60 * -expm1(-1.0 / 30 / 0.55), accuracy: 1e-9)
        for _ in 0..<180 { radius = confirmation.advance(radius, seconds: 1.0/30) }
        XCTAssertEqual(radius, 4.20)
    }

    func testNaturalOpticalFloorNeverDropsToZeroAndScalesWithWallAndZoom() {
        // Reading Room & Green Study (wall = 3.8 m) at 1x zoom land at the 0.70 px natural floor.
        XCTAssertEqual(CameraLensFit.naturalFloor(wallMetres: 3.8, zoomScale: 1.0), 0.70, accuracy: 1e-6)
        // Missing or invalid wall metadata falls back safely to the 3.8 m reference.
        XCTAssertEqual(CameraLensFit.naturalFloor(wallMetres: nil, zoomScale: 1.0), 0.70, accuracy: 1e-6)
        XCTAssertEqual(CameraLensFit.naturalFloor(wallMetres: 0.2, zoomScale: 1.0), 0.70, accuracy: 1e-6)
        // Oak Study (wall = 4.5 m) is slightly deeper than 3.8 m.
        let oak = CameraLensFit.naturalFloor(wallMetres: 4.5, zoomScale: 1.0)
        XCTAssertGreaterThan(oak, 0.70)
        XCTAssertLessThan(oak, 0.80)
        // Closer walls have less defocus, but never drop to 0 px.
        let close = CameraLensFit.naturalFloor(wallMetres: 1.0, zoomScale: 1.0)
        XCTAssertGreaterThanOrEqual(close, 0.45)
        XCTAssertLessThan(close, 0.70)
        // Zooming in scales defocus proportionally and caps cleanly at 1.6x.
        XCTAssertEqual(CameraLensFit.naturalFloor(wallMetres: 3.8, zoomScale: 1.25), 0.875, accuracy: 1e-6)
        XCTAssertEqual(CameraLensFit.naturalFloor(wallMetres: 3.8, zoomScale: 2.5),
                       CameraLensFit.naturalFloor(wallMetres: 3.8, zoomScale: 1.6), accuracy: 1e-6)
    }

    func testQuadratureCombinesDoFWithLowResLowLightAndSoftWebcamsWithoutDoubleCountingDSLR() {
        let floor = CameraLensFit.naturalFloor(wallMetres: 3.8, zoomScale: 1.0) // 0.70 px

        // 1. Crisp 1080p MacBook in daylight stays at exact 0.70 px natural floor.
        let mbpDay = CameraLensFit.combineBlur(
            dofFloor: floor,
            cameraResolutionSigma: CameraLensFit.upscaleSigma(cameraSize: CGSize(width: 1920, height: 1080), zoomScale: 1.0),
            lowLightSigma: CameraLensFit.lowLightSigma(grainRMS: 0.85, lux: 1000, iso: nil),
            measuredBlur: 0,
            measuredIncludesWallDoF: false
        )
        XCTAssertEqual(mbpDay, 0.70, accuracy: 1e-6)

        // 2. Soft / denoised webcam (measuredBlur = 1.33 px) adds in quadrature -> 1.50 px (strictly softer than 0.70).
        let softWebcam = CameraLensFit.combineBlur(
            dofFloor: floor,
            measuredBlur: 1.33,
            measuredIncludesWallDoF: false
        )
        XCTAssertEqual(softWebcam, hypot(0.70, 1.33), accuracy: 1e-6)
        XCTAssertGreaterThan(softWebcam, 1.45)

        // 3. Low-resolution 640x480 webcam softens automatically even if ISP sharpening fools edge detection.
        let upscaled480 = CameraLensFit.upscaleSigma(cameraSize: CGSize(width: 640, height: 480), zoomScale: 1.0)
        XCTAssertGreaterThan(upscaled480, 0.90)
        let potato480 = CameraLensFit.combineBlur(dofFloor: floor, cameraResolutionSigma: upscaled480)
        XCTAssertGreaterThan(potato480, 1.15)

        // 4. 720p webcam zoomed 1.4x adds Nyquist upscaling blur on top of zoomed DoF.
        let zoomed720Upscale = CameraLensFit.upscaleSigma(cameraSize: CGSize(width: 1280, height: 720), zoomScale: 1.4)
        XCTAssertGreaterThan(zoomed720Upscale, 0.50)

        // 5. Low light (dim 15 lux OR high grainRMS OR high ISO) softens background even without edge readings.
        let dimLux = CameraLensFit.lowLightSigma(grainRMS: 1.2, lux: 15, iso: nil)
        let noisyUSB = CameraLensFit.lowLightSigma(grainRMS: 4.5, lux: nil, iso: nil)
        let highISO = CameraLensFit.lowLightSigma(grainRMS: 1.0, lux: nil, iso: 1600)
        XCTAssertGreaterThan(dimLux, 0.45)
        XCTAssertGreaterThan(noisyUSB, 0.55)
        XCTAssertGreaterThan(highISO, 0.40)
        XCTAssertGreaterThan(CameraLensFit.combineBlur(dofFloor: floor, lowLightSigma: dimLux), 0.84)

        // 6. Shallow-DoF DSLR (measuredBlur = 3.20 px already measures wall bokeh): never double-counted.
        let dslr = CameraLensFit.combineBlur(
            dofFloor: floor,
            measuredBlur: 3.20,
            measuredIncludesWallDoF: true
        )
        XCTAssertEqual(dslr, 3.20, accuracy: 1e-6)
    }

    func testLensEdgesStaysResilientOnNoisyLowLightFrames() throws {
        let w = 1280, h = 720, gw = 64, gh = 36
        // Build a synthetic vertical step edge (softened ~2.5 px width) inside the presenter box
        // plus deterministic high-ISO noise (peak +/- 9 luma codes, ~5.2 RMS).
        var cleanLum = [Float](repeating: 80, count: w * h)
        var noisyLum = [Float](repeating: 80, count: w * h)
        var state: UInt64 = 0x5EED1234
        func nextSignedNoise() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float((state >> 33) & 0xFFFF) / 65535.0
            return (u * 2 - 1) * 9.0
        }
        let edgeX = w / 2
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                let d = Float(x - edgeX) / 2.2
                let step = 80.0 + 70.0 / (1.0 + exp(-d * 1.7))
                cleanLum[row + x] = step
                noisyLum[row + x] = max(0, min(255, step + nextSignedNoise()))
            }
        }
        // Full presenter mask on interior; rendered room on a separate clean plate.
        let fullPresenter = [Float](repeating: 1, count: 4 * gw * gh)
        let fullRoom = [Float](repeating: 0, count: 4 * gw * gh)
        let face = CGRect(x: 0.35, y: 0.30, width: 0.30, height: 0.35)
        let plate = LensEdges(luminance: cleanLum, coverage: fullRoom, region: .renderedRoom,
                              width: w, height: h, gridWidth: gw, gridHeight: gh)
        let blindNoisy = LensEdges(luminance: noisyLum, coverage: fullPresenter, region: .presenter(face),
                                   noiseRMS: 0, width: w, height: h, gridWidth: gw, gridHeight: gh)
        let resilientNoisy = LensEdges(luminance: noisyLum, coverage: fullPresenter, region: .presenter(face),
                                       noiseRMS: 4.5, width: w, height: h, gridWidth: gw, gridHeight: gh)
        let resilientMatch = try XCTUnwrap(resilientNoisy.match(plate), "Noise-resilient LensEdges resolves edges in noisy low light")
        // Without perpendicular denoising, sensor noise spikes inflate peak gradient and
        // bias the lower-decile edge width severely downward (making soft low-light faces look falsely sharp).
        let naiveWidth = blindNoisy.match(plate)?.camera ?? 0
        XCTAssertGreaterThan(resilientMatch.camera, naiveWidth + 0.6,
                             "Perpendicular denoising recovers true soft edge width instead of noise-spike false sharpness")
        XCTAssertGreaterThan(resilientMatch.camera, resilientMatch.room * 0.68)
    }
}
