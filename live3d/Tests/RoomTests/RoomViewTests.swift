import CoreImage
import Metal
import XCTest
@testable import LiveSplat

final class RoomViewTests: XCTestCase {
    func testRoomViewDeclaration() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertTrue(try XCTUnwrap(RoomView(field: nil, directory: folder)).usesCameraCurve)
        XCTAssertTrue(try XCTUnwrap(RoomView(field: "camera", directory: folder)).usesCameraCurve)
        XCTAssertFalse(try XCTUnwrap(RoomView(field: "pbr_neutral", directory: folder)).usesCameraCurve)
        XCTAssertNil(RoomView(field: 123, directory: folder))
        XCTAssertNil(RoomView(field: "../other.cube", directory: folder))
        let file = folder.appendingPathComponent("flat.cube")
        let header = "LUT_3D_SIZE 2\n"
        try Data((header + "0 0 0\n").utf8).write(to: file)
        XCTAssertNil(RoomView(field: "flat.cube", directory: folder))
        let cube = header + String(repeating: "1 0.5 0\n", count: 8)
        try Data(cube.utf8).write(to: file)
        let view = try XCTUnwrap(RoomView(field: "flat.cube", directory: folder))
        let flat = RoomView.ExposureResponse(view: view, whitePoint: .infinity, context: CIContext())
        XCTAssertNil(flat.sceneLevel(0.95))
        XCTAssertNil(flat.sceneLevel(0.04))
        let extent = CGRect(x: 0, y: 0, width: 2, height: 2)
        let image = CIImage(color: CIColor(red: 0.7, green: 0.1, blue: 0.3, alpha: 0.25)).cropped(to: extent)
        let result = view.render(image, glare: CIImage(color: .black), sensor: CIVector(x: 0, y: 0, z: 0, w: 0),
                                 center: CIVector(x: 1, y: 1), gain: 1, extent: extent)
        var pixel = [Float](repeating: 0, count: 4)
        CIContext().render(result, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB))
        // Decode the table's display signal first, then restore the plate's coverage.
        let expectedPixel: [Float] = [0.25, 0.25 * 0.21404, 0, 0.25]
        for (actual, expected) in zip(pixel, expectedPixel) {
            XCTAssertEqual(actual, expected, accuracy: 0.001)
        }
    }
    func testAuthoredViewsPreserveIncidentShadowStepsBeforeQuantization() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // A LUT with identical black entries cannot be repaired from its output alone.
        try ("LUT_3D_SIZE 2\n" + String(repeating: "0 0 0\n", count: 8))
            .write(to: dir.appendingPathComponent("black.cube"), atomically: true, encoding: .utf8)
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let ctx = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf.rawValue])
        let step: Float = 0.0001
        let input = (0..<100).map { i in
            let level = Float(i) * step
            return SIMD4(level, level, level, 1)
        }
        let image = CIImage(bitmapData: input.withUnsafeBytes { Data($0) }, bytesPerRow: 1600,
                            size: CGSize(width: 100, height: 1), format: .RGBAf, colorSpace: linear)
        for field in ["pbr_neutral", "black.cube"] {
            let view = try XCTUnwrap(RoomView(field: field, directory: dir))
            let output = view.render(image, glare: CIImage(color: .black),
                                     sensor: CIVector(x: 0, y: 0, z: 0, w: 0),
                                     center: CIVector(x: 50, y: 0.5), gain: 0.8, extent: image.extent)
            var px = input
            ctx.render(output, toBitmap: &px, rowBytes: 1600, bounds: image.extent,
                       format: .RGBAf, colorSpace: linear)
            XCTAssertTrue(zip(px, px.dropFirst()).allSatisfy { $0.x < $1.x }, field)
            for i in 0...60 { XCTAssertEqual(px[i].x, 0.8 * input[i].x, accuracy: 0.000006, field) }
        }
    }

    func testMetalRoomFinishMatchesReferenceAcrossAllRoomViews() throws {
        try checkRoomFinish(tone: RoomTone())
    }

    func testMetalRoomFinishMatchesDiffusePhotoGrade() throws {
        func reading(_ mid: SIMD3<Float>, _ high: Float) throws -> RoomTone.Daylight {
            let pixels = Array(repeating: SIMD3<Float>(repeating: 0.04), count: 80)
                + Array(repeating: mid, count: 540)
                + Array(repeating: SIMD3<Float>(repeating: high), count: 100)
            return try XCTUnwrap(RoomTone.Daylight(rgb: pixels, ambient: RoomTone.Ambient(pixels: pixels)))
        }
        var tone = RoomTone()
        let camera = try reading(.init(0.74, 0.78, 0.74), 0.85)
        let room = try reading(.init(repeating: 0.28), 0.98)
        tone.observeDaylight(camera: camera, room: room, photoRoom: true)
        tone.step(5)
        XCTAssertGreaterThan(tone.value.photoLight.w, 0)
        XCTAssertNotEqual(tone.value.daylight, .zero)
        try checkRoomFinish(tone: tone)
    }

    private func checkRoomFinish(tone: RoomTone) throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal hardware unavailable")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Non-trivial 5x5x5 3D LUT with hue/tone shaping.
        var cubeText = "LUT_3D_SIZE 5\n"
        for b in 0..<5 {
            for g in 0..<5 {
                for r in 0..<5 {
                    let rf = pow(Float(r) / 4, 0.85), gf = pow(Float(g) / 4, 0.95), bf = pow(Float(b) / 4, 1.05)
                    cubeText += String(format: "%.6f %.6f %.6f\n", rf, gf, bf)
                }
            }
        }
        try cubeText.write(to: dir.appendingPathComponent("test.cube"), atomically: true, encoding: .utf8)

        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let w = 64, h = 32
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        var pixels = [SIMD4<Float>]()
        pixels.reserveCapacity(w * h)
        for y in 0..<h {
            for x in 0..<w {
                let u = Float(x) / Float(w - 1), v = Float(y) / Float(h - 1)
                let r = pow(u, 2.2) * 2.5, g = pow(v, 2.0) * 1.8, b = (0.002 + 0.9 * u * (1 - v)) * 1.4
                pixels.append(SIMD4(r, g, b, 1))
            }
        }
        let optical = pixels.withUnsafeBytes {
            CIImage(bitmapData: Data($0), bytesPerRow: w * 16, size: extent.size, format: .RGBAf, colorSpace: linear)
        }
        let empty = CIImage(color: .clear).cropped(to: extent)
        let black = CIImage(color: .black).cropped(to: extent)
        let quiet = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, colorSpace: linear)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 128, height: 384))
        let atlas = CameraGrain.Atlas(old: quiet, current: quiet, phase: .zero, blend: 1, vignette: 0, deepScales: SIMD2(1, 1))
        let balance = SIMD3<Float>(1.08, 0.97, 0.91)
        let gain: Float = 1.15
        let curve = SIMD4<Float>(0.7, 4.0, 4.0, 0.14)
        let ctx = CIContext(options: [.workingColorSpace: linear])
        let renderer = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let pool = BufPool(w, h, kCVPixelFormatType_32BGRA)

        for field in ["camera", "pbr_neutral", "test.cube"] {
            let view = try XCTUnwrap(RoomView(field: field, directory: dir))
            let balanced = optical.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(balance.x), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(balance.y), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(balance.z), w: 0),
            ])
            let rendered = view.render(balanced, glare: black,
                                    sensor: CIVector(x: CGFloat(curve.x), y: CGFloat(curve.y), z: CGFloat(curve.z), w: CGFloat(curve.w)),
                                    center: CIVector(x: CGFloat(w) / 2, y: CGFloat(h) / 2), gain: CGFloat(gain), extent: extent)
            let refCI = tone.apply(rendered)
            var refBytes = [UInt8](repeating: 0, count: w * h * 4)
            ctx.render(refCI, toBitmap: &refBytes, rowBytes: w * 4, bounds: extent, format: .RGBA8, colorSpace: srgb)

            var inputs = BoundaryInputs(room: refCI, person: black, mask: empty, foreground: empty, history: empty)
            inputs.foregroundEmpty = true
            inputs.historyEmpty = true
            inputs.recipe = RoomFinish(image: optical, token: optical, atlas: atlas, curve: curve,
                                       gain: gain, balance: balance, tone: tone.value, view: view.metalMode)
            let outPB = try XCTUnwrap(pool.make())
            let done = expectation(description: "Metal view \(field)")
            XCTAssertTrue(renderer.submit(inputs, into: outPB) { ok, _ in
                XCTAssertTrue(ok)
                done.fulfill()
            })
            wait(for: [done], timeout: 5)
            var gpuBytes = [UInt8](repeating: 0, count: w * h * 4)
            ctx.render(CIImage(cvPixelBuffer: outPB, options: [.colorSpace: srgb]),
                       toBitmap: &gpuBytes, rowBytes: w * 4, bounds: extent, format: .RGBA8, colorSpace: srgb)
            let worst = zip(refBytes, gpuBytes).map { abs(Int($0) - Int($1)) }.max() ?? 999
            XCTAssertLessThanOrEqual(worst, 1, "Metal RoomFinish mismatch for \(field): max code diff \(worst)")
        }
    }
}
