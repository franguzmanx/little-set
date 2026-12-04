import CoreVideo
import XCTest
@testable import LiveSplat

/// With the people switch on "only me", a second person beside the presenter is taken out.
final class PresenterGuestTests: XCTestCase {
    private let columns = 128, rows = 72

    /// Two separate silhouettes: the presenter on the left, a guest of the same size on the right.
    private func matte() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, columns, rows, kCVPixelFormatType_OneComponent8, nil, &buffer), kCVReturnSuccess)
        let matte = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(matte, [])
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(matte)
        for y in 0..<rows {
            for x in 0..<columns {
                let person = y >= 14 && ((20..<52).contains(x) || (78..<108).contains(x))
                pixels[y*stride+x] = person ? 255 : 0
            }
        }
        CVPixelBufferUnlockBaseAddress(matte, [])
        return matte
    }

    private let presenterFace = CGRect(x: 0.20, y: 0.25, width: 0.16, height: 0.28)
    private let guestFace = CGRect(x: 0.66, y: 0.26, width: 0.15, height: 0.26)

    /// "Show Only Me": a person beside the presenter stays out however long they sit there.
    func testPersonBesideThePresenterStaysOut() throws {
        let picture = try matte()
        var presenter = PresenterMatte()
        for frame in 1...150 {
            if frame % 15 == 1 { presenter.observe([presenterFace, guestFace], frame: frame) }
            // nil would mean the whole camera cut-out is kept.
            XCTAssertNotNil(presenter.selection(in: picture, camera: picture, frame: frame), "frame \(frame)")
        }
    }

    func testPresenterAloneKeepsTheWholeCutOut() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, columns, rows, kCVPixelFormatType_OneComponent8, nil, &buffer), kCVReturnSuccess)
        let picture = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(picture, [])
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(picture)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(picture)
        for y in 0..<rows { for x in 0..<columns { pixels[y*stride+x] = y >= 14 && (20..<52).contains(x) ? 255 : 0 } }
        CVPixelBufferUnlockBaseAddress(picture, [])
        var presenter = PresenterMatte()
        for frame in 1...40 {
            presenter.observe([presenterFace], frame: frame)
            XCTAssertNil(presenter.selection(in: picture, camera: picture, frame: frame), "frame \(frame)")
        }
    }

    /// Two people who touch: the cells of the other person are found from Vision's label for each person.
    func testOtherPersonIsEveryoneWhoIsNotUnderThePresentersFace() throws {
        // Labels as Vision gives them: 0 background, 1 the person on the left, 2 the person on the right. They meet at x = 0.5.
        func id(_ x: CGFloat, _ y: CGFloat) -> UInt8 { y < 0.2 ? 0 : (x < 0.5 ? 1 : 2) }
        let left = try XCTUnwrap(OtherPeople.assign(columns: 128, rows: 72, main: presenterFace, id: id))
        XCTAssertFalse(left[40 * 128 + 30])
        XCTAssertTrue(left[40 * 128 + 100])
        XCTAssertFalse(left[5 * 128 + 100])
        let right = try XCTUnwrap(OtherPeople.assign(columns: 128, rows: 72, main: guestFace, id: id))
        XCTAssertTrue(right[40 * 128 + 30])
        XCTAssertFalse(right[40 * 128 + 100])
    }

    func testNoOtherPersonWhenTheFaceIsOnNoLabelOrThereIsOneLabel() {
        XCTAssertNil(OtherPeople.assign(columns: 128, rows: 72, main: presenterFace) { _, _ in 0 })
        XCTAssertNil(OtherPeople.assign(columns: 128, rows: 72, main: presenterFace) { _, y in y < 0.2 ? 0 : 1 })
    }

    /// Regression: when a lone presenter covers their face with both hands for >1s and
    /// Vision's person mask fractures or turns translucent across the neck/chest, PresenterMatte
    /// must never punch a blocky 128x72 hole out of their own torso.
    func testCoveringFaceWithHandsNeverChopsOutPresentersChest() throws {
        func makeMask(neckAlpha: UInt8, chestAlpha: UInt8) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, columns, rows, kCVPixelFormatType_OneComponent8, nil, &buffer), kCVReturnSuccess)
            let pb = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pb, [])
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<rows {
                for x in 0..<columns {
                    var v: UInt8 = 0
                    // Hands/arms over head & upper chest (x 38..90, y 12..42)
                    if (12..<42).contains(y) && (38..<90).contains(x) { v = 255 }
                    // Neck seam that dips to translucent or zero when hands occlude face (y 42..46)
                    else if (42..<46).contains(y) && (44..<84).contains(x) { v = neckAlpha }
                    // Lower bare chest (y 46..72, x 42..86)
                    else if y >= 46 && (42..<86).contains(x) { v = chestAlpha }
                    pixels[y * stride + x] = v
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            return pb
        }

        let seated = try makeMask(neckAlpha: 255, chestAlpha: 255)
        let handsCoveringFace = try makeMask(neckAlpha: 0, chestAlpha: 180)
        let translucentSeam = try makeMask(neckAlpha: 90, chestAlpha: 110)

        var presenter = PresenterMatte()
        let centerFace = CGRect(x: 0.42, y: 0.22, width: 0.16, height: 0.26)
        // Establish seated presenter bounds over 10 frames.
        for frame in 1...10 {
            presenter.observe([centerFace], frame: frame)
            XCTAssertNil(presenter.selection(in: seated, camera: seated, frame: frame))
        }
        // Hold hands over face for 60 frames (2 full seconds, no face detected):
        // chest completely disconnected at neck (alpha=0) OR soft translucent seam (alpha=90).
        for frame in 11...40 {
            XCTAssertNil(presenter.selection(in: handsCoveringFace, camera: handsCoveringFace, frame: frame),
                         "frame \(frame) must keep presenter's chest inside seat footprint")
        }
        for frame in 41...70 {
            XCTAssertNil(presenter.selection(in: translucentSeam, camera: translucentSeam, frame: frame),
                         "frame \(frame) must keep translucent chest connected")
        }
    }

    /// Even with no second face detected (e.g. bystander walking behind with back turned),
    /// a separate silhouette outside the presenter's established seat is still removed.
    func testUnfacedBystanderOutsideSeatFootprintIsStillExcluded() throws {
        var buf1: CVPixelBuffer?, buf2: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, columns, rows, kCVPixelFormatType_OneComponent8, nil, &buf1), kCVReturnSuccess)
        XCTAssertEqual(CVPixelBufferCreate(nil, columns, rows, kCVPixelFormatType_OneComponent8, nil, &buf2), kCVReturnSuccess)
        let alone = try XCTUnwrap(buf1), withBystander = try XCTUnwrap(buf2)

        func fill(_ pb: CVPixelBuffer, includeBystander: Bool) throws {
            CVPixelBufferLockBaseAddress(pb, [])
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<rows {
                for x in 0..<columns {
                    let me = y >= 14 && (44..<84).contains(x)
                    let stranger = includeBystander && y >= 18 && (4..<24).contains(x)
                    pixels[y * stride + x] = (me || stranger) ? 255 : 0
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
        }
        try fill(alone, includeBystander: false)
        try fill(withBystander, includeBystander: true)

        var presenter = PresenterMatte()
        let centerFace = CGRect(x: 0.42, y: 0.22, width: 0.16, height: 0.26)
        for frame in 1...10 {
            presenter.observe([centerFace], frame: frame)
            XCTAssertNil(presenter.selection(in: alone, camera: alone, frame: frame))
        }
        XCTAssertNotNil(presenter.selection(in: withBystander, camera: withBystander, frame: 11),
                        "distant unfaced bystander outside seat footprint must still be excluded")
    }

    /// Airport scenario: a back-turned bystander (no face detected, only upper-body human rect)
    /// sits close enough that their jacket touches the presenter's right shoulder. They must be
    /// split off cleanly and must never trigger handSupport / HeldPieces on subsequent frames.
    func testBackTurnedBystanderTouchingShoulderIsSplitWithoutHandSupport() throws {
        var buf: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, columns, rows, kCVPixelFormatType_OneComponent8, nil, &buf), kCVReturnSuccess)
        let matte = try XCTUnwrap(buf)
        CVPixelBufferLockBaseAddress(matte, [])
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(matte)
        for y in 0..<rows {
            for x in 0..<columns {
                let me = (y >= 12 && (42..<78).contains(x)) || (y >= 46 && (28..<92).contains(x))
                let bystander = y >= 28 && (90..<124).contains(x) // touches presenter shoulder at x=90..91
                pixels[y * stride + x] = (me || bystander) ? 255 : 0
            }
        }
        CVPixelBufferUnlockBaseAddress(matte, [])

        var presenter = PresenterMatte()
        let mainFace = CGRect(x: 0.36, y: 0.24, width: 0.20, height: 0.30)
        let presenterHuman = CGRect(x: 0.22, y: 0.16, width: 0.52, height: 0.82)
        let rearHuman = CGRect(x: 0.70, y: 0.38, width: 0.24, height: 0.44)
        presenter.observe([mainFace], humans: [presenterHuman, rearHuman], frame: 1)
        let sel = try XCTUnwrap(presenter.selection(in: matte, camera: matte, frame: 1),
                                "back-turned bystander touching shoulder must be split out")
        XCTAssertNil(presenter.handSupport, "back-turned bystander must never trigger handSupport")
        // Verify the selection guide rejects the bystander's core (x ~ 108/128, y ~ 45/72 -> bottom-up y ~ 27/72)
        let ctx = CIContext()
        var px = [UInt8](repeating: 0, count: 4)
        let ext = sel.people.extent
        let bx = floor(ext.width * 0.84), by = floor(ext.height * 0.38)
        ctx.render(sel.people, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: bx, y: by, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        XCTAssertEqual(px[0], 0, "bystander torso pixels must be excluded by selection guide")
    }
}
