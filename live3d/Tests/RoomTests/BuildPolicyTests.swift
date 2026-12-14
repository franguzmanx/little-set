import XCTest
@testable import LiveSplat

final class BuildPolicyTests: XCTestCase {
    private func check(_ packaged: Bool, _ id: String?, official: Bool,
                       file: StaticString = #filePath, line: UInt = #line) {
        let policy = BuildPolicy(isPackagedApp: packaged, bundleIdentifier: id)
        XCTAssertEqual(policy.isOfficialBuild, official, file: file, line: line)
        XCTAssertEqual(policy.callCameraOverride(setting: nil), !official, file: file, line: line)
        XCTAssertEqual(policy.callCameraOverride(setting: "1"), !official, file: file, line: line)
        XCTAssertFalse(policy.callCameraOverride(setting: "0"), file: file, line: line)
        XCTAssertEqual(policy.allowsUpdater(productUI: true, capturing: false, hasFeed: true), official, file: file, line: line)
        XCTAssertFalse(policy.allowsUpdater(productUI: false, capturing: false, hasFeed: true))
        XCTAssertFalse(policy.allowsUpdater(productUI: true, capturing: true, hasFeed: true))
        XCTAssertFalse(policy.allowsUpdater(productUI: true, capturing: false, hasFeed: false))
    }

    func testPackagedPreview() { check(true, "com.littleset.preview", official: true) }
    func testPackagedApp() { check(true, "com.littleset.app", official: true) }
    func testPackagedOSS() { check(true, "com.example.littleset.app", official: false) }
    func testOtherPackagesAndSourceBuilds() {
        for id in [nil, "com.littleset.preview.camera", "com.example.littleset.app", "com.littleset.APP"] {
            check(true, id, official: false)
            check(false, id, official: false)
        }
        check(false, "com.littleset.preview", official: false)
        check(false, "com.littleset.app", official: false)
    }
}
