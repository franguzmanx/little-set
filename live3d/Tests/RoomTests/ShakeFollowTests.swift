import XCTest
@testable import LiveSplat

final class ShakeFollowTests: XCTestCase {
    func testResetFollowStartsAtLiveSensorsAfterCapturePause() {
        let shake = Shake()
        shake.follow = true
        let range: ClosedRange<CGFloat> = -15...15

        // Before pause, the laptop was tilted sharply forward (-13.7 deg).
        shake.lidReading = 118
        shake.basePitch = 41.7
        let before = shake.follow(aimTilt: -13.7, aimRoll: 0, range: range).0
        XCTAssertEqual(before, -13.7, accuracy: 0.05)

        // Capture pauses while the user puts the Mac back on the stand (-2.0 deg).
        shake.resetFollow()
        shake.lidReading = 118
        shake.basePitch = 30.0
        let resumed = shake.follow(aimTilt: -2.0, aimRoll: 0, range: range).0
        XCTAssertEqual(resumed, -2.0, accuracy: 0.05)
    }

    func testSettledSensorsRecoverFromLargeMismatchWithoutSticking() {
        let shake = Shake()
        shake.follow = true
        let range: ClosedRange<CGFloat> = -15...15

        // Start far down (-13.7 deg), then sensors jump to a steady -2.0 deg with no picture motion.
        shake.lidReading = 118
        shake.basePitch = 41.7
        _ = shake.follow(aimTilt: -13.7, aimRoll: 0, range: range)

        shake.basePitch = 30.0
        var pitch: CGFloat = -13.7
        for _ in 0..<80 {
            pitch = shake.follow(aimTilt: -2.0, aimRoll: 0, range: range).0
        }
        XCTAssertEqual(pitch, -2.0, accuracy: 0.35)
        XCTAssertEqual(shake.openLeft, 0)
    }

    func testSmallStationaryResidualDoesNotDragRoomBack() {
        let shake = Shake()
        shake.follow = true
        let range: ClosedRange<CGFloat> = -15...15

        // Start steady at 0 deg.
        shake.lidReading = 118
        shake.basePitch = 28.0
        for _ in 0..<5 { _ = shake.follow(aimTilt: 0, aimRoll: 0, range: range) }

        // Sensors move to +1.0 deg while a tiny overshoot puts R at +1.5 deg (within 1 deg quantization).
        // Simulate sensors stepping +1.5 then settling back to +1.0 (opposing / flat sensors).
        shake.basePitch = 26.5
        for _ in 0..<4 { _ = shake.follow(aimTilt: 1.5, aimRoll: 0, range: range) }
        let peak = shake.follow(aimTilt: 1.5, aimRoll: 0, range: range).0
        XCTAssertGreaterThan(peak, 1.0)

        // Now sensors settle 0.5 deg below R (<= 1.0 deg): recovering must not trigger and drag it back.
        shake.basePitch = Double(118 - 90 - (peak - 0.5))
        for _ in 0..<4 { _ = shake.follow(aimTilt: peak - 0.5, aimRoll: 0, range: range) }
        let afterSettle = shake.follow(aimTilt: peak - 0.5, aimRoll: 0, range: range).0
        var finalPitch = afterSettle
        for _ in 0..<25 {
            finalPitch = shake.follow(aimTilt: peak - 0.5, aimRoll: 0, range: range).0
        }
        XCTAssertEqual(finalPitch, afterSettle, accuracy: 0.05)
    }
}
