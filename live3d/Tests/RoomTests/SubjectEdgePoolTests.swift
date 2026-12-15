import CoreImage
import XCTest
@testable import LiveSplat

final class SubjectEdgePoolTests: XCTestCase {
    private func flat(_ value: CGFloat, extent: CGRect) -> CIImage {
        let space = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let color = CIColor(red: value, green: value, blue: value, alpha: 1, colorSpace: space)!
        return CIImage(color: color).cropped(to: extent)
    }

    func testMetalPathDoesNotAllocateHistoryPool() throws {
        let edge = SubjectEdge()
        XCTAssertFalse(edge.hasAllocatedPool)

        let ext1 = CGRect(x: 0, y: 0, width: 128, height: 72)
        let room1 = flat(0.2, extent: ext1)
        let person1 = flat(0.5, extent: ext1)
        let mask1 = flat(0.0, extent: ext1)
        let clear1 = CIImage(color: .clear).cropped(to: ext1)

        // Frame 1 triggers background recording; Metal path must still avoid creating BufPool.
        XCTAssertNotNil(edge.compose(
            room: room1, person: person1, native: mask1, foreground: clear1,
            frame: 1, pose: .zero, cameraToMatte: .identity,
            hasOwnership: false, useMetal: true
        ))
        XCTAssertNotNil(edge.metalInputs)
        edge.submitHistory(meter: nil)
        XCTAssertFalse(edge.hasAllocatedPool)

        // Changing extent size must not eagerly allocate a pool on the Metal path either.
        let ext2 = CGRect(x: 0, y: 0, width: 160, height: 90)
        XCTAssertNotNil(edge.compose(
            room: flat(0.2, extent: ext2), person: flat(0.5, extent: ext2),
            native: flat(0.0, extent: ext2), foreground: CIImage(color: .clear).cropped(to: ext2),
            frame: 4, pose: .zero, cameraToMatte: .identity,
            hasOwnership: false, useMetal: true
        ))
        edge.submitHistory(meter: nil)
        XCTAssertFalse(edge.hasAllocatedPool)
    }

    func testReferenceFallbackLazilyAllocatesPoolOnSubmitHistory() throws {
        let edge = SubjectEdge()
        XCTAssertFalse(edge.hasAllocatedPool)

        let ext = CGRect(x: 0, y: 0, width: 64, height: 48)
        let room = flat(0.2, extent: ext)
        let person = flat(0.4, extent: ext)
        let mask = flat(0.0, extent: ext)
        let clear = CIImage(color: .clear).cropped(to: ext)

        // Frame 0 does not record history -> pool stays unallocated even on reference path.
        XCTAssertNotNil(edge.compose(
            room: room, person: person, native: mask, foreground: clear,
            frame: 0, pose: .zero, cameraToMatte: .identity,
            hasOwnership: false, useMetal: false
        ))
        XCTAssertNil(edge.metalInputs)
        edge.submitHistory(meter: nil)
        XCTAssertFalse(edge.hasAllocatedPool)

        // Frame 1 schedules nextObservation -> pool is created lazily inside submitHistory.
        XCTAssertNotNil(edge.compose(
            room: room, person: person, native: mask, foreground: clear,
            frame: 1, pose: .zero, cameraToMatte: .identity,
            hasOwnership: false, useMetal: false
        ))
        XCTAssertFalse(edge.hasAllocatedPool)
        edge.submitHistory(meter: nil)
        XCTAssertTrue(edge.hasAllocatedPool)

        // Frame 2 consumes the rendered history cleanly.
        let frame2 = try XCTUnwrap(edge.compose(
            room: room, person: person, native: mask, foreground: clear,
            frame: 2, pose: .zero, cameraToMatte: .identity,
            hasOwnership: false, useMetal: false
        ))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        var px = [Float](repeating: 0, count: 64 * 48 * 4)
        CIContext(options: [.workingColorSpace: space]).render(
            frame2, toBitmap: &px, rowBytes: 64 * 16, bounds: ext, format: .RGBAf, colorSpace: space
        )
        XCTAssertEqual(px[0], 0.2, accuracy: 0.01)

        // Switching extent releases the stale pool without eagerly creating a replacement.
        let ext2 = CGRect(x: 0, y: 0, width: 96, height: 64)
        XCTAssertNotNil(edge.compose(
            room: flat(0.2, extent: ext2), person: flat(0.4, extent: ext2),
            native: flat(0.0, extent: ext2), foreground: CIImage(color: .clear).cropped(to: ext2),
            frame: 3, pose: .zero, cameraToMatte: .identity,
            hasOwnership: false, useMetal: true
        ))
        XCTAssertFalse(edge.hasAllocatedPool)
    }
}
