import CoreImage
import CoreVideo
import IOSurface
import Metal
import XCTest
@testable import LiveSplat

final class ShakeFollowTests: XCTestCase {
    private func makeSyntheticBuffers(smallWidth sw: Int, smallHeight sh: Int,
                                      shiftY: Double, flipped: Bool,
                                      smallPool: BufPool? = nil,
                                      mattePool: BufPool? = nil) throws -> (CVPixelBuffer, CVPixelBuffer) {
        let mw = sw * 2, mh = sh * 2
        let sPool = smallPool ?? BufPool(sw, sh, kCVPixelFormatType_64RGBAHalf)
        let mPool = mattePool ?? BufPool(mw, mh, kCVPixelFormatType_OneComponent16Half)
        let small = try XCTUnwrap(sPool.make())
        let matte = try XCTUnwrap(mPool.make())

        XCTAssertEqual(CVPixelBufferLockBaseAddress(small, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(small, []) }
        XCTAssertEqual(CVPixelBufferLockBaseAddress(matte, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(matte, []) }

        let sBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(small)).assumingMemoryBound(to: Float16.self)
        let mBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: Float16.self)
        let sStride = CVPixelBufferGetBytesPerRow(small) / 2
        let mStride = CVPixelBufferGetBytesPerRow(matte) / 2

        for y in 0..<sh {
            let logicalY = flipped ? Double(sh - 1 - y) : Double(y)
            let wy = (logicalY - shiftY) / Double(sh)
            let row = y * sStride
            for x in 0..<sw {
                let wx = Double(x) / Double(sw)
                // Multi-frequency textured room pattern so all background tiles have strong gradients.
                let v = 0.45
                    + 0.16 * sin(wx * 29.0) * cos(wy * 23.0)
                    + 0.12 * cos(wx * 53.0 + wy * 37.0)
                    + 0.08 * sin((wx + wy) * 71.0)
                let r = Float16(max(0.05, min(0.95, v * 1.05)))
                let g = Float16(max(0.05, min(0.95, v * 0.98)))
                let b = Float16(max(0.05, min(0.95, v * 0.92)))
                let off = row + x * 4
                sBase[off] = r
                sBase[off + 1] = g
                sBase[off + 2] = b
                sBase[off + 3] = Float16(1.0)
            }
        }

        // Put a compact person silhouette in the center so plenty of room tiles remain visible.
        let cx = Double(mw) * 0.5, cy = Double(mh) * 0.65
        let rx = Double(mw) * 0.14, ry = Double(mh) * 0.25
        for y in 0..<mh {
            let logicalY = flipped ? Double(mh - 1 - y) : Double(y)
            let dy = (logicalY - cy) / ry
            let row = y * mStride
            for x in 0..<mw {
                let dx = (Double(x) - cx) / rx
                mBase[row + x] = (dx * dx + dy * dy) < 1.0 ? Float16(1.0) : Float16(0.0)
            }
        }
        return (small, matte)
    }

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

    func testDeferredCompactSnapshotsMatchDirectMeasurementExactly() throws {
        #if !arch(arm64)
        throw XCTSkip("Direct FP16 buffer sampling is arm64-only")
        #endif
        let dummy = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        let range: ClosedRange<CGFloat> = -15...15
        let half: CGFloat = 34

        for (sw, sh, flipped) in [(960, 540, true), (640, 360, false)] {
            // Part A: 5 deferred frames (no overflow), followed by a lid tick waking up replayDeferred().
            let shiftsA: [Double] = [0.0, 0.0, 0.0, 1.5, 3.0, 4.5, 6.0, 7.5]
            let framesA = try shiftsA.map { try makeSyntheticBuffers(smallWidth: sw, smallHeight: sh, shiftY: $0, flipped: flipped) }

            let directA = Shake()
            directA.enabled = false
            directA.follow = true
            directA.trace = [:] // disables deferral so every frame measures immediately

            let deferredA = Shake()
            deferredA.enabled = false
            deferredA.follow = true

            for (i, (small, matte)) in framesA.enumerated() {
                let lid = i >= 5 ? 112.0 : 110.0
                for sk in [directA, deferredA] {
                    sk.lidReading = lid
                    sk.basePitch = 20.0
                    sk.update(frame: dummy, mask: dummy, tag: i, half: half,
                              smallBuffer: small, matteBuffer: matte, flipped: flipped)
                }
                let directPitch = directA.follow(aimTilt: CGFloat(lid - 110), aimRoll: 0, range: range).0
                let deferredPitch = deferredA.follow(aimTilt: CGFloat(lid - 110), aimRoll: 0, range: range).0
                if i < 5 {
                    XCTAssertEqual(deferredA.deferredCount, i + 1)
                    XCTAssertEqual(deferredA.deferredPendingBufferCount, 0)
                } else {
                    XCTAssertEqual(deferredA.deferredCount, 0)
                    XCTAssertEqual(deferredA.turn, directA.turn)
                    XCTAssertEqual(deferredA.rawTurn, directA.rawTurn)
                    XCTAssertEqual(deferredA.trusted, directA.trusted)
                    XCTAssertEqual(deferredA.lastSupport, directA.lastSupport)
                    XCTAssertEqual(deferredA.lastTiles, directA.lastTiles)
                    XCTAssertEqual(deferredA.lastReason, directA.lastReason)
                    XCTAssertEqual(deferredPitch, directPitch)
                }
            }
            XCTAssertNotNil(deferredA.turn)

            // Part B: 10 deferred frames (overflow > 6), verifying exact match with direct replay of the last 6 frames.
            let shiftsB: [Double] = (0..<12).map { Double($0) * 1.2 }
            let framesB = try shiftsB.map { try makeSyntheticBuffers(smallWidth: sw, smallHeight: sh, shiftY: $0, flipped: flipped) }

            let deferredB = Shake()
            deferredB.enabled = false
            deferredB.follow = true

            let directB = Shake()
            directB.enabled = false
            directB.follow = true
            directB.trace = [:]

            for i in 0..<10 {
                deferredB.lidReading = 110.0
                deferredB.basePitch = 20.0
                deferredB.update(frame: dummy, mask: dummy, tag: i, half: half,
                                 smallBuffer: framesB[i].0, matteBuffer: framesB[i].1, flipped: flipped)
                _ = deferredB.follow(aimTilt: 0, aimRoll: 0, range: range)
            }
            XCTAssertEqual(deferredB.deferredCount, 6)
            XCTAssertEqual(deferredB.deferredPendingBufferCount, 0)

            // Feed frames 4..9 directly into directB (matching the 6-frame post-overflow replay window).
            for i in 4..<10 {
                directB.lidReading = 110.0
                directB.basePitch = 20.0
                directB.update(frame: dummy, mask: dummy, tag: i, half: half,
                               smallBuffer: framesB[i].0, matteBuffer: framesB[i].1, flipped: flipped)
                _ = directB.follow(aimTilt: 0, aimRoll: 0, range: range)
            }

            // Trigger replay on frame 10 and verify frames 10 and 11 are bit-identical.
            for i in 10..<12 {
                for sk in [directB, deferredB] {
                    sk.lidReading = 112.0
                    sk.basePitch = 20.0
                    sk.update(frame: dummy, mask: dummy, tag: i, half: half,
                              smallBuffer: framesB[i].0, matteBuffer: framesB[i].1, flipped: flipped)
                }
                let directPitch = directB.follow(aimTilt: 2, aimRoll: 0, range: range).0
                let deferredPitch = deferredB.follow(aimTilt: 2, aimRoll: 0, range: range).0
                XCTAssertEqual(deferredB.turn, directB.turn)
                XCTAssertEqual(deferredB.rawTurn, directB.rawTurn)
                XCTAssertEqual(deferredB.trusted, directB.trusted)
                XCTAssertEqual(deferredB.lastSupport, directB.lastSupport)
                XCTAssertEqual(deferredB.lastTiles, directB.lastTiles)
                XCTAssertEqual(deferredB.lastReason, directB.lastReason)
                XCTAssertEqual(deferredPitch, directPitch)
            }
            XCTAssertNotNil(deferredB.turn)
        }
    }

    func testDeferredDoesNotPinSixFullResSurfacesAndClearsOnReset() throws {
        #if !arch(arm64)
        throw XCTSkip("Direct FP16 buffer sampling is arm64-only")
        #endif
        let dummy = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        let range: ClosedRange<CGFloat> = -15...15
        let shake = Shake()
        shake.enabled = false
        shake.follow = true
        shake.lidReading = 110
        shake.basePitch = 20

        func surfaceID(_ pb: CVPixelBuffer) throws -> IOSurfaceID {
            let surface = try XCTUnwrap(CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue())
            return IOSurfaceGetID(surface)
        }

        // Sync path (matteCommandBuffer == nil): buffers return to the pool immediately,
        // so 8 deferred frames reuse 1 IOSurface instead of pinning 6 full-res pairs.
        let syncSmallPool = BufPool(960, 540, kCVPixelFormatType_64RGBAHalf)
        let syncMattePool = BufPool(1920, 1080, kCVPixelFormatType_OneComponent16Half)
        var syncSmallIDs = Set<IOSurfaceID>()
        var syncMatteIDs = Set<IOSurfaceID>()
        for i in 0..<8 {
            try autoreleasepool {
                let (small, matte) = try makeSyntheticBuffers(
                    smallWidth: 960, smallHeight: 540, shiftY: Double(i), flipped: true,
                    smallPool: syncSmallPool, mattePool: syncMattePool
                )
                syncSmallIDs.insert(try surfaceID(small))
                syncMatteIDs.insert(try surfaceID(matte))
                shake.update(frame: dummy, mask: dummy, tag: i, half: 34,
                             smallBuffer: small, matteBuffer: matte, flipped: true)
                _ = shake.follow(aimTilt: 0, aimRoll: 0, range: range)
            }
        }
        XCTAssertEqual(shake.deferredCount, 6)
        XCTAssertEqual(shake.deferredPendingBufferCount, 0)
        XCTAssertLessThanOrEqual(syncSmallIDs.count, 2, "Sync deferral must recycle pooled small surfaces instead of pinning 6")
        XCTAssertLessThanOrEqual(syncMatteIDs.count, 2, "Sync deferral must recycle pooled matte surfaces instead of pinning 6")

        // clearDeferred releases all retained snapshots and pool entries.
        shake.clearDeferred()
        XCTAssertEqual(shake.deferredCount, 0)
        XCTAssertEqual(shake.deferredPendingBufferCount, 0)
        XCTAssertEqual(shake.deferredSnapshotPoolCount, 0)

        // Async Metal command buffer path: never prematurely commits current frame's cb,
        // compacts previous frame once its cb completes, and never pins > 1 pending surface pair.
        if let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() {
            let asyncSmallPool = BufPool(960, 540, kCVPixelFormatType_64RGBAHalf)
            let asyncMattePool = BufPool(1920, 1080, kCVPixelFormatType_OneComponent16Half)
            var asyncSmallIDs = Set<IOSurfaceID>()
            var asyncMatteIDs = Set<IOSurfaceID>()
            var prevCB: MTLCommandBuffer?

            for i in 0..<8 {
                if let cb = prevCB {
                    cb.commit()
                    cb.waitUntilCompleted()
                }
                let cb = try XCTUnwrap(queue.makeCommandBuffer())
                try autoreleasepool {
                    let (small, matte) = try makeSyntheticBuffers(
                        smallWidth: 960, smallHeight: 540, shiftY: Double(i), flipped: true,
                        smallPool: asyncSmallPool, mattePool: asyncMattePool
                    )
                    asyncSmallIDs.insert(try surfaceID(small))
                    asyncMatteIDs.insert(try surfaceID(matte))
                    shake.update(frame: dummy, mask: dummy, tag: 100 + i, half: 34,
                                 smallBuffer: small, matteBuffer: matte, flipped: true,
                                 matteCommandBuffer: cb)
                    _ = shake.follow(aimTilt: 0, aimRoll: 0, range: range)
                }
                XCTAssertEqual(cb.status, .notEnqueued, "Deferral must not commit or stall on the current uncommitted command buffer")
                XCTAssertEqual(shake.deferredPendingBufferCount, 1)
                prevCB = cb
            }
            prevCB?.commit()
            prevCB?.waitUntilCompleted()

            XCTAssertEqual(shake.deferredCount, 6)
            XCTAssertLessThanOrEqual(asyncSmallIDs.count, 3, "Async deferral must keep at most the in-flight surface, never 6")
            XCTAssertLessThanOrEqual(asyncMatteIDs.count, 3, "Async deferral must keep at most the in-flight surface, never 6")

            // resetFollow releases all deferred entries and snapshot pool buffers completely.
            shake.resetFollow()
            XCTAssertEqual(shake.deferredCount, 0)
            XCTAssertEqual(shake.deferredPendingBufferCount, 0)
            XCTAssertEqual(shake.deferredSnapshotPoolCount, 0)
        }
    }
}
