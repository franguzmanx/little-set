import XCTest
@testable import LiveSplat

final class ManualZoomTests: XCTestCase {
    func testLayerControlsScaleIndependentlyAroundStableAnchors() {
        let width: CGFloat = 1920
        let height: CGFloat = 1080
        let neutral = LayerFraming()
        let roomZoom = LayerFraming(room: 1.30)
        let personZoom = LayerFraming(person: 0.85)
        let centre = CGPoint(x: width / 2, y: height / 2)
        let seat = CGPoint(x: width / 2, y: 0)

        XCTAssertEqual(neutral.roomTransform(width: width, height: height), .identity)
        XCTAssertEqual(neutral.personTransform(width: width), .identity)
        XCTAssertEqual(roomZoom.personTransform(width: width), .identity)
        XCTAssertEqual(personZoom.roomTransform(width: width, height: height), .identity)
        XCTAssertEqual(centre.applying(roomZoom.roomTransform(width: width, height: height)), centre)
        XCTAssertEqual(seat.applying(personZoom.personTransform(width: width)), seat)
        XCTAssertEqual(CGPoint(x: 500, y: 0).applying(personZoom.personTransform(width: width)).y, 0)
    }

    func testRoomScaleKeepsTheFullOutputCoveredWithAnExistingCameraCrop() {
        let output = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        for knob in [0.4, 1, 1.25, 3, .nan] {
            let layer = LayerFraming(room: knob)
            for zoom in [1.0, 1.25, 1.5] {
                let camera = ManualZoom(zoom, focus: CGPoint(x: 0.93, y: 0.1))
                let crop = layer.roomTransform(after: camera.transform(width: output.width),
                                               width: output.width, height: output.height)
                XCTAssertTrue(output.applying(crop).insetBy(dx: -0.0001, dy: -0.0001).contains(output))
            }
        }
        let panned = ManualZoom(1.5, focus: CGPoint(x: 0.93, y: 0.1)).transform(width: output.width)
        let widened = LayerFraming(room: 1 / 1.5)
        XCTAssertEqual(widened.roomTransform(after: panned, width: output.width, height: output.height), .identity)
        XCTAssertEqual(widened.personTransform(width: output.width), .identity)
        XCTAssertEqual(LayerFraming(person: .infinity).person, 1)
        XCTAssertEqual(LayerFraming(person: -10).person, LayerFraming.personRange.lowerBound)
        XCTAssertEqual(LayerFraming(person: 5).person, LayerFraming.personRange.upperBound)
    }

    func testRoomColumnStaysFixedThroughSystemCropsAndMissingMetadata() {
        let column = CGPoint(x: 1340, y: 410)
        let crops = [CameraFraming(scale: 1.2, dx: 0.09, dy: 0),
                     CameraFraming(scale: 1.2, dx: -0.09, dy: 0), .neutral]
        for first in crops {
            for mirror in [false, true] {
                var room = RoomCamera()
                room.observe(first)
                let initial = room.transform(width: 1920, height: 1080, mirror: mirror)
                for sample in crops {
                    room.observe(sample)
                    let current = room.transform(width: 1920, height: 1080, mirror: mirror)
                    XCTAssertEqual(column.applying(current), column.applying(initial))
                    XCTAssertEqual(room.framing, first)
                }
            }
        }
    }

    func testDefaultLeavesBothCompositeLayersInTheirUnframedPositions() {
        let crop = ManualZoom().transform(width: 1280)
        XCTAssertEqual(crop, .identity)
        let person = CGAffineTransform(a: 0.9, b: 0, c: 0, d: 0.9, tx: 64, ty: 72)
        let room = CGAffineTransform(rotationAngle: 0.03)
        XCTAssertEqual(person.concatenating(crop), person)
        XCTAssertEqual(room.concatenating(crop), room)
    }

    func testMaximumCropKeepsHorizontalCentreAndBottomEdge() {
        let crop = ManualZoom(1.5).transform(width: 1280)
        XCTAssertEqual(CGPoint(x: 640, y: 0).applying(crop), CGPoint(x: 640, y: 0))
        let output = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let enlarged = output.applying(crop)
        XCTAssertEqual(enlarged, CGRect(x: -320, y: 0, width: 1920, height: 1080))
        XCTAssertTrue(enlarged.contains(output))
    }

    func testWithAFaceTheHeadGoesToTheCentreOfThePicture() {
        var zoom = ManualZoom()
        zoom.set(1.5, at: 0, head: CGPoint(x: 0.55, y: 0.40))
        zoom.advance(at: 1)
        let crop = zoom.transform(width: 1280)
        // Core Image coordinates: y runs up.
        let head = CGPoint(x: 0.55 * 1280, y: 0.60 * 720).applying(crop)
        XCTAssertEqual(head.x, 640, accuracy: 1e-9)
        XCTAssertEqual(head.y, 360, accuracy: 1e-9)
    }

    func testMoreZoomKeepsTheAimSoThePictureDoesNotSlide() {
        var zoom = ManualZoom()
        zoom.set(1.2, at: 0, head: CGPoint(x: 0.5, y: 0.45))
        zoom.advance(at: 1)
        zoom.set(1.4, at: 2, head: CGPoint(x: 0.7, y: 0.3))        // the person moved; the aim stays
        XCTAssertEqual(zoom.focus, CGPoint(x: 0.5, y: 0.45))
        zoom.advance(at: 3)
        zoom.set(1, at: 4); zoom.advance(at: 5)
        zoom.set(1.2, at: 6, head: CGPoint(x: 0.7, y: 0.3))        // from 1x the head is read again
        XCTAssertEqual(zoom.focus, CGPoint(x: 0.7, y: 0.3))
    }

    func testDragMovesThePictureUnderThePointerAndStopsAtItsEdge() {
        let output = CGRect(x: 0, y: 0, width: 1280, height: 720)
        var zoom = ManualZoom(1.5, focus: CGPoint(x: 0.5, y: 0.5))
        let before = zoom.transform(width: 1280)
        zoom.pan(right: 0.1, down: 0.05)
        let after = zoom.transform(width: 1280)
        XCTAssertEqual(after.tx - before.tx, 128, accuracy: 1e-6)
        XCTAssertEqual(after.ty - before.ty, -36, accuracy: 1e-6)      // down on screen is less y in Core Image
        zoom.pan(right: 5, down: -5)
        XCTAssertTrue(output.applying(zoom.transform(width: 1280)).insetBy(dx: -1e-6, dy: -1e-6).contains(output))
        XCTAssertEqual(zoom.transform(width: 1280).tx, 0, accuracy: 1e-6)
        // A drag back responds at once: the aim did not run past the edge.
        zoom.pan(right: -0.1, down: 0)
        XCTAssertEqual(zoom.transform(width: 1280).tx, -128, accuracy: 1e-6)
        var plain = ManualZoom()
        plain.pan(right: 0.2, down: 0.2)
        XCTAssertEqual(plain.transform(width: 1280), .identity)
    }

    func testPanMovesTheHeldRoomOnTheNextFrameAndThenHoldsAgain() throws {
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("examples/sample-room")
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: out) }

        // Run the compositor in its executable so main.swift initializes the image kernels.
        let process = Process(), result = Pipe()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("LiveSplat")
        process.arguments = ["--headless", sample.path, out.path, "stagetest", "pan-held-room"]
        process.standardOutput = result
        try process.run()
        let output = String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, output)
        let frames = output.split(separator: "\n").filter { $0.hasPrefix("marker ") }.map {
            $0.split(separator: " ").dropFirst().compactMap { Double($0) }
        }
        guard frames.count == 3, frames.allSatisfy({ $0.count == 3 }) else { return XCTFail(output) }
        let before = frames[0], after = frames[1], stationary = frames[2]
        XCTAssertGreaterThan(before[0], 0)
        XCTAssertEqual(after[0], before[0])
        XCTAssertEqual(after[1] - before[1], 0.12, accuracy: 0.02)
        XCTAssertEqual(after[2] - before[2], 0.08, accuracy: 0.03) // Bitmap rows run down.
        XCTAssertEqual(stationary[0], after[0] + 1)
        XCTAssertEqual(stationary.dropFirst(), after.dropFirst())
    }

    func testCropWithAFaceNeverShowsOutsideThePicture() {
        let output = CGRect(x: 0, y: 0, width: 1280, height: 720)
        for eyes in [CGPoint(x: 0.02, y: 0.02), CGPoint(x: 0.98, y: 0.95), CGPoint(x: 0.5, y: 0.3)] {
            for value in [1.05, 1.25, 1.5] {
                let crop = ManualZoom(value, focus: eyes).transform(width: 1280)
                XCTAssertTrue(output.applying(crop).insetBy(dx: -1e-9, dy: -1e-9).contains(output), "\(eyes) \(value)")
            }
        }
        XCTAssertEqual(ManualZoom(1, focus: CGPoint(x: 0.2, y: 0.2)).transform(width: 1280), .identity)
    }

    func testAimIsHeldUntilTheZoomIsSetAgainAndAnUnknownFaceKeepsIt() {
        var zoom = ManualZoom()
        zoom.set(1.3, at: 0, head: CGPoint(x: 0.6, y: 0.4))
        zoom.advance(at: 1)
        let held = zoom.transform(width: 1280)
        zoom.advance(at: 50)
        XCTAssertEqual(zoom.transform(width: 1280), held)
        zoom.set(1.4, at: 60)
        XCTAssertEqual(zoom.focus, CGPoint(x: 0.6, y: 0.4))
    }

    func testClampsAtBothEndsAndRejectsNonfiniteValues() {
        XCTAssertEqual(ManualZoom(-1).scale, 1)
        XCTAssertEqual(ManualZoom(2).scale, 1.5)
        XCTAssertEqual(ManualZoom(.nan).scale, 1)
        var zoom = ManualZoom()
        zoom.set(9, at: 0)
        XCTAssertEqual(zoom.target, 1.5)
        zoom.set(-9, at: 0.1)
        XCTAssertEqual(zoom.target, 1)
    }

    func testEasesOnlyWhenAskedAndCanReverseMidway() {
        var zoom = ManualZoom()
        zoom.advance(at: 10)
        XCTAssertEqual(zoom.scale, 1)
        zoom.set(1.5, at: 10)
        zoom.advance(at: 10.1)
        XCTAssertEqual(zoom.scale, 1.375, accuracy: 1e-10)
        zoom.set(1, at: 10.1)
        XCTAssertEqual(zoom.scale, 1.375, accuracy: 1e-10)
        zoom.advance(at: 10.31)
        XCTAssertEqual(zoom.scale, 1)
        zoom.advance(at: 500)
        XCTAssertEqual(zoom.scale, 1)
    }

    func testContinuousDragTracksTheThumbAndSettlesAfterRelease() {
        var zoom = ManualZoom()
        for i in 1...120 {
            let t = Double(i) / 120
            zoom.set(1 + 0.5 * t, at: t)
        }
        XCTAssertGreaterThan(zoom.scale, 1.44)
        zoom.advance(at: 1.21)
        XCTAssertEqual(zoom.scale, 1.5)
    }

    func testChoiceSurvivesCameraSwitchAndPreferenceReload() throws {
        let suite = "ManualZoomTests." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ManualZoom.saved(for: "A", defaults: prefs), 1)
        ManualZoom.save(1.35, for: "A", defaults: prefs)
        XCTAssertEqual(ManualZoom.saved(for: "B", defaults: prefs), 1)
        ManualZoom.save(1.5, for: "B", defaults: prefs)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(ManualZoom.saved(for: "A", defaults: reopened), 1.35)
        ManualZoom.save(1, for: "A", defaults: reopened)
        XCTAssertEqual(ManualZoom.saved(for: "A", defaults: prefs), 1)
        XCTAssertEqual(ManualZoom.saved(for: "B", defaults: prefs), 1.5)
    }
}
