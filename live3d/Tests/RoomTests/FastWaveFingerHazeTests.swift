import CoreImage
import Metal
import XCTest
@testable import LiveSplat

final class FastWaveFingerHazeTests: XCTestCase {
    private func renderComposite(
        edge: SubjectEdge,
        room: CIImage,
        person: CIImage,
        mask: CIImage,
        frame: Int,
        useMetal: Bool,
        metalOutput: MetalRoomOutput? = nil,
        explicitHistory: CIImage? = nil,
        sensorFace: CGRect? = nil
    ) throws -> [Float] {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        let extent = room.extent
        let w = Int(extent.width), h = Int(extent.height)
        var result = try XCTUnwrap(edge.compose(
            room: room,
            person: person,
            native: mask,
            foreground: CIImage(color: .clear).cropped(to: extent),
            frame: frame,
            pose: .zero,
            cameraToMatte: .identity,
            hasOwnership: false,
            useMetal: useMetal,
            placement: CGAffineTransform(scaleX: extent.width / person.extent.width,
                                         y: extent.height / person.extent.height)
        ))
        if useMetal {
            let output = try XCTUnwrap(metalOutput ?? MetalRoomOutput(width: w, height: h))
            let buffer = try XCTUnwrap(BufPool(w, h, kCVPixelFormatType_32BGRA).make())
            let complete = expectation(description: "Metal boundary frame \(frame)")
            var inputs = try XCTUnwrap(edge.metalInputs)
            if let explicitHistory {
                var patched = BoundaryInputs(
                    placement: inputs.placement,
                    room: inputs.room,
                    person: inputs.person,
                    mask: inputs.mask,
                    foreground: inputs.foreground,
                    history: explicitHistory
                )
                patched.historyEmpty = false
                patched.seedScale = inputs.seedScale
                inputs = patched
            }
            inputs.sensorFace = sensorFace
            XCTAssertTrue(output.submit(inputs, into: buffer) { ok, _ in
                XCTAssertTrue(ok)
                complete.fulfill()
            })
            wait(for: [complete], timeout: 5)
            let display = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            result = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: display])
        }
        let context = CIContext(options: [.workingColorSpace: space])
        var pixels = [Float](repeating: 0, count: w * h * 4)
        context.render(result, toBitmap: &pixels, rowBytes: w * 16, bounds: extent,
                       format: .RGBAf, colorSpace: space)
        return pixels
    }

    private func makeImage(width w: Int, height h: Int, _ pixel: (Int, Int) -> SIMD4<Float>) throws -> CIImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        var pixels = [SIMD4<Float>]()
        pixels.reserveCapacity(w * h)
        for y in 0..<h {
            for x in 0..<w {
                pixels.append(pixel(x, y))
            }
        }
        return pixels.withUnsafeBytes {
            CIImage(bitmapData: Data($0), bytesPerRow: w * 16,
                    size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: space)
        }
    }

    private func rgb(_ pixels: [Float], width w: Int, x: Int, y: Int) -> SIMD3<Float> {
        let i = (y * w + x) * 4
        return SIMD3(pixels[i], pixels[i + 1], pixels[i + 2])
    }

    func testFaintStrandsRequireLocalContrastAndCurrentCoverage() throws {
        let w = 160, h = 96
        func gray(_ level: Float) -> SIMD4<Float> { SIMD4(SIMD3(repeating: level), 1) }
        let room = try makeImage(width: w, height: h) { _, _ in gray(0.5) }
        let mask = try makeImage(width: w, height: h) { x, y in
            if x < 40 { return gray(1) }
            if x == 100 || (abs(y - 48) <= 3 && [53, 66, 80].contains(x)) { return gray(0.12) }
            return gray(0)
        }
        let photo = try makeImage(width: w, height: h) { x, y in
            if x < 40 || x == 100 { return gray(0.05) }
            if abs(y - 48) <= 3 {
                if x == 53 || x == 125 { return gray(0.30) }
                if x == 66 { return gray(0.70) }
            }
            return gray(0.50)
        }
        let pixels = try renderComposite(edge: SubjectEdge(), room: room, person: photo,
                                         mask: mask, frame: 0, useMetal: true)
        func level(_ x: Int) -> Float { rgb(pixels, width: w, x: x, y: 48).x }
        XCTAssertLessThan(level(53), 0.47)
        XCTAssertGreaterThan(level(66), 0.53)
        XCTAssertEqual(level(80), 0.5, accuracy: 0.01)
        XCTAssertEqual(level(100), 0.5, accuracy: 0.01)
        XCTAssertEqual(level(125), 0.5, accuracy: 0.01)
    }

    func testPartialMatteCanAnchorACurlWithoutAnOpaqueCore() throws {
        let w = 2016, h = 1512
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        func gray(_ value: Float) -> SIMD4<Float> { SIMD4(SIMD3(repeating: value), 1) }
        // Several curved strands have weak coverage. Vision drops their
        // outermost tips. A nearby straight joint has the same contrast.
        func sample(_ x: Int, _ y: Int, matte: Bool) -> SIMD4<Float> {
            let dy = y - 400
            if abs(dy) <= 31 {
                let distance = 1020 - dy * dy / 24 - x
                if (0...34).contains(distance) && distance % 8 < 3 {
                    return gray(matte ? (x >= 1018 ? 0 : 0.13) : 0.16)
                }
                if x == 1027 { return gray(matte ? 0.13 : 0.16) }
            }
            return gray(matte ? 0 : 0.60)
        }
        let photo = try makeImage(width: w, height: h) { sample($0, $1, matte: false) }
        let mask = try makeImage(width: w, height: h) { sample($0, $1, matte: true) }
        let pixels = try renderComposite(
            edge: SubjectEdge(), room: CIImage(color: .white).cropped(to: extent),
            person: photo, mask: mask, frame: 0, useMetal: true,
            sensorFace: CGRect(x: 640, y: 820, width: 340, height: 340)
        )
        for y in 397...403 {
            XCTAssertLessThan(rgb(pixels, width: w, x: 1019, y: y).x, 0.55)
            XCTAssertEqual(rgb(pixels, width: w, x: 1023, y: y).x, 1, accuracy: 0.01)
            XCTAssertEqual(rgb(pixels, width: w, x: 1027, y: y).x, 1, accuracy: 0.01)
        }
    }

    func testHairReconstructionFollowsTheFaceAndRejectsStraightJoints() throws {
        let w = 2016, h = 1512
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        func gray(_ value: Float) -> SIMD4<Float> { SIMD4(SIMD3(repeating: value), 1) }
        // Repeat the same fine texture below the face. Only the upper copy
        // belongs to the hair. The last three pixels of the curl have no matte.
        func sample(_ x: Int, _ y: Int, mask: Bool) -> SIMD4<Float> {
            let dy = y % 600 - 400
            if x < 980 { return gray(mask ? 1 : 0.04) }
            if abs(dy) < 40 && x < 996 && (x - dy / 3) % 7 < 4 {
                return gray(mask ? 0.85 : 0.06)
            }
            if abs(dy) < 10 && x == 999 - dy * dy / 12 {
                return gray(mask ? (x > 996 ? 0 : 0.45) : 0.22)
            }
            if x == 1004 && abs(dy) < 16 { return gray(mask ? 0.6 : 0.02) }
            if x == 999 && dy > 12 { return gray(mask ? 0 : 0.43) }
            return gray(mask ? 0 : 0.60)
        }
        let photo = try makeImage(width: w, height: h) { sample($0, $1, mask: false) }
        let mask = try makeImage(width: w, height: h) { sample($0, $1, mask: true) }
        let room = CIImage(color: .white).cropped(to: extent)
        let renderer = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let edge = SubjectEdge()
        // Exercise consecutive Metal submissions with background recording disabled.
        func render(_ face: CGRect?, _ image: CIImage, _ matte: CIImage) throws -> [Float] {
            try renderComposite(edge: edge, room: room, person: image, mask: matte,
                                frame: 0, useMetal: true, metalOutput: renderer, sensorFace: face)
        }
        // CIImage bitmap rows run down from the top. Vision uses bottom-up sensor coordinates.
        let face = CGRect(x: 640, y: 820, width: 340, height: 340)
        let hair = try render(face, photo, mask)
        // The matte drops the whole curl for a frame, then the curl actually
        // moves away. Only the first change should preserve the tip.
        let dropped = try makeImage(width: w, height: h) { x, _ in gray(x < 980 ? 1 : 0) }
        let bare = try makeImage(width: w, height: h) { x, _ in gray(x < 980 ? 0.04 : 0.60) }
        let dropout = try render(face, photo, dropped)
        let moved = try render(face, bare, dropped)
        let baseline = try render(nil, photo, mask)
        XCTAssertEqual(rgb(dropout, width: w, x: 999, y: 400).x,
                       rgb(hair, width: w, x: 999, y: 400).x, accuracy: 0.09)
        XCTAssertEqual(rgb(moved, width: w, x: 999, y: 400).x, 1, accuracy: 0.01)
        XCTAssertLessThan(rgb(hair, width: w, x: 999, y: 400).x, 0.8)
        XCTAssertEqual(rgb(baseline, width: w, x: 999, y: 400).x, 1, accuracy: 0.01)
        XCTAssertEqual(rgb(hair, width: w, x: 1004, y: 400).x, 1, accuracy: 0.01)
        for y in 416...445 {
            XCTAssertEqual(rgb(hair, width: w, x: 999, y: y).x, 1, accuracy: 0.01)
        }
        let lower = (4 * w * 950)..<(4 * w * 1050)
        XCTAssertTrue(hair[lower].elementsEqual(baseline[lower]))

        // Move the curl two sensor pixels during a dropout. Then switch
        // rooms: the stored strand must transmit the new background.
        _ = try render(face, photo, mask)
        let shifted = try makeImage(width: w, height: h) { x, y in
            sample(x - 2, y, mask: false)
        }
        let translated = try render(face, shifted, dropped)
        XCTAssertEqual(rgb(translated, width: w, x: 1001, y: 400).x,
                       rgb(hair, width: w, x: 999, y: 400).x, accuracy: 0.12)
        XCTAssertEqual(rgb(translated, width: w, x: 999, y: 400).x, 1, accuracy: 0.01)
        let dark = try renderComposite(edge: edge, room: CIImage(color: .black).cropped(to: extent),
                                       person: shifted, mask: dropped, frame: 2, useMetal: true,
                                       metalOutput: renderer, sensorFace: face)
        XCTAssertLessThan(rgb(dark, width: w, x: 1001, y: 400).x, 0.06)
        XCTAssertEqual(rgb(dark, width: w, x: 999, y: 400).x, 0, accuracy: 0.01)

        // A patterned object just beyond a smooth silhouette is not a
        // curl. Its narrow dark stripes have no support inside the matte.
        let stripes = try makeImage(width: w, height: h) { x, y in
            if x < 980 { return gray(0.04) }
            let stripe = (x + y / 2) % 9 < 3
            return gray((984...1007).contains(x) && abs(y - 400) < 22 && stripe ? 0.08 : 0.60)
        }
        let clean = try render(face, stripes, dropped)
        for x in 984...1007 {
            XCTAssertEqual(rgb(clean, width: w, x: x, y: 400).x, 1, accuracy: 0.01)
        }

        // A slight exposure change during a matte dropout should not
        // erase a moving curl or leave pigment at its old position.
        _ = try render(nil, photo, mask)
        _ = try render(face, photo, mask)
        let brighter = try makeImage(width: w, height: h) { x, y in
            let original = sample(x - 2, y, mask: false)
            return gray(original.x * 1.17)
        }
        let adjusted = try render(face, brighter, dropped)
        XCTAssertEqual(rgb(adjusted, width: w, x: 1001, y: 400).x,
                       rgb(hair, width: w, x: 999, y: 400).x, accuracy: 0.12)
        XCTAssertEqual(rgb(adjusted, width: w, x: 999, y: 400).x, 1, accuracy: 0.01)
        let uncovered = try render(face, stripes, dropped)
        for x in 984...1007 {
            XCTAssertEqual(rgb(uncovered, width: w, x: x, y: 400).x, 1, accuracy: 0.01)
        }
    }

    func testDownsamplingRejectsAnOpaqueMatteFlashBesideTheHead() throws {
        let w = 288, h = 192
        func gray(_ value: Float) -> SIMD4<Float> { SIMD4(SIMD3(repeating: value), 1) }
        // The wall is visible through a gap between two locks.
        func gap(_ x: Int, _ y: Int) -> Bool { abs(x - 150) <= 6 && abs(y - 96) <= 7 }
        let camera = try makeImage(width: w, height: h) { x, y in gray(gap(x, y) ? 0.42 : 0.04) }
        let room = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 192, height: 128))
        let output = try XCTUnwrap(MetalRoomOutput(width: 192, height: 128, cameraSize: camera.extent.size))
        let edge = SubjectEdge()
        let face = CGRect(x: 64, y: 60, width: 80, height: 80)
        // Same 3:2 reduction as a 1080p camera feeding a 720p call.
        // The camera stays still while a small patch of wall goes opaque.
        func render(_ image: CIImage, radius: Int) throws -> Float {
            let mask = try makeImage(width: w, height: h) { x, y in
                let speck = radius > 0 && abs(x - 150) <= radius && abs(y - 96) <= radius
                return gray(gap(x, y) && !speck ? 0 : 1)
            }
            let pixels = try renderComposite(edge: edge, room: room, person: image, mask: mask,
                                             frame: 0, useMetal: true, metalOutput: output, sensorFace: face)
            XCTAssertLessThan(rgb(pixels, width: 192, x: 94, y: 64).x, 0.1)
            return rgb(pixels, width: 192, x: 100, y: 64).x
        }
        for radius in [0, 1, 0, 4, 0] {
            XCTAssertGreaterThan(try render(camera, radius: radius), 0.85)
        }
        // Repeated evidence must close the gap, even at the same brightness.
        XCTAssertGreaterThan(try render(camera, radius: 5), 0.85)
        XCTAssertLessThan(try render(camera, radius: 5), 0.55)
        // The center keeps the wall color while a lock moves around
        // it. Waiting for the next frame would flash on a repeated frame.
        _ = try render(camera, radius: 0)
        let moving = try makeImage(width: w, height: h) { x, _ in
            gray(abs(x - 150) <= 1 ? 0.42 : 0.04)
        }
        let first = try render(moving, radius: 5)
        XCTAssertLessThan(first, 0.60)
        XCTAssertEqual(try render(moving, radius: 5), first, accuracy: 0.05)
        // A real strand crossing the gap changes the camera immediately.
        _ = try render(camera, radius: 0)
        let filled = try makeImage(width: w, height: h) { _, _ in gray(0.04) }
        XCTAssertLessThan(try render(filled, radius: 5), 0.10)
    }

    func testIsolatedDiagonalBesideTheTempleCannotSeedAHairPatch() throws {
        let w = 2016, h = 1512
        let face = CGRect(x: 640, y: 820, width: 340, height: 340)
        let room = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        // The silhouette grazes a dark window frame. A small amount of
        // matte on the frame must not restore its full optical contrast.
        func sample(_ x: Int, _ y: Int, matte: Bool) -> SIMD4<Float> {
            let level: Float
            if x < 980 {
                level = matte ? 1 : 0.04
            } else if abs(x + y - 1380) <= 2 {
                level = matte ? 0.08 : 0.14
            } else {
                level = matte ? 0 : 0.60
            }
            return SIMD4(SIMD3(repeating: level), 1)
        }
        let photo = try makeImage(width: w, height: h) { sample($0, $1, matte: false) }
        let mask = try makeImage(width: w, height: h) { sample($0, $1, matte: true) }
        let pixels = try renderComposite(edge: SubjectEdge(), room: room, person: photo,
                                         mask: mask, frame: 0, useMetal: true, sensorFace: face)
        for x in 1004...1012 {
            XCTAssertGreaterThan(rgb(pixels, width: w, x: x, y: 1380 - x).x, 0.9)
        }
        XCTAssertLessThan(rgb(pixels, width: w, x: 975, y: 405).x, 0.1)
    }

    func testHairHistoryReleasesAnUnsupportedWallFeature() throws {
        let w = 2016, h = 1512
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let room = CIImage(color: .white).cropped(to: extent)
        let face = CGRect(x: 640, y: 820, width: 340, height: 340)
        func gray(_ value: Float) -> SIMD4<Float> { SIMD4(SIMD3(repeating: value), 1) }
        // A narrow dark object is initially covered by the silhouette.
        // Once exposed, only a thin, high-confidence spur connects it to the head.
        let camera = try makeImage(width: w, height: h) { x, y in
            let object = (1015...1021).contains(x) && (370...430).contains(y)
            return gray(x < 980 || object ? 0.04 : 0.6)
        }
        let covered = try makeImage(width: w, height: h) { x, _ in gray(x < 1030 ? 1 : 0) }
        let spur = try makeImage(width: w, height: h) { x, y in
            let object = (1015...1021).contains(x) && (370...430).contains(y)
            let bridge = x <= 1021 && (398...402).contains(y)
            return gray(x < 980 || object || bridge ? 1 : 0)
        }
        let output = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let edge = SubjectEdge()
        // Disable wall recording to isolate the history advanced by each Metal submission.
        func render(_ mask: CIImage) throws -> [Float] {
            try renderComposite(edge: edge, room: room, person: camera, mask: mask,
                                frame: 0, useMetal: true, metalOutput: output, sensorFace: face)
        }
        let first = try render(covered)
        XCTAssertLessThan(rgb(first, width: w, x: 1018, y: 400).x, 0.1)
        _ = try render(spur)
        let released = try render(spur)
        XCTAssertGreaterThan(rgb(released, width: w, x: 1018, y: 400).x, 0.8)
        XCTAssertLessThan(rgb(released, width: w, x: 975, y: 400).x, 0.1)
    }

    func testLooseStrandsOverAPlainWallFadeOutInsteadOfBeingCut() throws {
        let w = 2016, h = 1512
        let wall: Float = 0.5, hair: Float = 0.04
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let face = CGRect(x: 640, y: 820, width: 340, height: 340)
        func gray(_ value: Float) -> SIMD4<Float> { SIMD4(SIMD3(repeating: value), 1) }
        // Fine strands leave the outline at x = 980 and thin out over 50 pixels.
        // The matte around them is wide and faint, so most of its pixels are wall.
        func reach(_ x: Int) -> Float { min(max(1 - Float(x - 980) / 50, 0), 1) }
        func strand(_ x: Int, _ y: Int) -> Float {
            let phase = Float(y) - 0.5 * Float(x - 980) - 3 * sin(Float(x) * 0.12)
            let distance = abs(phase - 14 * (phase / 14).rounded())
            return min(max(1.6 - distance, 0), 1) * reach(x)
        }
        let camera = try makeImage(width: w, height: h) { x, y in
            let a = x < 980 ? 1 : 0.75 * strand(x, y)
            return gray(hair * a + wall * (1 - a))
        }
        let mask = try makeImage(width: w, height: h) { x, y in
            x < 980 ? gray(1) : gray(reach(x) * reach(x) * (0.35 + 0.4 * strand(x, y)))
        }
        let recorded = try makeImage(width: w, height: h) { _, _ in gray(wall) }
        let room = CIImage(color: .white).cropped(to: extent)
        let output = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let edge = SubjectEdge()
        var pixels = [Float]()
        for _ in 0..<4 {
            pixels = try renderComposite(edge: edge, room: room, person: camera, mask: mask, frame: 0,
                                         useMetal: true, metalOutput: output, explicitHistory: recorded, sensorFace: face)
        }
        // Walk from the outline to the tips, keeping the darkest pixel of one strand.
        let strandDarkness = stride(from: 984, to: 1030, by: 2).map { x in
            (430..<444).map { 1 - rgb(pixels, width: w, x: x, y: $0).x.squareRoot() }.max() ?? 0
        }
        let sharpestDrop = zip(strandDarkness, strandDarkness.dropFirst()).map { $0 - $1 }.max() ?? 0
        XCTAssertGreaterThan(strandDarkness[0], 0.3)
        XCTAssertLessThan(strandDarkness.last ?? 1, 0.02)
        XCTAssertLessThan(sharpestDrop, 0.12, "A strand ends in a hard cut: \(strandDarkness)")
    }

    func testMetalKeepsFlatFingerEdgesWithinCameraAndRoomExposure() throws {
        let width = 2016, height = 1512
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        func flat(_ level: CGFloat) -> CIImage {
            CIImage(color: CIColor(red: level, green: level, blue: level)).cropped(to: extent)
        }
        var alpha = [UInt8](repeating: 0, count: width * height)
        for finger in 0..<5 {
            let left = 1100 + 62 * finger
            let tip = 746 + 5 * finger
            for y in 599...tip {
                for x in left...left+37 {
                    alpha[y * width + x] = x == left || x == left+37 || y == tip ? 128 : 255
                }
            }
        }
        let mask = CIImage(bitmapData: Data(alpha), bytesPerRow: width, size: extent.size, format: .L8, colorSpace: nil)
        let pixels = try renderComposite(edge: SubjectEdge(), room: flat(0.28), person: flat(0.18),
                                         mask: mask, frame: 0, useMetal: true,
                                         sensorFace: CGRect(x: 1000, y: 570, width: 380, height: 380))
        // Allow one sRGB output code of quantization in the linear readback.
        let background = rgb(pixels, width: width, x: 20, y: 20).x
        var fringe = 0
        for i in alpha.indices where alpha[i] == 128 && pixels[4 * i] > background + 0.005 {
            fringe += 1
        }
        XCTAssertEqual(fringe, 0)
    }

    // Reproduces fast-wave wide semi-alpha finger haze WITHOUT prior background history.
    // A wide 80px semi-transparent matte (a = 0.65) spans the gap between two waving fingers,
    // causing tight sigma=4.5 seeds to decay to zero so raw old backdrop leaks into the room.
    func testWideSemiAlphaFastWaveGapSuppressesBackdropBleedWithoutHistory() throws {
        let w = 256, h = 192
        let oldWall = SIMD3<Float>(0.22, 0.48, 0.30) // Pastel green source backdrop (linear)
        let roomSky = SIMD3<Float>(0.72, 0.74, 0.72) // Bright room window (linear)
        let skin = SIMD3<Float>(0.42, 0.22, 0.16)    // Warm skin tone (linear)

        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(roomSky, 1) }

        // Palm at bottom (y in 0..<48), two solid finger cores at x in 56..<70 and x in 186..<200,
        // and a wide 116px semi-transparent wave fan (a = 0.65) spanning x in 70..<186, y in 48..<152.
        // Inside the fan: x in 72..<90 is a 25% motion-blurred skin streak; x in 96..<178 is pure oldWall.
        let mask = try makeImage(width: w, height: h) { x, y in
            let a: Float
            if y < 48 && x >= 44 && x < 212 {
                a = 1.0
            } else if y >= 48 && y < 152 {
                if (x >= 56 && x < 70) || (x >= 186 && x < 200) {
                    a = 1.0
                } else if x >= 70 && x < 186 {
                    a = 0.65
                } else {
                    a = 0.0
                }
            } else {
                a = 0.0
            }
            return SIMD4(a, a, a, 1)
        }

        let person = try makeImage(width: w, height: h) { x, y in
            let c: SIMD3<Float>
            if y < 48 && x >= 44 && x < 212 {
                c = skin
            } else if y >= 48 && y < 152 && ((x >= 56 && x < 70) || (x >= 186 && x < 200)) {
                c = skin
            } else if y >= 48 && y < 152 && x >= 72 && x < 92 {
                c = 0.25 * skin + 0.75 * oldWall
            } else {
                c = oldWall
            }
            return SIMD4(c, 1)
        }

        let backends: [Bool] = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]
        for useMetal in backends {
            let edge = SubjectEdge()
            let out = try renderComposite(edge: edge, room: room, person: person,
                                          mask: mask, frame: 0, useMetal: useMetal)

            // 1. Center gap (pure oldWall under a=0.65): old-backdrop green bleed must be >= 95% gone.
            var gapTotal = 0
            var gapBleed = 0
            for y in 72..<132 {
                for x in 108..<164 {
                    gapTotal += 1
                    let c = rgb(out, width: w, x: x, y: y)
                    let greenExcess = c.y - max(c.x, c.z)
                    let roomDiff = max(abs(c.x - roomSky.x), max(abs(c.y - roomSky.y), abs(c.z - roomSky.z)))
                    if greenExcess > 0.025 || roomDiff > 0.05 {
                        gapBleed += 1
                    }
                }
            }
            let bleedRatio = Float(gapBleed) / Float(max(gapTotal, 1))
            XCTAssertLessThan(bleedRatio, 0.05,
                              "useMetal=\(useMetal): expected <5% backdrop bleed in wide fast-wave gap, got \(gapBleed)/\(gapTotal)")

            // 2. Solid finger cores must stay 100% intact (0 fingers lost).
            var coreLost = 0
            for y in 72..<132 {
                for x in [62, 63, 64, 192, 193, 194] {
                    let c = rgb(out, width: w, x: x, y: y)
                    let err = max(abs(c.x - skin.x), max(abs(c.y - skin.y), abs(c.z - skin.z)))
                    if err > 0.03 {
                        coreLost += 1
                    }
                }
            }
            XCTAssertEqual(coreLost, 0, "useMetal=\(useMetal): solid finger cores must not lose any pixels")
        }
    }

    func testProfileKeepsAttachedFrameButNotGlassOrWallSeam() throws {
        let w = 256, h = 192
        let face = CGRect(x: 64, y: 32, width: 128, height: 128)
        func gray(_ v: Float) -> SIMD4<Float> { SIMD4(v, v, v, 1) }
        let room = try makeImage(width: w, height: h) { _, _ in gray(0.8) }
        let history = try makeImage(width: w, height: h) { _, y in
            gray((87...89).contains(y) ? 0.035 : 0.42)
        }
        let camera = try makeImage(width: w, height: h) { x, y in
            let frame = (104...106).contains(y) && (42...214).contains(x)
            let seam = (87...89).contains(y)
            let detached = (96...98).contains(y) && (199...220).contains(x)
            if frame || seam || detached { return gray(0.035) }
            return gray((64..<192).contains(x) ? 0.24 : 0.42)
        }
        let mask = try makeImage(width: w, height: h) { x, _ in
            gray((64..<192).contains(x) ? 1 : 0.10)
        }
        let out = try renderComposite(edge: SubjectEdge(), room: room, person: camera, mask: mask,
                                      frame: 0, useMetal: true, explicitHistory: history, sensorFace: face)
        for x in [51, 205] {
            XCTAssertLessThan(rgb(out, width: w, x: x, y: 105).x, 0.2)
            for y in [88, 93, 97, 110] {
                XCTAssertGreaterThan(rgb(out, width: w, x: x, y: y).x, 0.70)
            }
        }
    }

    func testWarmHighlightInsideFingerIsNotAnEmptyGap() throws {
        let w = 160, h = 128
        let wall = SIMD4<Float>(0.68, 0.47, 0.28, 1)
        let highlight = SIMD4<Float>(0.81, 0.47, 0.31, 1)
        let history = try makeImage(width: w, height: h) { _, _ in wall }
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.03, 0.03, 0.03, 1) }
        // Identical uncertain coverage on a bright fingertip and on the
        // photographed wall between fingers. Only the former changed colour.
        let mask = try makeImage(width: w, height: h) { x, y in
            let a: Float = (20..<140).contains(x) && (16..<112).contains(y) ? 0.79 : 0
            return SIMD4(a, a, a, 1)
        }
        let camera = try makeImage(width: w, height: h) { x, y in
            (32..<70).contains(x) && (24..<104).contains(y) ? highlight : wall
        }
        let out = try renderComposite(edge: SubjectEdge(), room: room, person: camera, mask: mask,
                                      frame: 0, useMetal: true, explicitHistory: history)
        XCTAssertGreaterThan(rgb(out, width: w, x: 50, y: 64).x, 0.49)
        XCTAssertEqual(rgb(out, width: w, x: 100, y: 64).x, 0.03, accuracy: 0.01)
    }

    func testColouredWallUnderExposureChangeKeepsDifferentColouredSleeve() throws {
        let w = 160, h = 128
        let cloth = SIMD4<Float>(0.81, 0.09, 0.16, 1)
        let history = try makeImage(width: w, height: h) { _, _ in
            SIMD4(cloth.x * 0.89, cloth.y * 0.89, cloth.z * 0.89, 1)
        }
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.03, 0.03, 0.03, 1) }
        let camera = try makeImage(width: w, height: h) { x, _ in
            x < 80 ? SIMD4(0.09, 0.16, 0.81, 1) : cloth
        }
        let mask = try makeImage(width: w, height: h) { _, _ in SIMD4(0.8, 0.8, 0.8, 1) }
        let out = try renderComposite(edge: SubjectEdge(), room: room, person: camera, mask: mask,
                                      frame: 0, useMetal: true, explicitHistory: history)
        XCTAssertGreaterThan(rgb(out, width: w, x: 40, y: 64).z, 0.45)
        XCTAssertEqual(rgb(out, width: w, x: 120, y: 64).x, 0.03, accuracy: 0.01)
    }

    func testOpaqueEdgeRequiresMatchingNeighboursToRejectRecordedCloth() throws {
        let w = 160, h = 128
        let cloth = SIMD4<Float>(0.81, 0.09, 0.16, 1)
        let history = try makeImage(width: w, height: h) { _, _ in cloth }
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.03, 0.03, 0.03, 1) }
        let camera = try makeImage(width: w, height: h) { x, y in
            // An isolated matching dot on a different sleeve must stay opaque.
            if x == 40 && y == 64 { return cloth }
            return x < 80 ? SIMD4(0.09, 0.16, 0.81, 1) : cloth
        }
        let mask = try makeImage(width: w, height: h) { x, _ in
            let a: Float = (24..<136).contains(x) ? 1 : 0
            return SIMD4(a, a, a, 1)
        }
        let pixels = try renderComposite(edge: SubjectEdge(), room: room, person: camera, mask: mask,
                                         frame: 0, useMetal: true, explicitHistory: history)
        XCTAssertGreaterThan(rgb(pixels, width: w, x: 40, y: 64).x, 0.7)
        XCTAssertGreaterThan(rgb(pixels, width: w, x: 44, y: 64).z, 0.7)
        XCTAssertEqual(rgb(pixels, width: w, x: 120, y: 64).x, 0.03, accuracy: 0.01)
    }

    func testShiftedWallCannotSeedHandRecoveryUntilObservedAgain() throws {
        let edge = SubjectEdge()
        let wall = try makeImage(width: 160, height: 90) { _, _ in SIMD4(0.1, 0.1, 0.1, 1) }
        let clear = CIImage(color: .clear).cropped(to: wall.extent)
        let tilted = CGPoint(x: 2, y: 0)
        func compose(_ frame: Int, pose: CGPoint) throws {
            _ = try XCTUnwrap(edge.compose(room: wall, person: wall, native: clear, foreground: clear,
                frame: frame, pose: pose, cameraToMatte: .identity, hasOwnership: false,
                useMetal: true, cameraHalf: 45))
        }
        func reference(_ frame: Int) -> CIImage? {
            edge.referenceForHold(pose: tilted, cameraToMatte: .identity, frame: frame)
        }
        try compose(1, pose: .zero)
        try XCTUnwrap(edge.metalInputs?.record).completed(wall)
        try compose(2, pose: tilted)
        XCTAssertNil(reference(3))
        try compose(4, pose: tilted)
        try XCTUnwrap(edge.metalInputs?.record).completed(wall)
        XCTAssertNil(reference(5))
        try compose(7, pose: tilted)
        try XCTUnwrap(edge.metalInputs?.record).completed(wall)
        XCTAssertTrue(reference(8) === wall)
    }

    func testSmallPitchMovesOnlyVerifiedWallAndLensChangesDiscardIt() throws {
        let edge = SubjectEdge()
        let w = 160, h = 128
        let image = try makeImage(width: w, height: h) { _, _ in SIMD4(0.1, 0.2, 0.3, 1) }
        let clear = CIImage(color: .clear).cropped(to: image.extent)
        func inputs(_ frame: Int, pitch: CGFloat, halfAngle: CGFloat) throws -> BoundaryInputs {
            _ = try XCTUnwrap(edge.compose(room: image, person: image, native: clear,
                foreground: clear, frame: frame, pose: CGPoint(x: pitch, y: 0),
                cameraToMatte: .identity, hasOwnership: false, useMetal: true, cameraHalf: halfAngle))
            return try XCTUnwrap(edge.metalInputs)
        }
        let first = try inputs(1, pitch: 0, halfAngle: 45)
        XCTAssertTrue(first.historyEmpty)
        let record = try XCTUnwrap(first.record)
        record.completed(image)
        let ctx = CIContext()
        func column(_ input: BoundaryInputs) -> [UInt8] {
            XCTAssertFalse(input.historyEmpty)
            XCTAssertEqual(input.history.extent, image.extent)
            var alpha = [UInt8](repeating: 0, count: h)
            ctx.render(input.history, toBitmap: &alpha, rowBytes: 1,
                       bounds: CGRect(x: 80, y: 0, width: 1, height: h), format: .A8, colorSpace: nil)
            return alpha
        }
        // Two degrees at f = 80 pixels reveal three unknown rows. Bitmap rows start at the top.
        let kept = [UInt8](repeating: 255, count: h - 3)
        XCTAssertEqual(column(try inputs(2, pitch: 2, halfAngle: 45)), [0, 0, 0] + kept)
        XCTAssertEqual(column(try inputs(3, pitch: -2, halfAngle: 45)), kept + [0, 0, 0])
        record.completed(image) // stale GPU callback
        XCTAssertTrue(try inputs(4, pitch: -4.5, halfAngle: 45).historyEmpty)
        let fresh = try inputs(7, pitch: -4.5, halfAngle: 45)
        try XCTUnwrap(fresh.record).completed(image)
        XCTAssertFalse(try inputs(8, pitch: -4.5, halfAngle: 45).historyEmpty)
        XCTAssertTrue(try inputs(9, pitch: -4.5, halfAngle: 30).historyEmpty)
    }

    func testDarkJacketCoversSimilarShelfButStationaryShelfStaysHidden() throws {
        let w = 160, h = 128
        let shelf = SIMD4<Float>(0.01, 0.01, 0.01, 1)
        let jacket = SIMD4<Float>(0.0064, 0.0144, 0.01, 1)
        let history = try makeImage(width: w, height: h) { _, _ in shelf }
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        let camera = try makeImage(width: w, height: h) { x, _ in
            x < 80 ? jacket : shelf
        }
        let mask = try makeImage(width: w, height: h) { x, _ in
            let a: Float = (20..<140).contains(x) ? 0.98 : 0
            return SIMD4(a, a, a, 1)
        }
        let out = try renderComposite(edge: SubjectEdge(), room: room, person: camera, mask: mask,
                                      frame: 0, useMetal: true, explicitHistory: history)
        // A 98% confident mask inside opaque fabric must not transmit 2% of
        // the bright replacement wall. Inspect all channels in linear light.
        let fabric = rgb(out, width: w, x: 50, y: 64)
        XCTAssertEqual(fabric.x, jacket.x, accuracy: 0.002)
        XCTAssertEqual(fabric.y, jacket.y, accuracy: 0.002)
        XCTAssertEqual(fabric.z, jacket.z, accuracy: 0.002)
        XCTAssertEqual(rgb(out, width: w, x: 110, y: 64).x, 0.5, accuracy: 0.01)
    }

    func testFaintGlassesRimDoesNotFlashAtContrastThreshold() throws {
        let w = 256, h = 192
        let face = CGRect(x: 64, y: 32, width: 128, height: 128)
        func gray(_ v: Float) -> SIMD4<Float> { SIMD4(v, v, v, 1) }
        let room = try makeImage(width: w, height: h) { _, _ in gray(0.8) }
        let wall = try makeImage(width: w, height: h) { _, _ in gray(0.42) }
        let mask = try makeImage(width: w, height: h) { x, _ in
            gray((64..<192).contains(x) ? 1 : 0.58)
        }
        // Hold the attachment fixed while a reflection changes the contrast at the tip.
        func tip(_ contrast: Float) throws -> Float {
            let light = sqrt(Float(0.42)) - contrast
            let camera = try makeImage(width: w, height: h) { x, y in
                if (104...106).contains(y) && (150...205).contains(x) {
                    return gray(x == 205 ? light * light : 0.035)
                }
                return gray((64..<192).contains(x) ? 0.24 : 0.42)
            }
            let out = try renderComposite(edge: SubjectEdge(), room: room, person: camera, mask: mask,
                                          frame: 0, useMetal: true, explicitHistory: wall, sensorFace: face)
            return rgb(out, width: w, x: 205, y: 105).x
        }
        XCTAssertEqual(try tip(0.098), try tip(0.102), accuracy: 0.03)
    }

    func testRecordedRoomTextureAddsZeroPixelsBetweenMovingFingers() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal required") }
        let w = 256, h = 192
        func wall(_ x: Int, _ y: Int) -> SIMD4<Float> {
            (x + y) % 15 < 5 ? SIMD4(0.07, 0.03, 0.02, 1) : SIMD4(0.83, 0.78, 0.74, 1)
        }
        func finger(_ x: Int, _ y: Int) -> Bool {
            (44..<184).contains(x) && y < 140 && (y < 48 || (x - 44) % 36 < 16)
        }
        let clear = try makeImage(width: w, height: h, wall)
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.25, 0.25, 0.25, 1) }
        let camera = try makeImage(width: w, height: h) { x, y in
            finger(x, y) ? SIMD4(0.58, 0.28, 0.17, 1) : wall(x, y)
        }
        let matte = try makeImage(width: w, height: h) { x, y in
            let alpha: Float = finger(x, y) ? 1 : (y < 155 ? 0.82 : 0)
            return SIMD4(alpha, alpha, alpha, 1)
        }
        let out = try renderComposite(edge: SubjectEdge(), room: room, person: camera, mask: matte,
                                      frame: 0, useMetal: true, explicitHistory: clear)
        var bleed = 0
        for y in 52..<150 {
            for x in 44..<184 where !finger(x, y) {
                let c = rgb(out, width: w, x: x, y: y)
                if max(abs(c.x - 0.25), abs(c.y - 0.25), abs(c.z - 0.25)) > 0.02 { bleed += 1 }
            }
        }
        XCTAssertEqual(bleed, 0)
    }


    // Reproduces fast-wave haze WITH recorded empty background history (both green studio
    // and neutral grey kitchen wall). Verifies empty gaps drop to room cleanly and 25%
    // motion-blurred finger streaks keep clean skin tone without green/grey wall bleed.
    func testFastWaveWithRecordedHistoryRemovesGapHazeAndPreservesBlurredFingers() throws {
        let w = 256, h = 192
        let roomSky = SIMD3<Float>(0.72, 0.77, 0.76)
        let skin = SIMD3<Float>(0.42, 0.22, 0.16)
        let backdrops: [(String, SIMD3<Float>)] = [
            ("green_studio", SIMD3<Float>(0.22, 0.48, 0.30)),
            ("bright_green", SIMD3<Float>(0.22, 0.68, 0.30)),
            ("kitchen_wall", SIMD3<Float>(0.36, 0.35, 0.36)),
        ]
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(roomSky, 1) }
        let emptyMask = try makeImage(width: w, height: h) { _, y in
            let a: Float = y < 24 ? 1.0 : 0.0
            return SIMD4(a, a, a, 1)
        }

        let waveMask = try makeImage(width: w, height: h) { x, y in
            let a: Float
            if y < 48 && x >= 44 && x < 212 {
                a = 1.0
            } else if y >= 48 && y < 152 {
                if (x >= 56 && x < 70) || (x >= 186 && x < 200) {
                    a = 1.0
                } else if x >= 70 && x < 186 {
                    a = 0.78
                } else {
                    a = 0.0
                }
            } else {
                a = 0.0
            }
            return SIMD4(a, a, a, 1)
        }

        let backends: [Bool] = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]
        for (label, oldWall) in backdrops {
            let emptyPerson = try makeImage(width: w, height: h) { _, y in
                SIMD4(y < 24 ? skin : oldWall, 1)
            }
            let wavePerson = try makeImage(width: w, height: h) { x, y in
                let c: SIMD3<Float>
                if y < 48 && x >= 44 && x < 212 {
                    c = skin
                } else if y >= 48 && y < 152 && ((x >= 56 && x < 70) || (x >= 186 && x < 200)) {
                    c = skin
                } else if y >= 48 && y < 152 && x >= 76 && x < 96 {
                    c = 0.25 * skin + 0.75 * oldWall
                } else {
                    c = oldWall
                }
                return SIMD4(c, 1)
            }

            let recordedHistory = try makeImage(width: w, height: h) { _, y in
                y < 32 ? SIMD4<Float>(0, 0, 0, 0) : SIMD4<Float>(oldWall, 1.0)
            }

            for useMetal in backends {
                let edge = SubjectEdge()
                let out: [Float]
                if useMetal {
                    let metalOut = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
                    out = try renderComposite(edge: edge, room: room, person: wavePerson,
                                              mask: waveMask, frame: 0, useMetal: true,
                                              metalOutput: metalOut, explicitHistory: recordedHistory)
                } else {
                    // Record verified empty background (history.a == 1.0) across two %3==1 frames.
                    _ = try renderComposite(edge: edge, room: room, person: emptyPerson,
                                            mask: emptyMask, frame: 1, useMetal: false)
                    _ = try renderComposite(edge: edge, room: room, person: emptyPerson,
                                            mask: emptyMask, frame: 4, useMetal: false)
                    out = try renderComposite(edge: edge, room: room, person: wavePerson,
                                              mask: waveMask, frame: 5, useMetal: false)
                }

                // 1. Empty gap under inflated a=0.78 must match roomSky cleanly.
                var gapBleed = 0
                var gapTotal = 0
                for y in 72..<132 {
                    for x in 112..<168 {
                        gapTotal += 1
                        let c = rgb(out, width: w, x: x, y: y)
                        let err = max(abs(c.x - roomSky.x), max(abs(c.y - roomSky.y), abs(c.z - roomSky.z)))
                        if err > 0.04 {
                            gapBleed += 1
                        }
                    }
                }
                XCTAssertLessThan(Float(gapBleed) / Float(max(gapTotal, 1)), 0.05,
                                  "\(label) useMetal=\(useMetal): empty gap bleed \(gapBleed)/\(gapTotal)")

                // 2. 25% motion-blurred finger streak must remain visible without green excess.
                var streakSamples = 0
                var streakVisible = 0
                var streakGreen = 0
                for y in 76..<128 {
                    for x in 80..<92 {
                        streakSamples += 1
                        let c = rgb(out, width: w, x: x, y: y)
                        if c.y - max(c.x, c.z) > 0.025 {
                            streakGreen += 1
                        }
                        // Blurred skin (luma ~0.27) over bright sky (luma ~0.76) must visibly darken the sky.
                        let luma = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
                        if luma < 0.72 {
                            streakVisible += 1
                        }
                    }
                }
                XCTAssertEqual(streakGreen, 0, "\(label) useMetal=\(useMetal): blurred finger streak leaked green")
                XCTAssertGreaterThan(Float(streakVisible) / Float(max(streakSamples, 1)), 0.90,
                                     "\(label) useMetal=\(useMetal): blurred finger streak was erased")

                // 3. Solid finger cores remain 100% intact.
                for y in 76..<128 {
                    for x in [62, 63, 192, 193] {
                        let c = rgb(out, width: w, x: x, y: y)
                        let err = max(abs(c.x - skin.x), max(abs(c.y - skin.y), abs(c.z - skin.z)))
                        XCTAssertLessThanOrEqual(err, 0.03,
                                                 "\(label) useMetal=\(useMetal): core finger degraded at (\(x),\(y))")
                    }
                }
            }
        }
    }

    // Verifies slow-motion sharp spread fingers preserve clean edges and Metal/CI parity.
    func testSlowSharpSpreadFingersPreserveEdgesAndParity() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let w = 192, h = 160
        let oldWall = SIMD3<Float>(0.62, 0.62, 0.63)
        let roomSky = SIMD3<Float>(0.30, 0.34, 0.40)
        let skin = SIMD3<Float>(0.44, 0.24, 0.18)

        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(roomSky, 1) }

        // Three spread sharp fingers with 3px antialiased silhouettes (no wide semi-alpha haze).
        let fingerCenters = [48, 96, 144]
        func fingerAlpha(_ x: Int, _ y: Int) -> Float {
            if y < 36 && x >= 28 && x < 164 { return 1.0 }
            if y >= 136 { return 0.0 }
            var best: Float = 0.0
            for cx in fingerCenters {
                let dx = abs(Float(x) - Float(cx))
                let a = min(1.0, max(0.0, (9.5 - dx) / 3.0))
                best = max(best, a)
            }
            return best
        }

        let mask = try makeImage(width: w, height: h) { x, y in
            let a = fingerAlpha(x, y)
            return SIMD4(a, a, a, 1)
        }
        let person = try makeImage(width: w, height: h) { x, y in
            let a = fingerAlpha(x, y)
            return SIMD4(a * skin + (1.0 - a) * oldWall, 1)
        }

        let ref = try renderComposite(edge: SubjectEdge(), room: room, person: person,
                                      mask: mask, frame: 0, useMetal: false)
        let mtl = try renderComposite(edge: SubjectEdge(), room: room, person: person,
                                      mask: mask, frame: 0, useMetal: true)

        var maxParityDiff: Float = 0
        for y in 44..<124 {
            for x in 20..<172 {
                let a = rgb(ref, width: w, x: x, y: y)
                let b = rgb(mtl, width: w, x: x, y: y)
                let d = max(abs(a.x - b.x), max(abs(a.y - b.y), abs(a.z - b.z)))
                maxParityDiff = max(maxParityDiff, d)
            }
            // Every finger center remains pure skin; gaps between fingers remain pure room.
            for cx in fingerCenters {
                let c = rgb(mtl, width: w, x: cx, y: y)
                XCTAssertEqual(c.x, skin.x, accuracy: 0.02)
                XCTAssertEqual(c.y, skin.y, accuracy: 0.02)
                XCTAssertEqual(c.z, skin.z, accuracy: 0.02)
            }
            for gx in [72, 120] {
                let g = rgb(mtl, width: w, x: gx, y: y)
                XCTAssertEqual(g.x, roomSky.x, accuracy: 0.02)
                XCTAssertEqual(g.y, roomSky.y, accuracy: 0.02)
                XCTAssertEqual(g.z, roomSky.z, accuracy: 0.02)
            }
        }
        XCTAssertLessThan(maxParityDiff, 0.025, "Metal and CI reference diverged on sharp spread fingers")
    }

    // Verifies shadowed colored backdrop (e.g. hand shadow on green screen) is suppressed without
    // over-subtracting solid skin fingertips or erasing dark foreground over a neutral grey wall.
    func testShadowedColoredBackdropAndSolidFingertipPreservation() throws {
        let w = 256, h = 192
        let roomSky = SIMD3<Float>(0.74, 0.76, 0.74)
        let greenBg = SIMD3<Float>(0.28, 0.58, 0.40)
        let shadowedGreen = greenBg * 0.68
        let skin = SIMD3<Float>(0.36, 0.20, 0.14)
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(roomSky, 1) }

        // Wide semi-alpha band (a = 0.72) containing a solid skin fingertip (x in 80..<104) and a
        // shadowed green screen zone (x in 128..<168), with recorded greenBg history.
        let mask = try makeImage(width: w, height: h) { x, y in
            let a: Float
            if y < 40 && x >= 40 && x < 216 {
                a = 1.0
            } else if y >= 40 && y < 152 && x >= 60 && x < 196 {
                a = 0.72
            } else {
                a = 0.0
            }
            return SIMD4(a, a, a, 1)
        }
        let person = try makeImage(width: w, height: h) { x, y in
            let c: SIMD3<Float>
            if y < 40 && x >= 40 && x < 216 {
                c = skin
            } else if y >= 40 && y < 152 && x >= 80 && x < 104 {
                c = skin
            } else if y >= 40 && y < 152 && x >= 128 && x < 168 {
                c = shadowedGreen
            } else {
                c = greenBg
            }
            return SIMD4(c, 1)
        }
        let history = try makeImage(width: w, height: h) { _, y in
            y < 32 ? SIMD4<Float>(0, 0, 0, 0) : SIMD4<Float>(greenBg, 1.0)
        }

        let backends: [Bool] = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]
        for useMetal in backends {
            let edge = SubjectEdge()
            let out: [Float]
            if useMetal {
                let metalOut = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
                out = try renderComposite(edge: edge, room: room, person: person,
                                          mask: mask, frame: 0, useMetal: true,
                                          metalOutput: metalOut, explicitHistory: history)
            } else {
                let emptyMask = try makeImage(width: w, height: h) { _, y in
                    let a: Float = y < 24 ? 1.0 : 0.0
                    return SIMD4(a, a, a, 1)
                }
                let emptyPerson = try makeImage(width: w, height: h) { _, y in
                    SIMD4(y < 24 ? skin : greenBg, 1)
                }
                _ = try renderComposite(edge: edge, room: room, person: emptyPerson,
                                        mask: emptyMask, frame: 1, useMetal: false)
                _ = try renderComposite(edge: edge, room: room, person: emptyPerson,
                                        mask: emptyMask, frame: 4, useMetal: false)
                out = try renderComposite(edge: edge, room: room, person: person,
                                          mask: mask, frame: 5, useMetal: false)
            }

            // 1. Shadowed green screen must drop to roomSky with zero green bleed.
            var shadBleed = 0
            for y in 72..<128 {
                for x in 136..<160 {
                    let c = rgb(out, width: w, x: x, y: y)
                    let greenExcess = c.y - max(c.x, c.z)
                    let roomDiff = max(abs(c.x - roomSky.x), max(abs(c.y - roomSky.y), abs(c.z - roomSky.z)))
                    if greenExcess > 0.025 || roomDiff > 0.05 {
                        shadBleed += 1
                    }
                }
            }
            XCTAssertEqual(shadBleed, 0, "useMetal=\(useMetal): shadowed green backdrop leaked \(shadBleed) px")

            // 2. Solid skin fingertip under a=0.72 must NOT turn red (green/blue channels must stay intact).
            for y in 72..<128 {
                for x in 86..<98 {
                    let c = rgb(out, width: w, x: x, y: y)
                    // Expected blend of skin over roomSky has G >= skin.y - 0.03 and B >= skin.z - 0.03.
                    XCTAssertGreaterThan(c.y, skin.y - 0.03,
                                         "useMetal=\(useMetal): fingertip green channel over-subtracted at (\(x),\(y)): \(c)")
                    XCTAssertGreaterThan(c.z, skin.z - 0.03,
                                         "useMetal=\(useMetal): fingertip blue channel over-subtracted at (\(x),\(y)): \(c)")
                }
            }
        }

        // 3. Dark hair / hoodie over a neutral grey wall must NOT be treated as a colored-backdrop shadow.
        let greyWall = SIMD3<Float>(0.36, 0.36, 0.37)
        let darkSleeve = SIMD3<Float>(0.09, 0.09, 0.095)
        let greyPerson = try makeImage(width: w, height: h) { x, y in
            let c: SIMD3<Float>
            if y < 40 && x >= 40 && x < 216 {
                c = darkSleeve
            } else if y >= 40 && y < 152 && x >= 120 && x < 168 {
                c = darkSleeve
            } else {
                c = greyWall
            }
            return SIMD4(c, 1)
        }
        let greyHistory = try makeImage(width: w, height: h) { _, y in
            y < 32 ? SIMD4<Float>(0, 0, 0, 0) : SIMD4<Float>(greyWall, 1.0)
        }
        for useMetal in backends {
            let edge = SubjectEdge()
            let out: [Float]
            if useMetal {
                let metalOut = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
                out = try renderComposite(edge: edge, room: room, person: greyPerson,
                                          mask: mask, frame: 0, useMetal: true,
                                          metalOutput: metalOut, explicitHistory: greyHistory)
            } else {
                let emptyMask = try makeImage(width: w, height: h) { _, y in
                    let a: Float = y < 24 ? 1.0 : 0.0
                    return SIMD4(a, a, a, 1)
                }
                let emptyPerson = try makeImage(width: w, height: h) { _, y in
                    SIMD4(y < 24 ? darkSleeve : greyWall, 1)
                }
                _ = try renderComposite(edge: edge, room: room, person: emptyPerson,
                                        mask: emptyMask, frame: 1, useMetal: false)
                _ = try renderComposite(edge: edge, room: room, person: emptyPerson,
                                        mask: emptyMask, frame: 4, useMetal: false)
                out = try renderComposite(edge: edge, room: room, person: greyPerson,
                                          mask: mask, frame: 5, useMetal: false)
            }
            // Dark sleeve must stay substantially darker than bright roomSky (luma ~0.75).
            let c = rgb(out, width: w, x: 144, y: 96)
            let luma = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            XCTAssertLessThan(luma, 0.35, "useMetal=\(useMetal): dark sleeve over neutral wall was erased: \(c)")
        }
    }

    // Verifies a semi-transparent Vision mask hole inside pure skin over a pastel green studio wall
    // and dark replacement room never subtracts green wall from skin (no crimson/blood-red streak).
    func testPureSkinMaskHoleOverDarkRoomNeverTurnsRed() throws {
        let w = 256, h = 192
        let pastelGreen = SIMD3<Float>(0.21, 0.46, 0.27)
        let skin = SIMD3<Float>(0.16, 0.10, 0.05)
        let darkRoom = SIMD3<Float>(0.04, 0.04, 0.03)

        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(darkRoom, 1) }
        // Wide forearm/wrist (x in 88..<168, y in 24..<176) surrounded by pastel green studio wall.
        let person = try makeImage(width: w, height: h) { x, y in
            let isArm = x >= 88 && x < 168 && y >= 24 && y < 176
            return SIMD4(isArm ? skin : pastelGreen, 1)
        }
        // Vision mask drops to a=0.78 inside a vertical strip on the forearm (x in 116..<140, y in 64..<140)
        // where tight outer seed is zero (28px from the wall) and inner seed is present.
        let mask = try makeImage(width: w, height: h) { x, y in
            let a: Float
            if x >= 88 && x < 168 && y >= 24 && y < 176 {
                a = (x >= 116 && x < 140 && y >= 64 && y < 140) ? 0.78 : 1.0
            } else {
                a = 0.0
            }
            return SIMD4(a, a, a, 1)
        }

        let backends: [Bool] = MTLCreateSystemDefaultDevice() != nil ? [false, true] : [false]
        for useMetal in backends {
            let edge = SubjectEdge()
            let metalOut = useMetal ? try XCTUnwrap(MetalRoomOutput(width: w, height: h)) : nil
            let out = try renderComposite(edge: edge, room: room, person: person,
                                          mask: mask, frame: 0, useMetal: useMetal,
                                          metalOutput: metalOut)
            for y in 72..<132 {
                for x in 120..<136 {
                    let c = rgb(out, width: w, x: x, y: y)
                    // Normal alpha blend of skin over darkRoom is ~[0.134, 0.087, 0.046].
                    // Over-subtracting green wall would crush G below 0.03 and spike R - G > 0.08.
                    XCTAssertGreaterThan(c.y, 0.065,
                                         "useMetal=\(useMetal): forearm mask hole green channel over-subtracted at (\(x),\(y)): \(c)")
                    XCTAssertLessThan(c.x - c.y, 0.075,
                                      "useMetal=\(useMetal): forearm mask hole turned crimson at (\(x),\(y)): \(c)")
                }
            }
        }
    }
}
