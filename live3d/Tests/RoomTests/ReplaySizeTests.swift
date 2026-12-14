import XCTest
@testable import LiveSplat

final class ReplaySizeTests: XCTestCase {
    private let clip = ["LiveSplat", "room", "out", "clip", "input.mov"]

    func testLiveOutputUsesFullHDWithOrWithoutRoomArguments() {
        XCTAssertEqual(ReplaySize.resolve(["app"], live: true), .fullHD)
        XCTAssertEqual(ReplaySize.resolve(["app", "room", "out"], live: true), .fullHD)
    }

    func testOnlyExplicitFileReplayChangesSize() {
        XCTAssertEqual(ReplaySize.resolve([]), .hd)
        XCTAssertEqual(ReplaySize.resolve(clip), .hd)
        XCTAssertEqual(ReplaySize.resolve(clip + ["size=1280x720"]), .hd)
        XCTAssertEqual(ReplaySize.resolve(["app", "room", "out", "synth", "frame", "size=1920x1080"]), .hd)
        XCTAssertNil(ReplaySize.resolve(clip + ["size=1920x720"]))
        XCTAssertNil(ReplaySize.resolve(clip + ["size=1280x720", "size=1920x1080"]))
    }

    func testNativeFrameAndLensScale() throws {
        let full = try XCTUnwrap(ReplaySize.resolve(clip + ["movie=prores", "size=1920x1080"]))
        let sensor = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(full.dimensions, sensor)
        XCTAssertEqual(full.dimensions.width / 2, 960)
        XCTAssertEqual(full.dimensions.height / 2, 540)
        XCTAssertEqual(CameraLensFit.naturalFloor(wallMetres: 3.8) * full.pixelScale, 1.05, accuracy: 0.00001)
        XCTAssertEqual(CameraLensFit.upscaleSigma(cameraSize: sensor, outputSize: full.dimensions), 0)
        XCTAssertGreaterThan(CameraLensFit.upscaleSigma(cameraSize: ReplaySize.hd.dimensions, outputSize: sensor), 0)
    }
}
