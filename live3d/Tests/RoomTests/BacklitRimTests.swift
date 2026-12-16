import CoreImage
import Metal
import XCTest
@testable import LiveSplat

final class BacklitRimTests: XCTestCase {
    // A narrow highlight just inside an opaque silhouette and another one
    // well inside the subject. All values are synthetic linear light.
    private func samples(wall: Float, subject: Float, room: Float, rim: Float = 0.9,
                         interiorDetail: Float? = nil, useMetal: Bool = false,
                         edgeProfile: [Float]? = nil, headAlpha: Float? = nil) throws -> [Float] {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        let extent = CGRect(x: 0, y: 0, width: 128, height: 48)
        func strip(_ value: (Int) -> Float) -> CIImage {
            let row = (0..<128).map { x in SIMD4(SIMD3(repeating: value(x)), 1) }
            let pixels = Array(repeating: row, count: 48).flatMap { $0 }
            return pixels.withUnsafeBytes {
                CIImage(bitmapData: Data($0), bytesPerRow: 128 * 16, size: extent.size,
                        format: .RGBAf, colorSpace: space)
            }
        }
        let firstPixel = headAlpha == nil ? 48 : 49
        let mask = strip { x in
            if x == firstPixel { return headAlpha ?? 1 }
            return x < firstPixel ? 0 : 1
        }
        let photo = strip { x in
            if x < 48 { return wall }
            if let edgeProfile, edgeProfile.indices.contains(x - 48) { return edgeProfile[x - 48] }
            if x == 60, let interiorDetail { return interiorDetail }
            if (48..<50).contains(x) || (96..<98).contains(x) { return rim }
            return subject
        }
        let edge = SubjectEdge()
        var result = try XCTUnwrap(edge.compose(room: strip { _ in room }, person: photo,
                                                native: mask, foreground: CIImage(color: .clear).cropped(to: extent),
                                                frame: 0, pose: .zero, cameraToMatte: .identity,
                                                hasOwnership: false, useMetal: useMetal))
        if useMetal {
            let output = try XCTUnwrap(MetalRoomOutput(width: 128, height: 48))
            let buffer = try XCTUnwrap(BufPool(128, 48, kCVPixelFormatType_32BGRA).make())
            var inputs = try XCTUnwrap(edge.metalInputs)
            if headAlpha != nil { inputs.sensorFace = CGRect(x: 48, y: 8, width: 36, height: 32) }
            for _ in 0..<(headAlpha == nil ? 1 : 12) {
                let complete = expectation(description: "Metal boundary frame")
                XCTAssertTrue(output.submit(inputs, into: buffer) { ok, _ in
                    XCTAssertTrue(ok)
                    complete.fulfill()
                })
                wait(for: [complete], timeout: 5)
            }
            let display = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            result = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: display])
        }
        let context = CIContext(options: [.workingColorSpace: space])
        var pixels = [Float](repeating: 0, count: 128 * 48 * 4)
        context.render(result, toBitmap: &pixels, rowBytes: 128 * 16, bounds: extent,
                       format: .RGBAf, colorSpace: space)
        return [32, 49, 75, 97].map { pixels[(24 * 128 + $0) * 4] }
    }

    func testTemporalHairRecoveryKeepsTheWallOutOfNearOpaqueEdges() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        // The camera records half hair and half wall. Vision overstates coverage.
        // Keep the head stationary so matches accumulate in the hair history.
        for alpha: Float in [0.85, 0.97, 0.994] {
            // The middle tone distinguishes half coverage from both bare room and solid hair.
            for room: Float in [0.06, 0.18, 0.90] {
                let result = try samples(wall: 0.90, subject: 0.04, room: room, rim: 0.47,
                                         useMetal: true, edgeProfile: [0.90, 0.47], headAlpha: alpha)
                XCTAssertEqual(result[1], (room + 0.04) / 2, accuracy: 0.025, "alpha=\(alpha), room=\(room)")
                XCTAssertEqual(result[2], 0.04, accuracy: 0.005)
                XCTAssertEqual(result[3], 0.47, accuracy: 0.01)
            }
        }
    }

    func testDarkerSetReducesOnlyTheBacklitRim() throws {
        let result = try samples(wall: 0.6, subject: 0.18, room: 0.10)
        XCTAssertEqual(result[0], 0.10, accuracy: 0.002)
        XCTAssertEqual(result[1], 0.18, accuracy: 0.04)
        XCTAssertEqual(result[2], 0.18, accuracy: 0.002)
        XCTAssertEqual(result[3], 0.9, accuracy: 0.002)
    }

    func testMatchingBackdropAndBrightClothingKeepTheirHighlights() throws {
        XCTAssertEqual(try samples(wall: 0.6, subject: 0.18, room: 0.6)[1], 0.9, accuracy: 0.01)
        XCTAssertEqual(try samples(wall: 0.1, subject: 0.9, room: 0.05)[1], 0.9, accuracy: 0.01)
    }

    func testMetalMatchesTheReferenceOnTheBacklitEdge() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let reference = try samples(wall: 0.6, subject: 0.18, room: 0.10)
        let metal = try samples(wall: 0.6, subject: 0.18, room: 0.10, useMetal: true)
        for (actual, expected) in zip(metal, reference) {
            XCTAssertEqual(actual, expected, accuracy: 0.01) // Metal returns 8-bit sRGB.
        }
    }
    func testWallHaloWithBothContrastPolarities() throws {
        for metal in [false, true] {
            // The fringe is brighter than the shirt, yet dimmer than the old wall.
            // Farther inside, a textured stitch makes the clean-edge fit uncertain.
            let bright = try samples(wall: 0.6, subject: 0.18, room: 0.10, rim: 0.28,
                                     interiorDetail: 0.52, useMetal: metal)
            XCTAssertGreaterThan(bright[1], 0.12)
            XCTAssertLessThanOrEqual(bright[1], 0.19)
            XCTAssertEqual(bright[3], 0.28, accuracy: 0.01)
            let matching = try samples(wall: 0.6, subject: 0.18, room: 0.6, rim: 0.28,
                                       interiorDetail: 0.52, useMetal: metal)
            XCTAssertEqual(matching[1], 0.28, accuracy: 0.01)

            let dark = try samples(wall: 0.20, subject: 0.66, room: 0.82, rim: 0.04, useMetal: metal)
            XCTAssertGreaterThanOrEqual(dark[1], 0.64)
            XCTAssertEqual(dark[2], 0.66, accuracy: 0.01)
            XCTAssertEqual(dark[3], 0.04, accuracy: 0.01)
        }
    }

    func testPhotographedPeakOnADarkFrameKeepsCoverageAndInteriorDetail() throws {
        for metal in [false, true] {
            // A narrow ridge is brighter than the photographed dark window frame
            // and the subject. A brighter replacement wall supports part of it.
            let result = try samples(wall: 0.09, subject: 0.16, room: 0.32,
                                     rim: 0.70, useMetal: metal)
            XCTAssertEqual(result[0], 0.32, accuracy: 0.01)
            XCTAssertEqual(result[1], 0.32, accuracy: 0.02)
            XCTAssertEqual(result[2], 0.16, accuracy: 0.01)
            XCTAssertEqual(result[3], 0.70, accuracy: 0.01)
            let same = try samples(wall: 0.09, subject: 0.16, room: 0.09,
                                   rim: 0.70, useMetal: metal)
            XCTAssertEqual(same[1], 0.70, accuracy: 0.01)
        }
    }

    func testBroadRimFallsBackToTheFabricBeyondItsBrightTail() throws {
        let profile = (0..<24).map { offset in
            Float(0.16 + 0.69 * exp(-Double(offset*offset) / 98.0))
        }
        for metal in [false, true] {
            let result = try samples(wall: 0.5, subject: 0.16, room: 0.24,
                                     useMetal: metal, edgeProfile: profile)
            XCTAssertEqual(result[1], 0.24, accuracy: 0.025)
            XCTAssertEqual(result[2], 0.16, accuracy: 0.01)
            XCTAssertEqual(result[3], 0.9, accuracy: 0.01)
        }
    }

    func testFramingResamplesOnlyThePremultipliedSubject() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        let cameraSize = CGSize(width: 160, height: 96)
        let display = CGRect(x: 0, y: 0, width: 128, height: 72)
        func image(_ size: CGSize, _ pixel: (Int, Int) -> SIMD4<Float>) -> CIImage {
            let w = Int(size.width), h = Int(size.height)
            let pixels = (0..<h).flatMap { y in (0..<w).map { x in pixel(x, y) } }
            return pixels.withUnsafeBytes {
                CIImage(bitmapData: Data($0), bytesPerRow: w * 16, size: size, format: .RGBAf, colorSpace: space)
            }
        }
        // A photographed, soft silhouette on a brighter wall. Camera and output
        // have different sizes. The projected room contains one-pixel stripes.
        func coverage(_ x: Int, _ y: Int) -> Float {
            min(1, max(0, Float(x - 54 - y/12)/6))
        }
        let mask = image(cameraSize) { x, y in SIMD4(SIMD3(repeating:coverage(x,y)), 1) }
        let photo = image(cameraSize) { x, y in
            let interior: Float = (100..<115).contains(x) && x.isMultiple(of:2) ? 0.65 : 0.2
            return SIMD4(SIMD3(repeating:0.7 + (interior - 0.7) * coverage(x,y)), 1)
        }
        let room = image(display.size) { x, _ in SIMD4(SIMD3(repeating:x.isMultiple(of: 2) ? 0.1 : 0.45), 1) }
        let front = image(display.size) { _, y in y < 4 ? SIMD4(0.5,0.5,0.5,0.5) : .zero }
        let t = CGAffineTransform(a:1.17,b:0,c:0,d:1.17,tx:-24.3,ty:-10.7)
        let edge = SubjectEdge()
        let reference = try XCTUnwrap(edge.compose(room:room, person:photo, native:mask, foreground:front,
            frame:0, pose:.zero, cameraToMatte:.init(scaleX:0.8,y:0.8), hasOwnership:false, useMetal:true, placement:t))
        let renderer = try XCTUnwrap(MetalRoomOutput(width:128,height:72,cameraSize:cameraSize))
        let output = try XCTUnwrap(BufPool(128,72,kCVPixelFormatType_32BGRA).make())
        let complete = expectation(description:"Framed Metal output")
        let inputs = try XCTUnwrap(edge.metalInputs)
        XCTAssertTrue(renderer.submit(inputs,into:output) { ok, _ in
            XCTAssertTrue(ok)
            complete.fulfill()
        })
        wait(for:[complete],timeout:5)
        let metal = CIImage(cvPixelBuffer:output,options:[.colorSpace:CGColorSpace(name:CGColorSpace.sRGB)!])
        let context = CIContext(options:[.workingColorSpace:space])
        func values(_ image: CIImage) -> [Float] {
            var pixels = [Float](repeating:0,count:128*72*4)
            context.render(image,toBitmap:&pixels,rowBytes:128*16,bounds:display,format:.RGBAf,colorSpace:space)
            return pixels
        }
        let ci = values(reference), gpu = values(metal)
        // Away from the boundary, retain both unfiltered plate stripes and the
        // photographed subject. Across the soft contour, both backends must
        // agree even on a fractional crop and an asymmetric silhouette.
        for y in 9..<63 {
            XCTAssertEqual(ci[(y*128+16)*4], 0.1, accuracy:0.003)
            XCTAssertEqual(ci[(y*128+17)*4], 0.45, accuracy:0.003)
            XCTAssertEqual(ci[(y*128+85)*4], 0.2, accuracy:0.003)
        }
        let direct = values(photo.transformed(by:t).cropped(to:display))
        for x in 95..<108 { // fully opaque stripes sampled from the original capture
            XCTAssertEqual(ci[(32*128+x)*4], direct[(32*128+x)*4], accuracy:0.003)
        }
        let worst = zip(ci,gpu).map { abs($0-$1) }.max()!
        XCTAssertLessThan(worst,0.018)
    }

    /// Regression: a bald head or bright specular forehead highlight against a blown-out
    /// white window must never turn semi-transparent inside the solid mask and leak the
    /// virtual room color through the skull.
    func testBacklitSpecularHeadInteriorStaysOpaque() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        let extent = CGRect(x: 0, y: 0, width: 128, height: 48)
        func strip(_ pixel: (Int) -> SIMD4<Float>) -> CIImage {
            let row = (0..<128).map(pixel)
            let pixels = Array(repeating: row, count: 48).flatMap { $0 }
            return pixels.withUnsafeBytes {
                CIImage(bitmapData: Data($0), bytesPerRow: 128 * 16, size: extent.size,
                        format: .RGBAf, colorSpace: space)
            }
        }
        let window = SIMD4<Float>(0.95, 0.95, 0.95, 1)
        let skin = SIMD4<Float>(0.34, 0.23, 0.17, 1)
        let specularHead = SIMD4<Float>(0.74, 0.66, 0.60, 1) // window glare on curved skull
        let greenRoom = SIMD4<Float>(0.05, 0.55, 0.08, 1)    // vivid green room detects any transparency leak

        let mask = strip { x in SIMD4(SIMD3(repeating: x < 48 ? 0 : 1), 1) }
        let photo = strip { x in
            if x < 48 { return window }
            if (48..<56).contains(x) { return specularHead }
            return skin
        }
        let room = strip { _ in greenRoom }
        let clear = CIImage(color: .clear).cropped(to: extent)

        for useMetal in [false, true] {
            if useMetal { try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal unavailable") }
            let edge = SubjectEdge()
            var result = try XCTUnwrap(edge.compose(room: room, person: photo, native: mask,
                                                    foreground: clear, frame: 0, pose: .zero,
                                                    cameraToMatte: .identity, hasOwnership: false,
                                                    useMetal: useMetal))
            if useMetal {
                let output = try XCTUnwrap(MetalRoomOutput(width: 128, height: 48))
                let buffer = try XCTUnwrap(BufPool(128, 48, kCVPixelFormatType_32BGRA).make())
                let complete = expectation(description: "Metal backlit head")
                XCTAssertTrue(output.submit(try XCTUnwrap(edge.metalInputs), into: buffer) { ok, _ in
                    XCTAssertTrue(ok); complete.fulfill()
                })
                wait(for: [complete], timeout: 5)
                result = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
            }
            let context = CIContext(options: [.workingColorSpace: space])
            var px = [Float](repeating: 0, count: 128 * 48 * 4)
            context.render(result, toBitmap: &px, rowBytes: 128 * 16, bounds: extent, format: .RGBAf, colorSpace: space)
            // 4 px inside the solid head (x=52): red channel must remain clearly higher than green
            // (no green virtual room leaking through the skull!).
            let idx = (24 * 128 + 52) * 4
            let r = px[idx], g = px[idx + 1]
            XCTAssertGreaterThan(r, g, "useMetal=\(useMetal): specular head interior leaked green virtual wall (r=\(r), g=\(g))")
        }
    }

    /// Regression: a jet-black window mullion crossing behind a backlit head in the low-confidence
    /// outer matte fringe must not be inflated to near-opaque by the color-bound minimum term.
    func testDarkWindowMullionInOuterFringeIsNotPinnedOpaque() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        let extent = CGRect(x: 0, y: 0, width: 128, height: 48)
        func strip(_ pixel: (Int) -> SIMD4<Float>) -> CIImage {
            let row = (0..<128).map(pixel)
            let pixels = Array(repeating: row, count: 48).flatMap { $0 }
            return pixels.withUnsafeBytes {
                CIImage(bitmapData: Data($0), bytesPerRow: 128 * 16, size: extent.size,
                        format: .RGBAf, colorSpace: space)
            }
        }
        let window = SIMD4<Float>(0.90, 0.90, 0.90, 1)
        let blackFrame = SIMD4<Float>(0.02, 0.02, 0.02, 1)
        let skin = SIMD4<Float>(0.36, 0.25, 0.19, 1)
        let brightRoom = SIMD4<Float>(0.45, 0.45, 0.45, 1)

        let mask = strip { x in
            if x < 46 { return SIMD4(0, 0, 0, 1) }
            if x < 49 { return SIMD4(0.18, 0.18, 0.18, 1) } // uncertain outer fringe over black window frame
            return SIMD4(1, 1, 1, 1)
        }
        let photo = strip { x in
            if x < 46 { return window }
            if x < 49 { return blackFrame }
            return skin
        }
        let room = strip { _ in brightRoom }
        let clear = CIImage(color: .clear).cropped(to: extent)

        for useMetal in [false, true] {
            if useMetal { try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal unavailable") }
            let edge = SubjectEdge()
            var result = try XCTUnwrap(edge.compose(room: room, person: photo, native: mask,
                                                    foreground: clear, frame: 0, pose: .zero,
                                                    cameraToMatte: .identity, hasOwnership: false,
                                                    useMetal: useMetal))
            if useMetal {
                let output = try XCTUnwrap(MetalRoomOutput(width: 128, height: 48))
                let buffer = try XCTUnwrap(BufPool(128, 48, kCVPixelFormatType_32BGRA).make())
                let complete = expectation(description: "Metal dark mullion")
                XCTAssertTrue(output.submit(try XCTUnwrap(edge.metalInputs), into: buffer) { ok, _ in
                    XCTAssertTrue(ok); complete.fulfill()
                })
                wait(for: [complete], timeout: 5)
                result = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
            }
            let context = CIContext(options: [.workingColorSpace: space])
            var px = [Float](repeating: 0, count: 128 * 48 * 4)
            context.render(result, toBitmap: &px, rowBytes: 128 * 16, bounds: extent, format: .RGBAf, colorSpace: space)
            // Pixel x=47 (black frame in 0.18 fringe): should stay close to brightRoom (0.45),
            // NOT dragged down to near-black (~0.05) as an opaque black sliver.
            let y = px[(24 * 128 + 47) * 4]
            XCTAssertGreaterThan(y, 0.30, "useMetal=\(useMetal): black window frame sliver pinned opaque on outer rim (y=\(y))")
        }
    }

}
