import CoreImage
import Metal
import XCTest
@testable import LiveSplat

final class BacklitEdgeTests: XCTestCase {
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

    private func luma(_ c: SIMD3<Float>) -> Float {
        0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
    }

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

    /// Regression for the 1-px dark cutout ring (`Y=160 -> Y=112 -> Y=141`) on warm backlit contours:
    /// unmixing against a bright recorded wall must never drag foreground premultiplied RGB to zero
    /// and dip below `min(room, own)`.
    func testBacklitWarmSkinSilhouetteHasNoDarkOutlineRing() throws {
        let w = 192, h = 96
        let oldWall = SIMD3<Float>(0.85, 0.85, 0.85)
        let roomWall = SIMD3<Float>(0.354, 0.354, 0.354)
        let interiorSkin = SIMD3<Float>(0.30, 0.21, 0.14) // luma ~0.224
        let rimCases: [(String, SIMD3<Float>, Float)] = [
            ("warm_rim", SIMD3<Float>(0.40, 0.28, 0.20), 0.78),      // luma ~0.30, high chroma
            ("pale_warm_rim", SIMD3<Float>(0.35, 0.30, 0.26), 0.78), // luma ~0.308, low chroma (triggers overest)
            ("soft_rim", SIMD3<Float>(0.39, 0.28, 0.20), 0.55),      // semi-alpha backlit contour
        ]
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(roomWall, 1) }
        let emptyWall = try makeImage(width: w, height: h) { _, _ in SIMD4(oldWall, 1) }
        let emptyMask = try makeImage(width: w, height: h) { _, _ in SIMD4(0, 0, 0, 1) }
        let history = try makeImage(width: w, height: h) { _, _ in SIMD4(oldWall, 1) }

        let floorLuma = min(luma(roomWall), luma(interiorSkin))
        let backends: [Bool] = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]

        for (label, rimColor, edgeAlpha) in rimCases {
            let mask = try makeImage(width: w, height: h) { x, _ in
                let a: Float
                if x < 80 { a = 0.0 }
                else if x == 80 { a = edgeAlpha }
                else if x == 81 { a = min(1.0, edgeAlpha + 0.15) }
                else { a = 1.0 }
                return SIMD4(a, a, a, 1)
            }
            let person = try makeImage(width: w, height: h) { x, _ in
                let c: SIMD3<Float>
                if x < 80 { c = oldWall }
                else if x <= 82 { c = rimColor }
                else { c = interiorSkin }
                return SIMD4(c, 1)
            }

            for useMetal in backends {
                let edge = SubjectEdge()
                let out: [Float]
                if useMetal {
                    out = try renderComposite(edge: edge, room: room, person: person, mask: mask,
                                              frame: 0, useMetal: true, explicitHistory: history)
                } else {
                    _ = try renderComposite(edge: edge, room: room, person: emptyWall, mask: emptyMask,
                                            frame: 1, useMetal: false)
                    edge.submitHistory(meter: nil)
                    _ = try renderComposite(edge: edge, room: room, person: emptyWall, mask: emptyMask,
                                            frame: 4, useMetal: false)
                    edge.submitHistory(meter: nil)
                    out = try renderComposite(edge: edge, room: room, person: person, mask: mask,
                                              frame: 5, useMetal: false)
                }

                // No pixel across the silhouette transition may dip below min(room, own).
                for x in 76..<90 {
                    let yVal = luma(rgb(out, width: w, x: x, y: h / 2))
                    XCTAssertGreaterThanOrEqual(
                        yVal, floorLuma - 0.015,
                        "\(label) useMetal=\(useMetal): dark outline dip at x=\(x) (luma=\(yVal), floor=\(floorLuma))"
                    )
                }
                // Background and interior remain intact.
                XCTAssertEqual(luma(rgb(out, width: w, x: 32, y: h / 2)), luma(roomWall), accuracy: 0.01)
                XCTAssertEqual(luma(rgb(out, width: w, x: 140, y: h / 2)), luma(interiorSkin), accuracy: 0.01)
            }
        }
    }

    /// Verifies that a broad 1080p backlit shoulder rim (`Y=189` over `Y=73` dark curtain, interior `Y=133`)
    /// is attenuated smoothly toward interior skin - even when the real wall right beside the shoulder is shaded -
    /// while leaving interior skin and crisp white-collar/dark-shirt boundaries untouched.
    func testBroad1080pBacklitShoulderRimAttenuatesWithoutDarkeningInteriorOrCollar() throws {
        let w = 1920, h = 128
        let yMid = h / 2
        let darkCurtain = SIMD3<Float>(0.068, 0.068, 0.068) // sRGB ~73
        let interiorSkin = SIMD3<Float>(0.31, 0.21, 0.14)   // sRGB ~132, luma ~0.225
        let rimPeak = SIMD3<Float>(0.64, 0.49, 0.37)        // sRGB ~189, luma ~0.513
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(darkCurtain, 1) }
        let mask = try makeImage(width: w, height: h) { x, _ in
            let a: Float = x < 400 ? 0.0 : 1.0
            return SIMD4(a, a, a, 1)
        }

        let backends: [Bool] = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]
        for (label, wallColor) in [("bright_wall", SIMD3<Float>(0.85, 0.85, 0.85)),
                                   ("shaded_wall", SIMD3<Float>(0.16, 0.16, 0.16))] {
            let person = try makeImage(width: w, height: h) { x, _ in
                if x < 400 { return SIMD4(wallColor, 1) }
                let dx = Float(x - 400)
                let tail = exp(-(dx * dx) / 140.0)
                let c = interiorSkin + (rimPeak - interiorSkin) * tail
                return SIMD4(c, 1)
            }
            for useMetal in backends {
                let out = try renderComposite(edge: SubjectEdge(), room: room, person: person,
                                              mask: mask, frame: 0, useMetal: useMetal)
                let rim2 = rgb(out, width: w, x: 402, y: yMid)
                let rim5 = rgb(out, width: w, x: 405, y: yMid)
                let interior = rgb(out, width: w, x: 520, y: yMid)

                // Broad rim at 2 px and 5 px inside shoulder is strongly attenuated toward interior skin.
                XCTAssertLessThan(luma(rim2), 0.30,
                                  "\(label) useMetal=\(useMetal): 2px shoulder rim survived at luma=\(luma(rim2))")
                XCTAssertLessThan(luma(rim5), 0.32,
                                  "\(label) useMetal=\(useMetal): 5px shoulder rim survived at luma=\(luma(rim5))")
                // Never darkens below interior skin, and preserves warm skin hue.
                XCTAssertGreaterThan(luma(rim2), luma(interiorSkin) - 0.025,
                                     "\(label) useMetal=\(useMetal): rim over-darkened to \(luma(rim2))")
                XCTAssertGreaterThan(rim2.x, rim2.y)
                XCTAssertGreaterThan(rim2.y, rim2.z)
                // Deep interior stays completely untouched.
                XCTAssertEqual(luma(interior), luma(interiorSkin), accuracy: 0.01)
            }
        }

        // Crisp white collar on dark navy shirt must NOT be darkened as a backlit rim.
        let whiteCollar = SIMD3<Float>(0.75, 0.75, 0.75)
        let navyShirt = SIMD3<Float>(0.03, 0.05, 0.12)
        let collarPerson = try makeImage(width: w, height: h) { x, _ in
            if x < 400 { return SIMD4(0.20, 0.20, 0.20, 1) }
            if x < 410 { return SIMD4(whiteCollar, 1) }
            return SIMD4(navyShirt, 1)
        }
        for useMetal in backends {
            let out = try renderComposite(edge: SubjectEdge(), room: room, person: collarPerson,
                                          mask: mask, frame: 0, useMetal: useMetal)
            let collarPx = rgb(out, width: w, x: 402, y: yMid)
            let shirtPx = rgb(out, width: w, x: 440, y: yMid)
            XCTAssertGreaterThan(luma(collarPx), 0.70,
                                 "useMetal=\(useMetal): crisp white collar was darkened to \(collarPx)")
            XCTAssertEqual(shirtPx.z, navyShirt.z, accuracy: 0.015)
        }
    }

    /// The pale edge of an ear in front of a grey wall is dimmed in a dark room. It must take the
    /// red of the skin beside it instead of turning into a grey line.
    func testDimmedEarEdgeTakesTheColourOfTheSkinBesideIt() throws {
        let w = 640, h = 64
        let wall = SIMD3<Float>(0.68, 0.68, 0.63)
        let skin = SIMD3<Float>(0.92, 0.61, 0.51), shade = SIMD3<Float>(0.58, 0.16, 0.10)
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.03, 0.04, 0.03, 1) }
        let mask = try makeImage(width: w, height: h) { x, _ in
            let a: Float = x < 300 ? 0 : 1
            return SIMD4(a, a, a, 1)
        }
        let person = try makeImage(width: w, height: h) { x, _ in
            if x < 300 { return SIMD4(wall, 1) }
            let turn = min(max((Float(x) - 303) / 3, 0), 1)
            return SIMD4(skin + (shade - skin) * turn, 1)
        }
        for useMetal in MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true] {
            let out = try renderComposite(edge: SubjectEdge(), room: room, person: person,
                                          mask: mask, frame: 0, useMetal: useMetal)
            for x in 302...303 {
                let c = rgb(out, width: w, x: x, y: h / 2)
                let red = (c.x - c.z) / c.x, before = (skin.x - skin.z) / skin.x
                XCTAssertGreaterThan(red, before + 0.12, "useMetal=\(useMetal): grey edge at x=\(x)")
                XCTAssertLessThan(red, (shade.x - shade.z) / shade.x + 0.02, "useMetal=\(useMetal): x=\(x)")
                XCTAssertGreaterThan(luma(c), luma(shade) - 0.02, "useMetal=\(useMetal): x=\(x)")
            }
        }
    }

    /// A narrow bright ridge along a slanted sleeve changes gradually from pixel to pixel.
    /// The correction has to do the same instead of leaving single bright dots behind.
    func testNarrowRidgeOnASlantedSleeveIsCorrectedWithoutDots() throws {
        let w = 640, h = 160
        func depth(_ x: Int, _ y: Int) -> Float { 0.316 * (Float(x) - 320) + 0.949 * (Float(y) - 80) }
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.05, 0.05, 0.05, 1) }
        let mask = try makeImage(width: w, height: h) { x, y in
            let a = min(max(depth(x, y) + 0.5, 0), 1)
            return SIMD4(a, a, a, 1)
        }
        func light(_ d: Float) -> Float { d < 0 ? 0.62 : 0.25 + 0.30 * exp(-pow((d - 5) / 2, 2)) }
        let person = try makeImage(width: w, height: h) { x, y in
            let v = light(depth(x, y))
            return SIMD4(v, v, v, 1)
        }
        for useMetal in MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true] {
            let out = try renderComposite(edge: SubjectEdge(), room: room, person: person,
                                          mask: mask, frame: 0, useMetal: useMetal)
            var dot: Float = 0
            for y in 60..<100 {
                for x in 200..<440 where depth(x, y) > 1.2 && depth(x, y) < 12 {
                    // Measure the correction alone, not the ridge that was photographed.
                    let gain = (-1...1).map { luma(rgb(out, width: w, x: x + $0, y: y)) / light(depth(x + $0, y)) }
                    dot = max(dot, abs(gain[1] - (gain[0] + gain[2]) / 2))
                }
            }
            XCTAssertLessThan(dot, 0.15, "useMetal=\(useMetal)")
        }
    }

    /// Verifies dark hair strands and thin fingers remain intact under the backlit dark-ring and rim fixes.
    func testDarkHairStrandsAndThinFingersPreserved() throws {
        let w = 256, h = 128
        let oldWall = SIMD3<Float>(0.85, 0.85, 0.85)
        let midRoom = SIMD3<Float>(0.45, 0.45, 0.45)
        let hair = SIMD3<Float>(0.04, 0.03, 0.03)
        let skin = SIMD3<Float>(0.36, 0.22, 0.16)

        // Left: head with a thin dark hair strand jutting into the bright window.
        // Right: thin 14 px wide finger over a bright wall.
        let mask = try makeImage(width: w, height: h) { x, y in
            let a: Float
            if x < 64 {
                a = 1.0
            } else if x < 84 && abs(y - 64) <= 1 {
                a = 0.65
            } else if (160..<174).contains(x) && (24..<104).contains(y) {
                a = 1.0
            } else {
                a = 0.0
            }
            return SIMD4(a, a, a, 1)
        }
        let person = try makeImage(width: w, height: h) { x, y in
            if x < 64 { return SIMD4(skin, 1) }
            if x < 84 && abs(y - 64) <= 1 { return SIMD4(hair, 1) }
            if (160..<174).contains(x) && (24..<104).contains(y) { return SIMD4(skin, 1) }
            return SIMD4(oldWall, 1)
        }
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(midRoom, 1) }

        let backends: [Bool] = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]
        for useMetal in backends {
            let out = try renderComposite(edge: SubjectEdge(), room: room, person: person,
                                          mask: mask, frame: 0, useMetal: useMetal)
            // Dark hair strand stays visibly dark (not washed out by backlit floor).
            let strandPx = rgb(out, width: w, x: 74, y: 64)
            XCTAssertLessThan(luma(strandPx), 0.28,
                              "useMetal=\(useMetal): dark hair strand lost contrast: \(strandPx)")
            // Clean background beside the strand.
            XCTAssertEqual(luma(rgb(out, width: w, x: 74, y: 36)), luma(midRoom), accuracy: 0.015)
            // Thin finger body stays intact.
            let fingerPx = rgb(out, width: w, x: 167, y: 64)
            XCTAssertEqual(fingerPx.x, skin.x, accuracy: 0.02)
            XCTAssertEqual(fingerPx.y, skin.y, accuracy: 0.02)
            XCTAssertEqual(fingerPx.z, skin.z, accuracy: 0.02)
        }
    }

    /// Verifies bright-only optical light-wrap contributes strictly 0.0 whenever surrounding room <= 0.72,
    /// and adds a gentle, capped (<= 0.10) optical glow only along edges meeting blown-out sky (> 0.72).
    func testBrightOnlyOpticalLightWrapRespectsThresholdAndCap() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let w = 192, h = 96
        let darkShoulder = SIMD3<Float>(0.06, 0.06, 0.06)
        let oldWall = SIMD3<Float>(0.20, 0.20, 0.20)
        let mask = try makeImage(width: w, height: h) { x, _ in
            let a: Float = x < 96 ? 0.0 : 1.0
            return SIMD4(a, a, a, 1)
        }
        let person = try makeImage(width: w, height: h) { x, _ in
            SIMD4(x < 96 ? oldWall : darkShoulder, 1)
        }
        let atThresholdRoom = try makeImage(width: w, height: h) { _, _ in SIMD4(0.72, 0.72, 0.72, 1) }
        let blownSkyRoom = try makeImage(width: w, height: h) { _, _ in SIMD4(0.98, 0.98, 0.98, 1) }

        let atThreshold = try renderComposite(edge: SubjectEdge(), room: atThresholdRoom,
                                              person: person, mask: mask, frame: 0, useMetal: true)
        let blownSky = try renderComposite(edge: SubjectEdge(), room: blownSkyRoom,
                                           person: person, mask: mask, frame: 0, useMetal: true)

        let edgeAt72 = luma(rgb(atThreshold, width: w, x: 97, y: h / 2))
        let edgeAtSky = luma(rgb(blownSky, width: w, x: 97, y: h / 2))
        let deepAtSky = luma(rgb(blownSky, width: w, x: 112, y: h / 2))

        XCTAssertEqual(edgeAt72, 0.06, accuracy: 0.01, "Expected zero light-wrap at room == 0.72")
        XCTAssertGreaterThan(edgeAtSky, edgeAt72 + 0.015, "Expected soft optical light-wrap against bright sky")
        XCTAssertLessThanOrEqual(edgeAtSky, 0.06 + 0.105, "Light-wrap must remain capped at ~0.10 linear")
        XCTAssertEqual(deepAtSky, 0.06, accuracy: 0.01, "Deep interior must receive zero light-wrap")
    }

    /// Verifies the Metal path skips eager CoreImage fallback graph construction when hasOwnership == false,
    /// while still producing the exact reference composite lazily if the returned CIImage is ever rendered.
    func testMetalPathSkipsEagerFallbackGraphAndRendersLazilyOnDemand() throws {
        let w = 128, h = 64
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let room = try makeImage(width: w, height: h) { _, _ in SIMD4(0.25, 0.30, 0.35, 1) }
        let person = try makeImage(width: w, height: h) { x, _ in
            SIMD4(x < 64 ? SIMD3<Float>(0.70, 0.70, 0.70) : SIMD3<Float>(0.32, 0.20, 0.14), 1)
        }
        let mask = try makeImage(width: w, height: h) { x, _ in
            let a: Float = x < 64 ? 0.0 : 1.0
            return SIMD4(a, a, a, 1)
        }
        let clear = CIImage(color: .clear).cropped(to: extent)

        let edge = SubjectEdge()
        let lazyFallback = try XCTUnwrap(edge.compose(
            room: room, person: person, native: mask, foreground: clear,
            frame: 0, pose: .zero, cameraToMatte: .identity,
            hasOwnership: false, useMetal: true
        ))
        XCTAssertNotNil(edge.metalInputs)
        XCTAssertEqual(edge.builtFallbackGraphCount, 0,
                       "Hot Metal path must not eagerly build the CoreImage fallback filter graph")

        // Rendering the returned fallback image on demand builds and produces the real composite.
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        let ctx = CIContext(options: [.workingColorSpace: space])
        var px = [Float](repeating: 0, count: w * h * 4)
        ctx.render(lazyFallback, toBitmap: &px, rowBytes: w * 16, bounds: extent,
                   format: .RGBAf, colorSpace: space)
        XCTAssertEqual(edge.builtFallbackGraphCount, 1)
        XCTAssertEqual(rgb(px, width: w, x: 20, y: h / 2).x, 0.25, accuracy: 0.01)
        XCTAssertEqual(rgb(px, width: w, x: 100, y: h / 2).x, 0.32, accuracy: 0.01)
    }
}
