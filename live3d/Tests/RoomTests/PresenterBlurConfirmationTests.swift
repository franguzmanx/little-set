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

        // 1. A crisp MacBook source on the 720p reference grid stays at the 0.70 px floor.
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

    func testShallowDoFDetectionHandlesSoftPortraitPresentersWithoutFalseTriggeringWebcams() {
        // Soft DSLR / portrait lens (e.g. presenter 2.48 px, defocused real kitchen 4.72 px)
        let dslrPerson = (camera: 2.48, room: 1.58)
        let dslrBehind = (camera: 4.72, room: 1.58)
        XCTAssertTrue(LensEdges.isShallowBackground(onPerson: dslrPerson, behind: dslrBehind))
        XCTAssertEqual(LensEdges.cameraResolution(onPerson: dslrPerson, behind: dslrBehind)?.camera, 4.72)

        // Bright sharp MacBook webcam (presenter 2.47 px, crisp real room behind 1.64 px)
        let webcamPerson = (camera: 2.47, room: 1.58)
        let webcamBehind = (camera: 1.64, room: 1.58)
        XCTAssertFalse(LensEdges.isShallowBackground(onPerson: webcamPerson, behind: webcamBehind))
        XCTAssertEqual(LensEdges.cameraResolution(onPerson: webcamPerson, behind: webcamBehind)?.camera, 1.64)

        // Bare soft skin (> 3.2 px) in front of blurred background still rejects shallow-DoF false trigger
        let softSkin = (camera: 3.85, room: 1.74)
        let blurredBg = (camera: 6.65, room: 1.74)
        XCTAssertFalse(LensEdges.isShallowBackground(onPerson: softSkin, behind: blurredBg))
        XCTAssertEqual(LensEdges.cameraResolution(onPerson: softSkin, behind: blurredBg)?.camera, 3.85)
    }

    func testLensDecisionsUseTheSameEdgeWidthAt720And1080() {
        let scale = Double(ReplaySize.fullHD.pixelScale)
        let presenter = (camera: 2.4, room: 2.0)
        let background = (camera: 4.0, room: 2.0)
        let presenter1080 = (camera: presenter.camera * scale, room: presenter.room * scale)
        let background1080 = (camera: background.camera * scale, room: background.room * scale)
        XCTAssertTrue(LensEdges.isShallowBackground(onPerson: presenter, behind: background))
        XCTAssertTrue(LensEdges.isShallowBackground(onPerson: presenter1080, behind: background1080, pixelScale: scale))
        XCTAssertEqual(LensEdges.cameraResolution(onPerson: presenter1080, behind: background1080, pixelScale: scale)?.camera,
                       background1080.camera)

        let source = 2.0
        let target = hypot(source, 0.6 * sqrt(2 * Double.pi))
        XCTAssertFalse(CameraLensFit.required(target: target, source: source, disk: nil))
        XCTAssertFalse(CameraLensFit.required(target: target * scale, source: source * scale, disk: nil, pixelScale: scale))
        let reference = CameraLensFit.blurTarget(target: target, source: source, disk: nil)
        let scaled = CameraLensFit.blurTarget(target: target * scale, source: source * scale, disk: nil, pixelScale: scale)
        XCTAssertEqual(scaled, reference * scale, accuracy: 1e-9)
    }

    func testPersonSharpnessCeilingPreventsRoomSharperThanPersonAndNeverDoubleCountsDSLR() throws {
        let w = 256, h = 144, gw = 32, gh = 18
        // Synthetic presenter on left half (soft edges) and crisp room on right half (sharp stripes)
        var camLuma = [Float](repeating: 120, count: w * h)
        var sharpRoomLuma = [Float](repeating: 120, count: w * h)
        var softRoomLuma = [Float](repeating: 120, count: w * h)
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                // Soft presenter shading (gentle sinusoid, Sobel ~ 2.0)
                camLuma[row + x] = 120 + 22 * sin(Float(x) * 0.14)
                // Crisp high-contrast architectural mullions on bare room (Sobel ~ 9.0)
                sharpRoomLuma[row + x] = (x % 8 < 4) ? 190 : 70
                // Blurred room (gentle shading, Sobel ~ 0.8)
                softRoomLuma[row + x] = 120 + 10 * sin(Float(x) * 0.08)
            }
        }
        var cov = [Float](repeating: 0, count: 4 * gw * gh)
        for gy in 0..<gh {
            for gx in 0..<gw {
                let isPerson: Float = gx < gw / 2 ? 1.0 : 0.0
                let idx = 4 * (gy * gw + gx)
                cov[idx] = isPerson; cov[idx + 1] = isPerson; cov[idx + 2] = isPerson; cov[idx + 3] = 1.0
            }
        }
        let face = CGRect(x: 0.12, y: 0.35, width: 0.22, height: 0.30)
        let person = try XCTUnwrap(PersonSharpnessCeiling.measurePerson(
            luma: camLuma, width: w, height: h, coverage: cov, gridWidth: gw, gridHeight: gh, faceBox: face
        ))
        let sharpStats = try XCTUnwrap(PersonSharpnessCeiling.measureRoom(
            luma: sharpRoomLuma, width: w, height: h, coverage: cov, gridWidth: gw, gridHeight: gh
        ))
        let softStats = try XCTUnwrap(PersonSharpnessCeiling.measureRoom(
            luma: softRoomLuma, width: w, height: h, coverage: cov, gridWidth: gw, gridHeight: gh
        ))
        XCTAssertGreaterThan(sharpStats.mean, person.referenceMean * 2.0)
        XCTAssertLessThan(softStats.mean, person.referenceMean * 0.6)

        let profile = PersonSharpnessCeiling.RoomProfile(points: [
            .init(blur: 0.70, mean: sharpStats.mean, rms: sharpStats.rms),
            .init(blur: 2.00, mean: sharpStats.mean * 0.45, rms: sharpStats.rms * 0.45),
            .init(blur: 4.50, mean: softStats.mean, rms: softStats.rms),
        ])
        let needed = profile.requiredBlur(for: person, baselineFloor: 0.70)
        XCTAssertGreaterThan(needed, 1.5, "Crisp room must be blurred past baseline to stay softer than person")
        XCTAssertLessThan(needed, 4.5)

        // When the room is already softer than the person at floor, ceiling asks for 0 extra blur (Rule 5 floor holds).
        let alreadySoftProfile = PersonSharpnessCeiling.RoomProfile(points: [
            .init(blur: 0.70, mean: softStats.mean, rms: softStats.rms),
            .init(blur: 2.00, mean: softStats.mean * 0.6, rms: softStats.rms * 0.6),
        ])
        XCTAssertEqual(alreadySoftProfile.requiredBlur(for: person, baselineFloor: 0.70), 0.0)

        // Frame 0 cold start initializes immediately (no 5-second cold start!), and steady state resists single-frame spikes.
        var tracker = PersonSharpnessCeiling.Tracker()
        tracker.observe(person: person, profile: profile, baselineFloor: 0.70, dofFloor: 0.70,
                        cameraResolutionSigma: 0, lowLightSigma: 0, addedGrainRMS: 0)
        let frame0Blur = try XCTUnwrap(tracker.applied)
        XCTAssertEqual(frame0Blur, needed, accuracy: 1e-6, "Frame 0 must initialize immediately with zero cold start")

        // Single-frame outlier spike does not yank the settled blur target.
        for _ in 0..<5 {
            tracker.observe(person: person, profile: profile, baselineFloor: 0.70, dofFloor: 0.70,
                            cameraResolutionSigma: 0, lowLightSigma: 0, addedGrainRMS: 0)
            tracker.advance(seconds: 0.5)
        }
        let settled = try XCTUnwrap(tracker.applied)
        let sharpSpike = PersonSharpnessCeiling.PersonReading(
            fullMean: person.fullMean * 6.0, headMean: person.fullMean * 6.0,
            fullRMS: person.fullRMS * 6.0, headRMS: person.fullRMS * 6.0,
            referenceMean: person.referenceMean * 6.0, referenceRMS: person.referenceRMS * 6.0
        )
        tracker.observe(person: sharpSpike, profile: profile, baselineFloor: 0.70, dofFloor: 0.70,
                        cameraResolutionSigma: 0, lowLightSigma: 0, addedGrainRMS: 0)
        tracker.advance(seconds: 1.0 / 30.0)
        XCTAssertEqual(try XCTUnwrap(tracker.applied), settled, accuracy: 0.02, "Single-frame outlier must not pump blur")

        // Rule 5 floor & no double bokeh on DSLR sources:
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: 0.70, lens: 0.70, matched: nil, wall: nil, ceiling: 0), 0.70, accuracy: 1e-9)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: 0.70, lens: 0.70, matched: 0.82, wall: nil, ceiling: 1.10), 1.10, accuracy: 1e-9)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: 0.70, lens: 5.43, matched: 2.20, wall: 5.43, ceiling: 2.80), 5.43, accuracy: 1e-9,
                       "DSLR bokeh (5.43 px) must never be double-counted with sharpness ceiling (2.80 px)")
    }

    func testWindowContrastCannotOverrideMeasuredBandwidthOrWallDefocus() {
        let modest = CameraLensFit.outputBlur(baseline: 0.70, lens: 0.70, matched: 0.82, wall: nil, ceiling: 3.40)
        XCTAssertEqual(modest, 0.82 / PersonSharpnessCeiling.targetRatio, accuracy: 1e-9)
        let river = CameraLensFit.outputBlur(baseline: 0.73, lens: 0.8, matched: 1.25, wall: nil, ceiling: 8.5)
        XCTAssertEqual(river, 1.25 / PersonSharpnessCeiling.targetRatio, accuracy: 1e-9)
        let wall = CameraLensFit.outputBlur(baseline: 0.73, lens: 0.8, matched: 1.25, wall: 3.2, ceiling: 8.5)
        XCTAssertEqual(wall, 3.2)
    }

    func testSharpnessMarginKeepsCameraPlaneSoftnessIndependent() {
        let physical = 1.17
        let resolution = 1.10
        let denoise = 0.40
        let cameraPlane = hypot(resolution, denoise)
        let sampled = hypot(physical, cameraPlane)
        let reference = CameraLensFit.outputBlur(baseline: physical, lens: physical,
                                                matched: nil, wall: nil, ceiling: 8)
        let adjusted = CameraLensFit.outputBlur(baseline: sampled, lens: sampled,
                                               matched: nil, wall: nil, ceiling: 8,
                                               cameraResolutionSigma: resolution, lowLightSigma: denoise)
        XCTAssertEqual(adjusted * adjusted - reference * reference, cameraPlane * cameraPlane, accuracy: 1e-9)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: sampled, lens: sampled,
                                                matched: nil, wall: nil, ceiling: 8,
                                                cameraResolutionSigma: 0),
                       sampled / PersonSharpnessCeiling.targetRatio, accuracy: 1e-9)
    }

    func testPersonSharpnessCeilingMeasuresFaceHeadOnlyIgnoringTexturedClothes() throws {
        let w = 256, h = 144, gw = 32, gh = 18
        // Presenter spans rows 2..16 (y = 16..136 in top-down pixels):
        // Upper head/face region (y < 66) has gentle soft shading (Sobel ~ 1.6),
        // while lower torso/sweater (y >= 66) has crisp ribbed high-contrast stripes (Sobel ~ 14+).
        var camLuma = [Float](repeating: 120, count: w * h)
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                if y < 68 {
                    camLuma[row + x] = 120 + 18 * sin(Float(x) * 0.14)
                } else {
                    camLuma[row + x] = (x % 4 < 2) ? 210 : 70
                }
            }
        }
        var cov = [Float](repeating: 0, count: 4 * gw * gh)
        for gy in 2..<(gh - 1) {
            for gx in 8..<24 {
                let idx = 4 * (gy * gw + gx)
                cov[idx] = 1.0; cov[idx + 1] = 1.0; cov[idx + 2] = 1.0; cov[idx + 3] = 1.0
            }
        }
        // Vision faceBox (y-up) roughly y = 0.42..0.75 -> top-down y = 36..84 (bottom 18% dips into collar).
        let face = CGRect(x: 0.35, y: 0.42, width: 0.30, height: 0.33)
        let withFace = try XCTUnwrap(PersonSharpnessCeiling.measurePerson(
            luma: camLuma, width: w, height: h, coverage: cov, gridWidth: gw, gridHeight: gh, faceBox: face
        ))
        XCTAssertGreaterThan(withFace.fullMean, 6.0, "Textured sweater inflates full-silhouette Sobel")
        let headWithFace = try XCTUnwrap(withFace.headMean)
        XCTAssertLessThan(headWithFace, 2.5, "Face/head-only Sobel must stay soft and ignore textured sweater")
        XCTAssertEqual(withFace.referenceMean, headWithFace, accuracy: 1e-6,
                       "referenceMean must use face/head region ONLY, never clothes")

        // Safe fallback when faceBox == nil still measures upper-head band and ignores textured torso.
        let withoutFace = try XCTUnwrap(PersonSharpnessCeiling.measurePerson(
            luma: camLuma, width: w, height: h, coverage: cov, gridWidth: gw, gridHeight: gh, faceBox: nil
        ))
        let headNoFace = try XCTUnwrap(withoutFace.headMean)
        XCTAssertLessThan(headNoFace, 2.5, "Upper-head fallback without faceBox must also ignore textured sweater")
        XCTAssertEqual(withoutFace.referenceMean, headNoFace, accuracy: 1e-6)
    }
}
