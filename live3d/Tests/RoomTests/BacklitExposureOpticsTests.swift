import AVFoundation
import CoreMedia
import CoreVideo
import XCTest
@testable import LiveSplat

final class BacklitExposureOpticsTests: XCTestCase {
    private func makeSample(metadata: [String: Double]) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA, properties, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        let description = try CMVideoFormatDescription(imageBuffer: pixels)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMTime(value: 1, timescale: 30),
                                        decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: pixels, formatDescription: description, sampleTiming: timing)
        CMSetAttachment(sample, key: "MetadataDictionary" as CFString, value: metadata as CFDictionary,
                        attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
        return sample
    }

    func testCameraExposureExtractsBacklitFieldsEvenWithoutDiagnostics() throws {
        let sample = try makeSample(metadata: [
            "AEAverage": 199,
            "AETarget": 204,
            "AEFaceAverage": 85,
            "BrightnessValue": 5.36,
            "AGC": 256,
        ])
        let live = CameraExposure(sample, diagnostics: false)
        XCTAssertEqual(live.aeAverage, 199)
        XCTAssertEqual(live.aeTarget, 204)
        XCTAssertEqual(live.aeFaceAverage, 85)
        XCTAssertEqual(live.brightnessValue, 5.36)
        let ratio = try XCTUnwrap(live.backlitFaceRatio)
        XCTAssertEqual(ratio, 85.0 / 199.0, accuracy: 1e-9)
        XCTAssertTrue(live.isBrightMeteredFrame)
        XCTAssertTrue(live.isBrightMetered(lux: 2168))
    }

    func testCorroboratedHarshBacklightingProducesSmoothNegativeEV() {
        let camera = CameraExposure(values: [
            "AEAverage": 199,
            "AETarget": 204,
            "AEFaceAverage": 85,
            "BrightnessValue": 5.36,
        ])
        let deficit = RoomExposure.backlitDeficitEV(
            cameraExposure: camera,
            lux: 2168,
            faceLuminance: 0.14,
            brightBackground: true
        )
        XCTAssertLessThanOrEqual(deficit, -0.40)
        XCTAssertGreaterThanOrEqual(deficit, -0.65)

        // Typical daylight room (e.g. Reading Room / Oak Study seat ~0.22..0.24)
        // eases smoothly from 1.00 to ~0.64..0.76 without jumping on frame 1.
        var exposure = RoomExposure()
        exposure.meter(face: 0.14, seat: 0.222, peak: 2.2, highlight: 10.0,
                       preferredEV: 0.20, backlitEV: deficit)
        XCTAssertEqual(exposure.targetEV, deficit, accuracy: 1e-9,
                       "Positive preferredEV must not clamp corroborated backlit deficit back to 0")

        exposure.step(seconds: 1.0 / 30.0)
        XCTAssertLessThan(exposure.seatGain, 1.0)
        XCTAssertGreaterThan(exposure.seatGain, 0.98, "Slew rate must ease smoothly with no exposure jump")

        exposure.step(seconds: 120)
        XCTAssertGreaterThanOrEqual(exposure.seatGain, 0.64)
        XCTAssertLessThanOrEqual(exposure.seatGain, 0.76)

        // Fallback path for UVC webcams / clips without AEFaceAverage (corroborated by
        // bright ambient lux >= 500 + genuinely bright real background + dark cheeks < 0.18).
        let uvcDeficit = RoomExposure.backlitDeficitEV(
            cameraExposure: CameraExposure(values: [:]),
            lux: 2168,
            faceLuminance: 0.14,
            brightBackground: true
        )
        XCTAssertLessThanOrEqual(uvcDeficit, -0.35)
        XCTAssertGreaterThanOrEqual(uvcDeficit, -0.65)
    }

    func testNormalOrDimRoomsAndDarkerSkinNeverTriggerBacklitDarkening() {
        // Normal indoor room (low lux, low BrightnessValue), even with low face ratio or dark cheeks.
        let normalRoomLowRatio = CameraExposure(values: [
            "AEAverage": 195,
            "AETarget": 200,
            "AEFaceAverage": 85,
            "BrightnessValue": 1.2,
        ])
        XCTAssertFalse(normalRoomLowRatio.isBrightMeteredFrame)
        XCTAssertFalse(normalRoomLowRatio.isBrightMetered(lux: 120))
        XCTAssertEqual(
            RoomExposure.backlitDeficitEV(cameraExposure: normalRoomLowRatio, lux: 120,
                                          faceLuminance: 0.14, brightBackground: false),
            0.0,
            accuracy: 1e-12
        )

        // Well-exposed face in bright room (AEFaceAverage=140, AEAverage=170 -> ratio 0.82 >= 0.65).
        let frontLitBright = CameraExposure(values: [
            "AEAverage": 170,
            "AETarget": 180,
            "AEFaceAverage": 140,
            "BrightnessValue": 4.2,
        ])
        XCTAssertEqual(
            RoomExposure.backlitDeficitEV(cameraExposure: frontLitBright, lux: 900,
                                          faceLuminance: 0.14, brightBackground: true),
            0.0,
            accuracy: 1e-12,
            "Hardware meter with normal face/scene ratio must not darken even with lower cheek luminance"
        )

        // UVC fallback without bright real background or below 500 lux stays strictly 0.0.
        XCTAssertEqual(
            RoomExposure.backlitDeficitEV(cameraExposure: nil, lux: 120,
                                          faceLuminance: 0.12, brightBackground: true),
            0.0,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            RoomExposure.backlitDeficitEV(cameraExposure: nil, lux: 800,
                                          faceLuminance: 0.12, brightBackground: false),
            0.0,
            accuracy: 1e-12
        )

        var exposure = RoomExposure()
        exposure.meter(face: 0.14, seat: 0.222, peak: 2.2, highlight: 10.0,
                       preferredEV: 0, backlitEV: 0)
        exposure.step(seconds: 120)
        XCTAssertEqual(exposure.seatGain, 1.0, accuracy: 1e-9)
    }

    func testFullHDBlurCeilingAllowsPhotographicRangeWithoutDoublingDSLRBokeh() {
        let scale1080 = Double(ReplaySize.fullHD.pixelScale) // 1.5
        let floor38m = CameraLensFit.naturalFloor(wallMetres: 3.8, zoomScale: 1.0) * scale1080 // 1.05 px
        let floor28m = CameraLensFit.naturalFloor(wallMetres: 2.8, zoomScale: 1.0) * scale1080 // ~0.97 px

        // Crisp 1080p rooms where PersonSharpnessCeiling sees a room sharper than the webcam subject
        // settle naturally in the ~2.1-2.5 px photographic range instead of clamping at 1.50 px.
        let blur38 = CameraLensFit.outputBlur(baseline: floor38m, lens: floor38m,
                                              matched: nil, wall: nil, ceiling: 3.20)
        let blur28 = CameraLensFit.outputBlur(baseline: floor28m, lens: floor28m,
                                              matched: nil, wall: nil, ceiling: 3.20)
        XCTAssertGreaterThanOrEqual(blur38, 2.1)
        XCTAssertLessThanOrEqual(blur38, 2.55)
        XCTAssertGreaterThanOrEqual(blur28, 2.1)
        XCTAssertLessThanOrEqual(blur28, 2.55)

        // When the room is already softer than the ceiling, Rule 5 natural floor still holds (never 0 px).
        XCTAssertEqual(
            CameraLensFit.outputBlur(baseline: floor38m, lens: floor38m, matched: nil, wall: nil, ceiling: 0),
            floor38m,
            accuracy: 1e-9
        )

        // Real DSLR shallow depth-of-field (wall != nil) is never doubled by the sharpness ceiling.
        XCTAssertEqual(
            CameraLensFit.outputBlur(baseline: floor38m, lens: 5.43, matched: 2.20, wall: 5.43, ceiling: 3.50),
            5.43,
            accuracy: 1e-9
        )
    }
}
