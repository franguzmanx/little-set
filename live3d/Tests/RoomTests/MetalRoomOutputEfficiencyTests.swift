import CoreImage
import CoreVideo
import Metal
import XCTest
@testable import LiveSplat

final class MetalRoomOutputEfficiencyTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!

    private func submitAndWait(_ output: MetalRoomOutput, _ inputs: BoundaryInputs, into pb: CVPixelBuffer, label: String) {
        let done = expectation(description: label)
        XCTAssertTrue(output.submit(inputs, into: pb) { ok, _ in
            XCTAssertTrue(ok, label)
            done.fulfill()
        })
        wait(for: [done], timeout: 5)
    }

    func testPrecomputedSeedBlurWeightsMatchCIImpulseBitForBit() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw XCTSkip("Metal hardware unavailable")
        }
        let side = 65, mid = side / 2
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        var impulse = [Float](repeating: 0, count: side * side)
        impulse[mid * side + mid] = 1
        let image = impulse.withUnsafeBytes {
            CIImage(bitmapData: Data($0), bytesPerRow: side * 4, size: bounds.size, format: .Rf, colorSpace: nil)
        }
        let ci = CIContext(mtlCommandQueue: queue, options: [.workingColorSpace: linear, .cacheIntermediates: false])
        ci.render(image.clampedToExtent().applyingGaussianBlur(sigma: 4.5),
                  toBitmap: &impulse, rowBytes: side * 4, bounds: bounds, format: .Rf, colorSpace: nil)
        let row = (0...18).map { impulse[mid * side + mid + $0] }
        let sum = row.reduce(0, +) * 2 - row[0]
        let expected = row.map { $0 / sum }

        let actual = MetalRoomOutput.seedBlurWeights
        XCTAssertEqual(actual.count, 19)
        XCTAssertEqual(actual.count, expected.count)
        for i in 0..<expected.count {
            XCTAssertEqual(actual[i], expected[i], accuracy: 1e-7, "Weight[\(i)] diverged from CI impulse")
            XCTAssertEqual(actual[i].bitPattern, expected[i].bitPattern, "Weight[\(i)] bit pattern mismatch")
        }
    }

    func testLazyTexturesStayNilOnFastPathAndAllocateCleanlyOnFallback() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let w = 128, h = 72
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let output = try XCTUnwrap(MetalRoomOutput(width: w, height: h))

        // Immediately after init, only inputs[0..1] are allocated.
        XCTAssertNotNil(output.inputs[0])
        XCTAssertNotNil(output.inputs[1])
        XCTAssertNil(output.inputs[2])
        XCTAssertNil(output.inputs[3])
        XCTAssertNil(output.inputs[4])
        XCTAssertNil(output.receiverDepth)
        XCTAssertNil(output.hairSamples)
        XCTAssertNil(output.previousHairSamples)

        let outPool = BufPool(w, h, kCVPixelFormatType_32BGRA)
        let maskPool = BufPool(w, h, kCVPixelFormatType_OneComponent16Half)
        let directMaskPB = try XCTUnwrap(maskPool.make())
        CVPixelBufferLockBaseAddress(directMaskPB, [])
        if let base = CVPixelBufferGetBaseAddress(directMaskPB) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(directMaskPB) * h)
        }
        CVPixelBufferUnlockBaseAddress(directMaskPB, [])

        let room = CIImage(color: CIColor(red: 0.35, green: 0.35, blue: 0.35, colorSpace: linear)!).cropped(to: extent)
        let person = CIImage(color: .black).cropped(to: extent)
        let clear = CIImage(color: .clear).cropped(to: extent)
        let gray = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 384))
        let atlas = CameraGrain.Atlas(old: gray, current: gray, phase: .zero, blend: 1, vignette: 0, deepScales: .zero, amplitudeScale: 0)
        let baseRecipe = RoomFinish(image: room, token: room, atlas: atlas, shadow: nil,
                                    curve: SIMD4(1e6, 2e6, 0, 0), gain: 1, balance: SIMD3(repeating: 1), tone: .neutral)

        // 1. Fast path: direct mask + empty foreground + empty history + no shadow + no face.
        var fast = BoundaryInputs(directMask: directMaskPB, foregroundEmpty: true, historyEmpty: true,
                                  recipe: baseRecipe, room: room, person: person, mask: clear, foreground: clear, history: clear)
        submitAndWait(output, fast, into: try XCTUnwrap(outPool.make()), label: "fast path")
        XCTAssertNil(output.inputs[2], "inputs[2] must stay nil with directMask")
        XCTAssertNil(output.inputs[3], "inputs[3] must stay nil with foregroundEmpty")
        XCTAssertNil(output.inputs[4], "inputs[4] must stay nil with historyEmpty")
        XCTAssertNil(output.receiverDepth, "receiverDepth must stay nil without shadow")
        XCTAssertNil(output.hairSamples, "hairSamples must stay nil without sensorFace")
        XCTAssertNil(output.previousHairSamples, "previousHairSamples must stay nil without sensorFace")

        // 2. Fallback mask allocates inputs[2] only.
        fast.directMask = nil
        submitAndWait(output, fast, into: try XCTUnwrap(outPool.make()), label: "fallback mask")
        XCTAssertEqual(output.inputs[2]?.width, w)
        XCTAssertEqual(output.inputs[2]?.height, h)
        XCTAssertEqual(output.inputs[2]?.pixelFormat, .rgba16Float)
        XCTAssertNil(output.inputs[3])
        XCTAssertNil(output.inputs[4])
        XCTAssertNil(output.receiverDepth)

        // 3. Non-empty foreground allocates inputs[3] only.
        var withFg = fast
        withFg.directMask = directMaskPB
        withFg.foregroundEmpty = false
        submitAndWait(output, withFg, into: try XCTUnwrap(outPool.make()), label: "fallback foreground")
        XCTAssertEqual(output.inputs[3]?.width, w)
        XCTAssertEqual(output.inputs[3]?.height, h)
        XCTAssertEqual(output.inputs[3]?.pixelFormat, .rgba16Float)
        XCTAssertNil(output.inputs[4])
        XCTAssertNil(output.receiverDepth)

        // 4. Non-empty history allocates inputs[4] only.
        var withHist = fast
        withHist.directMask = directMaskPB
        withHist.historyEmpty = false
        submitAndWait(output, withHist, into: try XCTUnwrap(outPool.make()), label: "fallback history")
        XCTAssertEqual(output.inputs[4]?.width, w)
        XCTAssertEqual(output.inputs[4]?.height, h)
        XCTAssertEqual(output.inputs[4]?.pixelFormat, .rgba16Float)
        XCTAssertNil(output.receiverDepth)

        // 5. Shadow/relight on the SAME cached room token lazily allocates receiverDepth and shades the room.
        let depth = RoomRealism.wallDepth(2).cropped(to: extent)
        let matte = CIImage(color: CIColor(red: 1, green: 1, blue: 1, colorSpace: linear)!).cropped(to: extent)
        let shadow = try XCTUnwrap(RoomRealism.shadowField(depth: depth, matte: matte, side: 0, subject: 0.8))
        var shadowRecipe = baseRecipe
        shadowRecipe.shadow = shadow
        var withShadow = fast
        withShadow.directMask = directMaskPB
        withShadow.recipe = shadowRecipe
        let unlitPB = try XCTUnwrap(outPool.make())
        var unlitFrame = fast
        unlitFrame.directMask = directMaskPB
        submitAndWait(output, unlitFrame, into: unlitPB, label: "unlit cached room")
        let shadedPB = try XCTUnwrap(outPool.make())
        submitAndWait(output, withShadow, into: shadedPB, label: "shadow on cached room")
        XCTAssertEqual(output.receiverDepth?.width, w)
        XCTAssertEqual(output.receiverDepth?.height, h)
        XCTAssertEqual(output.receiverDepth?.pixelFormat, .r16Float)

        let ctx = CIContext()
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let lin = CGColorSpace(name: CGColorSpace.linearSRGB)!
        func sampleLuma(_ pb: CVPixelBuffer) -> Float {
            var px = SIMD4<Float>.zero
            ctx.render(CIImage(cvPixelBuffer: pb, options: [.colorSpace: srgb]),
                       toBitmap: &px, rowBytes: 16, bounds: CGRect(x: w / 2, y: h / 2, width: 1, height: 1),
                       format: .RGBAf, colorSpace: lin)
            return px.x
        }
        XCTAssertLessThan(sampleLuma(shadedPB), sampleLuma(unlitPB) - 0.02,
                          "Lazy receiverDepth must still shade an already-cached room token")

        let farDepth = RoomRealism.wallDepth(8).cropped(to: extent)
        shadowRecipe.shadow = try XCTUnwrap(RoomRealism.shadowField(depth: farDepth, matte: matte, side: 0, subject: 0.8))
        withShadow.recipe = shadowRecipe
        let farPB = try XCTUnwrap(outPool.make())
        submitAndWait(output, withShadow, into: farPB, label: "changed depth on cached room")
        XCTAssertEqual(sampleLuma(farPB), sampleLuma(unlitPB), accuracy: 0.005,
                       "Changing the receiver depth must invalidate it even with the same room token")
    }

    func testDirectMatteTracksOffCenterEdgeInCroppedFourThirdsCamera() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let w = 320, h = 180
        let view = CGRect(x: 0, y: 0, width: w, height: h)
        let sensor = CGRect(x: 0, y: 0, width: w, height: 240)
        let output = try XCTUnwrap(MetalRoomOutput(width: w, height: h, cameraSize: sensor.size))
        let mask = try XCTUnwrap(BufPool(w, h, kCVPixelFormatType_OneComponent16Half).make())
        do {
            CVPixelBufferLockBaseAddress(mask, [])
            defer { CVPixelBufferUnlockBaseAddress(mask, []) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(mask))
            for y in 0..<h {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(mask))
                row.assumingMemoryBound(to: Float16.self).initialize(repeating: y < 36 ? 1 : 0, count: w)
            }
        }
        let clear = CIImage(color: .clear).cropped(to: sensor)
        let frame = BoundaryInputs(placement: CGAffineTransform(translationX: 0, y: -30),
                                   directMask: mask, directMaskInset: 4.5, foregroundEmpty: true, historyEmpty: true,
                                   room: CIImage(color: .white).cropped(to: view),
                                   person: CIImage(color: .black).cropped(to: sensor),
                                   mask: clear, foreground: clear, history: clear)
        let pb = try XCTUnwrap(BufPool(w, h, kCVPixelFormatType_32BGRA).make())
        submitAndWait(output, frame, into: pb, label: "cropped direct matte")
        XCTAssertNil(output.inputs[2])
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        // The 30-row crop maps matte row 36 to sensor row 66. Stretching
        // the matte would move the output edge to row 18. BGRA is top-down.
        let stride = CVPixelBufferGetBytesPerRow(pb)
        XCTAssertLessThan(pixels[(h - 1 - 27) * stride + 4 * (w / 2)], 16)
        XCTAssertGreaterThan(pixels[(h - 1 - 45) * stride + 4 * (w / 2)], 239)
    }

    func testSharedQueueAndLibraryBetweenMatteHistoryAndRoomOutput() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let matte = try XCTUnwrap(MetalMatteHistory())
        let lib = try XCTUnwrap(matte.library)
        let output = try XCTUnwrap(MetalRoomOutput(width: 64, height: 64, queue: matte.queue, library: lib))
        XCTAssertTrue(output.queue === matte.queue)
        XCTAssertTrue(output.library === lib)

        let outputFirst = try XCTUnwrap(MetalRoomOutput(width: 64, height: 64))
        let matteSecond = try XCTUnwrap(MetalMatteHistory(queue: outputFirst.queue, library: outputFirst.library))
        XCTAssertTrue(matteSecond.queue === outputFirst.queue)
        XCTAssertTrue(matteSecond.library === outputFirst.library)
    }

    func testHairSampleRectStrictlyContainsEveryWriteEdgePixel() {
        let dims = [(1920, 1080), (1280, 720), (320, 180), (64, 64)]
        let faces: [SIMD4<Float>] = [
            SIMD4(960, 540, 260, 260),
            SIMD4(10.25, 15.75, 42.5, 51.25),
            SIMD4(319.9, 179.9, 30, 30),
            SIMD4(160, 90, 0.5, 0.5),
            SIMD4(160, 90, 500, 500),
            SIMD4(-200, 90, 50, 50),
            SIMD4(160, 90, 0, 50),
        ]
        for (w, h) in dims {
            for face in faces {
                let rect = MetalRoomOutput.hairSampleRect(for: face, width: w, height: h)
                XCTAssertGreaterThanOrEqual(rect.x, 0)
                XCTAssertGreaterThanOrEqual(rect.y, 0)
                XCTAssertGreaterThanOrEqual(rect.z, 0)
                XCTAssertGreaterThanOrEqual(rect.w, 0)
                XCTAssertLessThanOrEqual(Int(rect.x + rect.z), w)
                XCTAssertLessThanOrEqual(Int(rect.y + rect.w), h)
                if w <= 320 {
                    let fw = max(face.z, Float(1))
                    let fh = max(face.w, Float(1))
                    for py in 0..<h {
                        for px in 0..<w {
                            let ox = (Float(px) + 0.5 - face.x) / fw
                            let oy = (Float(py) + 0.5 - face.y) / fh
                            if face.z > 0 && abs(ox) < 1.35 && oy > -0.65 && oy < 1.7 {
                                XCTAssertGreaterThanOrEqual(Int32(px), rect.x)
                                XCTAssertLessThan(Int32(px), rect.x + rect.z)
                                XCTAssertGreaterThanOrEqual(Int32(py), rect.y)
                                XCTAssertLessThan(Int32(py), rect.y + rect.w)
                            }
                        }
                    }
                }
            }
        }
    }

    func testCroppedHairSamplesTrackMovingAndGrowingHeadWithCompactAllocation() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let w = 320, h = 180
        let fullBytes = w * h * 12
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let output = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let outPool = BufPool(w, h, kCVPixelFormatType_32BGRA)
        let room = CIImage(color: CIColor(red: 0.2, green: 0.4, blue: 0.6, colorSpace: linear)!).cropped(to: extent)
        let wall = CIImage(color: CIColor(red: 0.85, green: 0.85, blue: 0.85, colorSpace: linear)!).cropped(to: extent)
        let darkHair = CIImage(color: CIColor(red: 0.04, green: 0.03, blue: 0.03, colorSpace: linear)!).cropped(to: extent)
        let clear = CIImage(color: .clear).cropped(to: extent)
        let white = CIImage(color: .white).cropped(to: extent)

        // Move and grow the head across 4 frames so both ping-pong buffers allocate, swap, and grow cleanly.
        let faces = [
            CGRect(x: 120, y: 60, width: 32, height: 32),
            CGRect(x: 126, y: 62, width: 32, height: 32),
            CGRect(x: 132, y: 64, width: 48, height: 48),
            CGRect(x: 138, y: 66, width: 48, height: 48),
        ]
        for (i, face) in faces.enumerated() {
            let headRect = face.insetBy(dx: -8, dy: -8)
            let person = darkHair.cropped(to: headRect).composited(over: wall).cropped(to: extent)
            let mask = white.cropped(to: headRect).composited(over: CIImage(color: .black).cropped(to: extent)).cropped(to: extent)
            let frame = BoundaryInputs(sensorFace: face, foregroundEmpty: true, historyEmpty: true,
                                       room: room, person: person, mask: mask, foreground: clear, history: clear)
            submitAndWait(output, frame, into: try XCTUnwrap(outPool.make()), label: "moving head frame \(i)")
            if i == 0 {
                XCTAssertNil(output.hairSamples)
                XCTAssertNotNil(output.previousHairSamples)
                XCTAssertLessThan(output.previousHairSamples!.length, fullBytes / 2)
            } else {
                XCTAssertNotNil(output.hairSamples)
                XCTAssertNotNil(output.previousHairSamples)
                XCTAssertLessThan(output.hairSamples!.length, fullBytes)
                XCTAssertLessThan(output.previousHairSamples!.length, fullBytes)
            }
        }
    }
}
