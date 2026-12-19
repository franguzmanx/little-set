import CoreImage
import XCTest
@testable import LiveSplat

final class RoomSurfaceMeterTests: XCTestCase {
    func testSurveyedPaintCapsExposureAndExteriorOverridesOverlappingCells() {
        let lit: [Float] = [0.2, 4, 4, 4, 12, 12, 100, 100]
        let room = RoomSurfaceMeter.Pass(index: 0, samples: lit.map { .init(repeating: $0) }, cameraOnly: false)
        let exterior = RoomSurfaceMeter.Pass(index: 1, samples: [0, 0, 0, 0, 50, 50, 0, 0].map { .init(repeating: $0) }, cameraOnly: true)
        // The material survey marks a bright painted wall; the exterior pass
        // vetoes an overlapping sample. The last two cells are a bulb.
        let meter = RoomSurfaceMeter(passes: [room, exterior], materialCells: [0, 1, 2, 3, 4, 5])
        let sample = meter.read(levels: [2, 1], colors: [[1,1,1], [1,1,1]], exposure: 1, balance: .init(1,1,1))
        XCTAssertEqual(sample.peak, 8)
    }

    func testRoomWithoutMaterialSurveyRejectsFixtureHotspotsAndExteriorAtLoad() {
        var a = [SIMD3<Float>](repeating: .init(repeating: 1), count: 100)
        var b = a, exterior = a.map { _ in SIMD3<Float>.zero }
        a[19] = .init(repeating: 75) // lit diffuser over the same wall seen by the other pass
        b[45] = .init(repeating: 90)
        exterior[81] = .init(repeating: 100)
        let meter = RoomSurfaceMeter(passes: [.init(index: 0, samples: a, cameraOnly: false),
                                               .init(index: 1, samples: b, cameraOnly: false),
                                               .init(index: 2, samples: exterior, cameraOnly: true)], materialCells: [])
        XCTAssertEqual(meter.read(levels: [2, 0.5, 1], colors: [[1,1,1], [1,1,1], [1,1,1]],
                                  exposure: 1, balance: .init(1,1,1)).peak, 2.5)
        let unknown = RoomSurfaceMeter(passes: [.init(index: 0, samples: a, cameraOnly: false)], materialCells: [])
        XCTAssertNil(unknown.read(levels: [1], colors: [[1,1,1]], exposure: 1, balance: .init(1,1,1)).peak)
    }

    func testDaylightWallPreferenceStaysInsideThePresenterAndHighlightBounds() {
        var meter = RoomExposure()
        // Even a black wall cannot justify a stand-in brighter than the darkest plausible cheek.
        meter.meter(face: 0.18, seat: 0.5, peak: nil, highlight: nil, preferredEV: 8)
        XCTAssertEqual(exp2(meter.targetEV), 1.5, accuracy: 1e-8)
        meter.meter(face: 0.18, seat: 0.5, peak: 2, highlight: 1, preferredEV: 8)
        XCTAssertEqual(exp2(meter.targetEV), 0.5, accuracy: 1e-8)
    }

    func testCenteredWindowCapOnlyReducesPositiveLiftInDaylight() {
        var meter = RoomExposure()
        meter.meter(face: 0.18, seat: 0.5, peak: nil, highlight: nil, preferredEV: 8)
        let unmodified = meter.targetEV
        meter.limitWindowLift(daylight: 0.75)
        XCTAssertEqual(meter.targetEV, unmodified, accuracy: 1e-8)
        meter.limitWindowLift(daylight: 0.875)
        XCTAssertEqual(meter.targetEV, (unmodified + 0.25) / 2, accuracy: 1e-8)
        meter.limitWindowLift(daylight: 1)
        meter.step(seconds: 1, enteringRoom: true)
        XCTAssertEqual(meter.seatGain, exp2(0.25), accuracy: 1e-8)
        meter.meter(face: 0.18, seat: 0.5, peak: 2, highlight: 1, preferredEV: 8)
        meter.limitWindowLift(daylight: 1)
        XCTAssertEqual(meter.targetEV, -1, accuracy: 1e-8)
    }

    func testExistingWindowRoomQualificationWithoutRendering() throws {
        guard let directory = ProcessInfo.processInfo.environment["WINDOW_EXPOSURE_TEST_ROOM"] else {
            throw XCTSkip("Set WINDOW_EXPOSURE_TEST_ROOM to the window room package")
        }
        let room = URL(fileURLWithPath: directory, isDirectory: true)
        let metadata = try XCTUnwrap(RoomCatalog.metadata(in: room))
        XCTAssertTrue(RoomExposure.limitsGeneratedWindowLift(folder: room.lastPathComponent, metadata: metadata, enabled: true))
        XCTAssertFalse(RoomExposure.limitsGeneratedWindowLift(folder: room.lastPathComponent, metadata: metadata, enabled: false))
        XCTAssertFalse(RoomExposure.limitsGeneratedWindowLift(folder: "bundled-room", metadata: metadata, enabled: true))
        var metered = RoomExposure()
        let observedEV = log2(1.405)
        metered.meter(face: 0.18, seat: 0.35, peak: nil, highlight: nil, preferredEV: observedEV)
        XCTAssertEqual(metered.targetEV, observedEV, accuracy: 1e-8)
        metered.limitWindowLift(daylight: 1)
        metered.step(seconds: 1, enteringRoom: true)
        XCTAssertEqual(metered.seatGain, exp2(0.25), accuracy: 1e-8)
    }

    func testNightRetainsHalfTheAuthoredStopsAfterTheViewAndManualTrim() throws {
        let view = try XCTUnwrap(RoomView(field: "pbr_neutral", directory: FileManager.default.temporaryDirectory))
        let wall = RoomView.ExposureResponse(view: view, whitePoint: .infinity, context: CIContext(),
            patches: [.init(0.03, 0.015, 0.01), .init(0.13, 0.09, 0.04)])
        for trim in [-1.0, 0, 1] {
            var meter = RoomExposure()
            meter.reset(trimEV: trim)
            meter.meter(face: 0.6, seat: 0.006, peak: nil, highlight: nil)
            let uncapped = meter.targetEV
            meter.limitNight(wall: wall, dayLuma: 0.4, authoredRatio: 0.25, share: 0)
            XCTAssertEqual(meter.targetEV, uncapped)
            meter.limitNight(wall: wall, dayLuma: 0.4, authoredRatio: 0.25, share: 1)
            meter.step(seconds: 120)
            XCTAssertLessThan(meter.targetEV, uncapped)
            XCTAssertEqual(wall.displayLevel(at: meter.value), 0.2, accuracy: 0.0001)
        }
    }

    /// Measure the export independently at physical wall rectangles projected
    /// into the fixed 1280 × 720 view. Coordinates here use Core Image's origin.
    func testRenderedNightWallIsDarkerThanDayAndExposureSurvivesZoom() throws {
        guard let places = ProcessInfo.processInfo.environment["EXPOSURE_TEST_PLACES"] else {
            throw XCTSkip("Set EXPOSURE_TEST_PLACES to the original room packages")
        }
        let bin = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("LiveSplat")
        let root = ProcessInfo.processInfo.environment["LIVE_OUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let out = root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: out) }
        let context = CIContext()
        func wall(_ room: String, _ state: String, _ patch: CGRect) throws -> Float {
            let directory = out.appendingPathComponent(room + "-" + state)
            let process = Process(), result = Pipe()
            process.executableURL = bin
            process.arguments = ["--headless", places + "/" + room, directory.path, "stagetest", "exposure-zoom"]
            process.environment = ProcessInfo.processInfo.environment.merging(
                ["STATE": state, "LIVE_OUT": directory.path, "CAM_BLOOM": "0", "CAM_VEIL": "0"]) { _, test in test }
            process.standardOutput = result
            try process.run()
            process.waitUntilExit()
            let output = String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, output)
            let gains = try XCTUnwrap(output.split(separator: "\n").last?.split(separator: " ").compactMap { Double($0) })
            XCTAssertEqual(gains.count, 2, output)
            let wide = try XCTUnwrap(gains.first), zoomed = try XCTUnwrap(gains.last)
            XCTAssertGreaterThan(wide, 0)
            XCTAssertEqual(wide, zoomed, accuracy: 1e-10, room + " " + state)
            let image = try XCTUnwrap(CIImage(contentsOf: directory.appendingPathComponent("room.png")))
            let mean = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: patch)])
            var rgb = SIMD4<Float>.zero
            context.render(mean, toBitmap: &rgb, rowBytes: 16, bounds: mean.extent, format: .RGBAf,
                           colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB))
            return rgb.x * 0.2126 + rgb.y * 0.7152 + rgb.z * 0.0722
        }
        for (room, dim, patch) in [
            ("b12_it20_tall", "night", CGRect(x: 376, y: 366, width: 82, height: 46)),
            ("b13_08_r8", "night", CGRect(x: 379, y: 457, width: 85, height: 85)),
            ("b14_10_r8", "evening", CGRect(x: 534, y: 418, width: 212, height: 121))
        ] {
            let day = try wall(room, "day", patch), night = try wall(room, dim, patch)
            // The surveyed daytime wall reaches this 0.17 cheek within 8-bit rounding and vignetting.
            XCTAssertGreaterThan(day, 0.16, room)
            XCTAssertGreaterThan(night, 0, room)
            XCTAssertLessThan(night, day, room)
        }
    }
}
