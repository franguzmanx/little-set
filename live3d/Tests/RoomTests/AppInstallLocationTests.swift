import CoreImage
import XCTest
@testable import LiveSplat

final class AppInstallLocationTests: XCTestCase {
    private let home = FileManager.default.homeDirectoryForCurrentUser

    func testAppsInsideApplicationsDoNotPrompt() {
        let app = URL(fileURLWithPath: "/Applications/Little Set.app", isDirectory: true)
        XCTAssertFalse(AppInstallLocation.needsMoveToApplications(bundleURL: app, hasEmbeddedExtension: true, environment: [:]))
        let nested = URL(fileURLWithPath: "/Applications/Utilities/Little Set.app", isDirectory: true)
        XCTAssertFalse(AppInstallLocation.needsMoveToApplications(bundleURL: nested, hasEmbeddedExtension: true, environment: [:]))
    }

    func testAppsInDMGTranslocationOrDownloadsPromptToMove() {
        let dmg = URL(fileURLWithPath: "/Volumes/Little Set/Little Set.app", isDirectory: true)
        XCTAssertTrue(AppInstallLocation.needsMoveToApplications(bundleURL: dmg, hasEmbeddedExtension: true, environment: [:]))
        XCTAssertTrue(AppInstallLocation.isTemporaryMountOrTranslocated(dmg))

        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/abc/T/AppTranslocation/1234/d/Little Set.app", isDirectory: true)
        XCTAssertTrue(AppInstallLocation.needsMoveToApplications(bundleURL: translocated, hasEmbeddedExtension: true, environment: [:]))
        XCTAssertTrue(AppInstallLocation.isTemporaryMountOrTranslocated(translocated))

        let downloads = home.appendingPathComponent("Downloads/Little Set.app", isDirectory: true)
        XCTAssertTrue(AppInstallLocation.needsMoveToApplications(bundleURL: downloads, hasEmbeddedExtension: true, environment: [:]))
        XCTAssertFalse(AppInstallLocation.isTemporaryMountOrTranslocated(downloads))
    }

    func testDevBuildsAndEnvOverrideDoNotPrompt() {
        let cli = home.appendingPathComponent("Developer/live3d/.build/debug/LiveSplat")
        XCTAssertFalse(AppInstallLocation.needsMoveToApplications(bundleURL: cli, hasEmbeddedExtension: true, environment: [:]))

        let devApp = home.appendingPathComponent("Downloads/Little Set.app", isDirectory: true)
        XCTAssertFalse(AppInstallLocation.needsMoveToApplications(bundleURL: devApp, hasEmbeddedExtension: false, environment: [:]))
        XCTAssertFalse(AppInstallLocation.needsMoveToApplications(bundleURL: devApp, hasEmbeddedExtension: true,
                                                                  environment: ["LITTLE_SET_SKIP_MOVE_PROMPT": "1"]))
    }

    func testAtomicInstallCopyReplacesExistingAppCleanly() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("AppInstallLocationTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let src = tmp.appendingPathComponent("Source/Little Set.app", isDirectory: true)
        let dst = tmp.appendingPathComponent("Dest/Little Set.app", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try "new-version".write(to: src.appendingPathComponent("Contents/version.txt"), atomically: true, encoding: .utf8)
        try "old-version".write(to: dst.appendingPathComponent("Contents/version.txt"), atomically: true, encoding: .utf8)

        try AppInstallLocation.installCopy(from: src, to: dst)
        let installed = try String(contentsOf: dst.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        XCTAssertEqual(installed, "new-version")
    }

    func testDestinationURLNormalizesDuplicateAppNames() {
        let dup = home.appendingPathComponent("Downloads/Little Set 2.app", isDirectory: true)
        XCTAssertEqual(AppInstallLocation.destinationURL(for: dup).path, "/Applications/Little Set.app")
    }

    func testSingleInstanceHandoffPreventsDuplicatesWhileAllowingUpgrades() {
        let apps = URL(fileURLWithPath: "/Applications/Little Set.app", isDirectory: true)
        let dmg = URL(fileURLWithPath: "/Volumes/Little Set/Little Set.app", isDirectory: true)

        // Same app already running -> hand off.
        XCTAssertTrue(AppInstallLocation.shouldHandOffToRunningInstance(
            currentBundleURL: apps, currentBuild: 192, runningBundleURL: apps, runningBuild: 192, arguments: []))

        // Same or older build opened from DMG while /Applications is running -> hand off.
        XCTAssertTrue(AppInstallLocation.shouldHandOffToRunningInstance(
            currentBundleURL: dmg, currentBuild: 192, runningBundleURL: apps, runningBuild: 192, arguments: []))
        XCTAssertTrue(AppInstallLocation.shouldHandOffToRunningInstance(
            currentBundleURL: dmg, currentBuild: 190, runningBundleURL: apps, runningBuild: 192, arguments: []))

        // Strictly newer build opened from DMG -> allow upgrade flow to proceed.
        XCTAssertFalse(AppInstallLocation.shouldHandOffToRunningInstance(
            currentBundleURL: dmg, currentBuild: 193, runningBundleURL: apps, runningBuild: 192, arguments: []))

        // Internal --cmio-relaunch never hands off to the exiting process.
        XCTAssertFalse(AppInstallLocation.shouldHandOffToRunningInstance(
            currentBundleURL: apps, currentBuild: 192, runningBundleURL: apps, runningBuild: 192,
            arguments: [VirtualCam.relaunchArg]))
    }

    func testCompressedHEICRoomDiscoveryAndHighRadianceRoundTrip() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("HEICRoomTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        // Minimal valid room folder using .heic for bg_* and .exr for fg_*/person_* plus beauty.heic.
        let setJSON = #"{"name":"Test Room","plate":{"view_horizontal_degrees":58,"reference_view_size":[1280,720],"display_offset_y_px":0},"over":[1,1],"tilt":8,"tilt_max":90}"#
        try setJSON.write(to: tmp.appendingPathComponent("set.json"), atomically: true, encoding: .utf8)
        for n in RoomCatalog.names {
            try Data().write(to: tmp.appendingPathComponent("bg_\(n).heic"))
            try Data().write(to: tmp.appendingPathComponent("fg_\(n).exr"))
            try Data().write(to: tmp.appendingPathComponent("person_\(n).exr"))
        }
        try Data().write(to: tmp.appendingPathComponent("beauty.heic"))

        XCTAssertEqual(RoomCatalog.plateURL(named: "bg_key", in: tmp)?.pathExtension, "heic")
        XCTAssertEqual(RoomCatalog.beautyURL(in: tmp)?.lastPathComponent, "beauty.heic")
        let rooms = RoomCatalog.installed(in: [tmp.deletingLastPathComponent()], explicit: tmp)
        XCTAssertTrue(rooms.contains { $0.directory == tmp })

        // Verify HDR plate with peak 301.5 linear round-trips cleanly via PQ10 + scale factor 8.0
        // (CoreImage PQ maps 1.0 = 203 nits, so 10,000 nits ceiling = linear 49.26).
        let extLin = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let pqSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
        let ctx = CIContext(options: [.workingColorSpace: extLin])
        let w = 32, h = 32
        let scale: Float = 8.0
        var pixels = [Float](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            pixels[i * 4 + 0] = 301.5 / scale
            pixels[i * 4 + 1] = 240.0 / scale
            pixels[i * 4 + 2] = 180.0 / scale
            pixels[i * 4 + 3] = 1.0
        }
        let raw = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        let src = CIImage(bitmapData: raw, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: extLin)
        let heicURL = tmp.appendingPathComponent("hdr_test.heic")
        try ctx.writeHEIF10Representation(
            of: src, to: heicURL, colorSpace: pqSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.88]
        )
        let decoded = try XCTUnwrap(CIImage(contentsOf: heicURL)).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: CGFloat(scale), y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: CGFloat(scale), z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(scale), w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
        var out = [Float](repeating: 0, count: w * h * 4)
        ctx.render(decoded, toBitmap: &out, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: extLin)
        let mid = (h / 2 * w + w / 2) * 4
        XCTAssertEqual(out[mid + 0], 301.5, accuracy: 6.0)
        XCTAssertEqual(out[mid + 1], 240.0, accuracy: 5.0)
        XCTAssertEqual(out[mid + 2], 180.0, accuracy: 5.0)
    }
}
