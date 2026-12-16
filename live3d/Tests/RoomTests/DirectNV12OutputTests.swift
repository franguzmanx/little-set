import AppKit
import AVFoundation
import CoreImage
import CoreVideo
import VideoToolbox
import XCTest
@testable import LiveSplat

final class DirectNV12OutputTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private func makeNV12Buffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                attrs as CFDictionary, &pb),
            kCVReturnSuccess
        )
        return try XCTUnwrap(pb)
    }

    private func makeRGBImage(width: Int, height: Int, pixel: (Int, Int) -> SIMD4<Float>) -> CIImage {
        var data = [SIMD4<Float>]()
        data.reserveCapacity(width * height)
        // CIImage bitmapData expects row 0 at the top of the image (y = height - 1 in CI coordinates).
        for row in 0..<height {
            let ciY = height - 1 - row
            for x in 0..<width {
                data.append(pixel(x, ciY))
            }
        }
        return data.withUnsafeBytes {
            CIImage(bitmapData: Data($0), bytesPerRow: width * 16,
                    size: CGSize(width: width, height: height),
                    format: .RGBAf, colorSpace: linear)
        }
    }

    private func srgbToLinear(_ code: UInt8) -> Float {
        let u = Double(code) / 255.0
        let lin = u <= 0.04045 ? u / 12.92 : pow((u + 0.055) / 1.055, 2.4)
        return Float(lin)
    }

    private func linearColor(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> SIMD4<Float> {
        SIMD4(srgbToLinear(r), srgbToLinear(g), srgbToLinear(b), 1.0)
    }

    func testDirectNV12SwitchHonorsEnvAndUserDefaultsAndDefaultsOn() {
        let suite = "com.littleset.tests.directNV12.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(MetalRoomOutput.directNV12Enabled(env: [:], defaults: defaults))

        defaults.set(false, forKey: "LSDirectNV12")
        XCTAssertFalse(MetalRoomOutput.directNV12Enabled(env: [:], defaults: defaults))
        XCTAssertTrue(MetalRoomOutput.directNV12Enabled(env: ["LS_DIRECT_NV12": "1"], defaults: defaults))

        defaults.set(true, forKey: "LSDirectNV12")
        XCTAssertTrue(MetalRoomOutput.directNV12Enabled(env: [:], defaults: defaults))
        XCTAssertFalse(MetalRoomOutput.directNV12Enabled(env: ["LS_DIRECT_NV12": "0"], defaults: defaults))
        XCTAssertFalse(MetalRoomOutput.directNV12Enabled(env: ["LS_DIRECT_NV12": "false"], defaults: defaults))
    }

    func testMetalDirectNV12MatchesVTPixelTransferOnSwatchesAndRamps() throws {
        // 160x108: width is a multiple of 16, height (108) is even but not a multiple of 16,
        // matching 1920x1080 threadgroup alignment on the final row.
        let w = 160, h = 108
        let extent = CGRect(x: 0, y: 0, width: w, height: h)

        let swatches: [(name: String, color: SIMD4<Float>)] = [
            ("black", linearColor(0, 0, 0)),
            ("dark_gray", linearColor(32, 32, 32)),
            ("gray18", linearColor(46, 46, 46)),
            ("gray50", linearColor(128, 128, 128)),
            ("gray80", linearColor(204, 204, 204)),
            ("white", linearColor(255, 255, 255)),
            ("skin_light", linearColor(224, 178, 152)),
            ("skin_mid", linearColor(184, 130, 102)),
            ("skin_dark", linearColor(104, 68, 52)),
            ("warm_wall", linearColor(210, 196, 178)),
            ("dark_teal", linearColor(24, 64, 72)),
            ("red", linearColor(255, 0, 0)),
            ("green", linearColor(0, 255, 0)),
            ("blue", linearColor(0, 0, 255)),
            ("cyan", linearColor(0, 255, 255)),
            ("yellow", linearColor(255, 255, 0)),
        ]

        // Render each swatch as a uniform full-frame test plus a smooth 2D ramp image
        // to measure exact per-plane deltas without step-edge chroma-filter ringing.
        let renderer = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let bgraPool = BufPool(w, h, kCVPixelFormatType_32BGRA)
        let empty = CIImage(color: .clear).cropped(to: extent)
        let black = CIImage(color: .black).cropped(to: extent)

        var transfer: VTPixelTransferSession?
        var vtPool: CVPixelBufferPool?
        var vtPoolSize = SIMD2<Int>.zero
        var vtFormat: CMVideoFormatDescription?

        func comparePattern(label: String, room: CIImage, person: CIImage, mask: CIImage) throws
            -> (meanY: Double, maxY: Int, meanCb: Double, maxCb: Int, meanCr: Double, maxCr: Int)
        {
            var inputs = BoundaryInputs(room: room, person: person, mask: mask, foreground: empty, history: empty)
            inputs.foregroundEmpty = true
            inputs.historyEmpty = true

            // Path A: Direct Metal 420v NV12 output
            let directPB = try makeNV12Buffer(width: w, height: h)
            let directDone = expectation(description: "direct NV12 \(label)")
            XCTAssertTrue(renderer.submit(inputs, into: directPB) { ok, _ in
                XCTAssertTrue(ok)
                directDone.fulfill()
            })
            wait(for: [directDone], timeout: 5)

            // Verify exact Rec.709 video-range CVBuffer attachments matching VirtualCam.swift.
            XCTAssertEqual(
                CVBufferCopyAttachment(directPB, kCVImageBufferColorPrimariesKey, nil) as? String,
                kCVImageBufferColorPrimaries_ITU_R_709_2 as String
            )
            XCTAssertEqual(
                CVBufferCopyAttachment(directPB, kCVImageBufferTransferFunctionKey, nil) as? String,
                kCVImageBufferTransferFunction_ITU_R_709_2 as String
            )
            XCTAssertEqual(
                CVBufferCopyAttachment(directPB, kCVImageBufferYCbCrMatrixKey, nil) as? String,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
            )

            // Path B: Reference Metal 32BGRA -> sRGB attachments -> VTPixelTransferSession 420v NV12
            let bgraPB = try XCTUnwrap(bgraPool.make())
            let bgraDone = expectation(description: "reference BGRA \(label)")
            XCTAssertTrue(renderer.submit(inputs, into: bgraPB) { ok, _ in
                XCTAssertTrue(ok)
                bgraDone.fulfill()
            })
            wait(for: [bgraDone], timeout: 5)

            CVBufferSetAttachment(bgraPB, kCVImageBufferCGColorSpaceKey, srgb, .shouldPropagate)
            CVBufferSetAttachment(bgraPB, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(bgraPB, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            var bgraFmt: CMVideoFormatDescription?
            XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: bgraPB, formatDescriptionOut: &bgraFmt), noErr)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            var bgraSB: CMSampleBuffer?
            XCTAssertEqual(
                CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: bgraPB,
                                                         formatDescription: try XCTUnwrap(bgraFmt),
                                                         sampleTiming: &timing, sampleBufferOut: &bgraSB),
                noErr
            )
            let refSample = try XCTUnwrap(VirtualCam.makeNV12Sample(
                from: try XCTUnwrap(bgraSB),
                transfer: &transfer, pool: &vtPool, poolSize: &vtPoolSize, format: &vtFormat
            ))
            let refPB = try XCTUnwrap(CMSampleBufferGetImageBuffer(refSample))

            CVPixelBufferLockBaseAddress(directPB, .readOnly)
            CVPixelBufferLockBaseAddress(refPB, .readOnly)
            defer {
                CVPixelBufferUnlockBaseAddress(refPB, .readOnly)
                CVPixelBufferUnlockBaseAddress(directPB, .readOnly)
            }

            let yDirect = CVPixelBufferGetBaseAddressOfPlane(directPB, 0)!.assumingMemoryBound(to: UInt8.self)
            let yDirectStride = CVPixelBufferGetBytesPerRowOfPlane(directPB, 0)
            let yRef = CVPixelBufferGetBaseAddressOfPlane(refPB, 0)!.assumingMemoryBound(to: UInt8.self)
            let yRefStride = CVPixelBufferGetBytesPerRowOfPlane(refPB, 0)

            var sumY = 0, maxY = 0
            for y in 0..<h {
                for x in 0..<w {
                    let v = yDirect[y * yDirectStride + x]
                    XCTAssertGreaterThanOrEqual(v, 16, "Y below video range floor on \(label)")
                    XCTAssertLessThanOrEqual(v, 235, "Y above video range ceiling on \(label)")
                    let d = abs(Int(v) - Int(yRef[y * yRefStride + x]))
                    sumY += d
                    if d > maxY { maxY = d }
                }
            }

            let uvDirect = CVPixelBufferGetBaseAddressOfPlane(directPB, 1)!.assumingMemoryBound(to: UInt8.self)
            let uvDirectStride = CVPixelBufferGetBytesPerRowOfPlane(directPB, 1)
            let uvRef = CVPixelBufferGetBaseAddressOfPlane(refPB, 1)!.assumingMemoryBound(to: UInt8.self)
            let uvRefStride = CVPixelBufferGetBytesPerRowOfPlane(refPB, 1)

            var sumCb = 0, maxCb = 0, sumCr = 0, maxCr = 0
            for by in 0..<(h / 2) {
                for bx in 0..<(w / 2) {
                    let cb = uvDirect[by * uvDirectStride + bx * 2]
                    let cr = uvDirect[by * uvDirectStride + bx * 2 + 1]
                    XCTAssertGreaterThanOrEqual(cb, 16)
                    XCTAssertLessThanOrEqual(cb, 240)
                    XCTAssertGreaterThanOrEqual(cr, 16)
                    XCTAssertLessThanOrEqual(cr, 240)
                    let dCb = abs(Int(cb) - Int(uvRef[by * uvRefStride + bx * 2]))
                    let dCr = abs(Int(cr) - Int(uvRef[by * uvRefStride + bx * 2 + 1]))
                    sumCb += dCb
                    sumCr += dCr
                    if dCb > maxCb { maxCb = dCb }
                    if dCr > maxCr { maxCr = dCr }
                }
            }

            let nY = Double(w * h)
            let nUV = Double((w / 2) * (h / 2))
            return (Double(sumY) / nY, maxY, Double(sumCb) / nUV, maxCb, Double(sumCr) / nUV, maxCr)
        }

        // 1. Test every swatch (neutral grays, skin tones, saturated primaries, secondaries)
        var worstY = 0, worstCb = 0, worstCr = 0
        var totalMeanY = 0.0, totalMeanCb = 0.0, totalMeanCr = 0.0
        for swatch in swatches {
            let room = makeRGBImage(width: w, height: h) { _, _ in swatch.color }
            let stats = try comparePattern(label: swatch.name, room: room, person: black, mask: empty)
            totalMeanY += stats.meanY
            totalMeanCb += stats.meanCb
            totalMeanCr += stats.meanCr
            worstY = max(worstY, stats.maxY)
            worstCb = max(worstCb, stats.maxCb)
            worstCr = max(worstCr, stats.maxCr)
            XCTAssertLessThanOrEqual(stats.meanY, 1.0, "\(swatch.name) Y mean diff \(stats.meanY)")
            XCTAssertLessThanOrEqual(stats.meanCb, 1.0, "\(swatch.name) Cb mean diff \(stats.meanCb)")
            XCTAssertLessThanOrEqual(stats.meanCr, 1.0, "\(swatch.name) Cr mean diff \(stats.meanCr)")
            XCTAssertLessThanOrEqual(stats.maxY, 2, "\(swatch.name) Y max diff \(stats.maxY)")
            XCTAssertLessThanOrEqual(stats.maxCb, 2, "\(swatch.name) Cb max diff \(stats.maxCb)")
            XCTAssertLessThanOrEqual(stats.maxCr, 2, "\(swatch.name) Cr max diff \(stats.maxCr)")
        }

        // 2. Test smooth 2D color + luma gradient (including orientation check: top-left vs bottom-right)
        let rampRoom = makeRGBImage(width: w, height: h) { x, y in
            let u = Float(x) / Float(w - 1)
            let v = Float(y) / Float(h - 1)
            // Keep above near-black sRGB code 1..8 where VTPixelTransferSession LUT has a toe jump
            return SIMD4(0.015 + 0.985 * u, 0.015 + 0.985 * (0.5 * u + 0.5 * v), 0.015 + 0.985 * v, 1.0)
        }
        let rampStats = try comparePattern(label: "smooth_2d_ramp", room: rampRoom, person: black, mask: empty)
        XCTAssertLessThanOrEqual(rampStats.meanY, 1.0, "ramp Y mean diff \(rampStats.meanY)")
        XCTAssertLessThanOrEqual(rampStats.meanCb, 1.0, "ramp Cb mean diff \(rampStats.meanCb)")
        XCTAssertLessThanOrEqual(rampStats.meanCr, 1.0, "ramp Cr mean diff \(rampStats.meanCr)")
        XCTAssertLessThanOrEqual(rampStats.maxY, 2, "ramp Y max diff \(rampStats.maxY)")
        XCTAssertLessThanOrEqual(rampStats.maxCb, 2, "ramp Cb max diff \(rampStats.maxCb)")
        XCTAssertLessThanOrEqual(rampStats.maxCr, 2, "ramp Cr max diff \(rampStats.maxCr)")

        // 3. Test full-subject opaque person interior path (tf & 2u in placeSubjectNV12)
        let personSkin = makeRGBImage(width: w, height: h) { x, y in
            let u = Float(x) / Float(w - 1)
            let v = Float(y) / Float(h - 1)
            return SIMD4(0.20 + 0.50 * u, 0.12 + 0.30 * (0.5 * u + 0.5 * v), 0.08 + 0.22 * v, 1.0)
        }
        let fullMask = CIImage(color: .white).cropped(to: extent)
        let subjectStats = try comparePattern(label: "subject_skin_ramp", room: black, person: personSkin, mask: fullMask)
        XCTAssertLessThanOrEqual(subjectStats.meanY, 1.0, "subject Y mean diff \(subjectStats.meanY)")
        XCTAssertLessThanOrEqual(subjectStats.meanCb, 1.0, "subject Cb mean diff \(subjectStats.meanCb)")
        XCTAssertLessThanOrEqual(subjectStats.meanCr, 1.0, "subject Cr mean diff \(subjectStats.meanCr)")
        XCTAssertLessThanOrEqual(subjectStats.maxY, 2, "subject Y max diff \(subjectStats.maxY)")
        XCTAssertLessThanOrEqual(subjectStats.maxCb, 2, "subject Cb max diff \(subjectStats.maxCb)")
        XCTAssertLessThanOrEqual(subjectStats.maxCr, 2, "subject Cr max diff \(subjectStats.maxCr)")

        let count = Double(swatches.count)
        print(String(
            format: "DirectNV12 swatches(%d): mean=(Y:%.3f Cb:%.3f Cr:%.3f) max=(Y:%d Cb:%d Cr:%d) | ramp: mean=(Y:%.3f Cb:%.3f Cr:%.3f) max=(Y:%d Cb:%d Cr:%d) | subject: mean=(Y:%.3f Cb:%.3f Cr:%.3f) max=(Y:%d Cb:%d Cr:%d)",
            swatches.count,
            totalMeanY / count, totalMeanCb / count, totalMeanCr / count, worstY, worstCb, worstCr,
            rampStats.meanY, rampStats.meanCb, rampStats.meanCr, rampStats.maxY, rampStats.maxCb, rampStats.maxCr,
            subjectStats.meanY, subjectStats.meanCb, subjectStats.meanCr, subjectStats.maxY, subjectStats.maxCb, subjectStats.maxCr
        ))
    }

    func testDirectNV12PassThroughInVirtualCamSkipsVTPixelTransfer() throws {
        let w = 128, h = 72
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let renderer = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let nv12PB = try makeNV12Buffer(width: w, height: h)
        let room = makeRGBImage(width: w, height: h) { _, _ in self.linearColor(184, 130, 102) }
        let empty = CIImage(color: .clear).cropped(to: extent)
        let black = CIImage(color: .black).cropped(to: extent)
        var inputs = BoundaryInputs(room: room, person: black, mask: empty, foreground: empty, history: empty)
        inputs.foregroundEmpty = true
        inputs.historyEmpty = true

        let done = expectation(description: "direct NV12 render")
        XCTAssertTrue(renderer.submit(inputs, into: nv12PB) { ok, _ in
            XCTAssertTrue(ok)
            done.fulfill()
        })
        wait(for: [done], timeout: 5)

        let fmt = try XCTUnwrap(VirtualCam.makeNV12FormatDescription(width: w, height: h))
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMTime(value: 10, timescale: 30), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        XCTAssertEqual(
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: nv12PB,
                                                     formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb),
            noErr
        )
        let sample = try XCTUnwrap(sb)

        var transfer: VTPixelTransferSession?
        var pool: CVPixelBufferPool?
        var poolSize = SIMD2<Int>.zero
        var outFmt: CMVideoFormatDescription?
        let out = try XCTUnwrap(VirtualCam.makeNV12Sample(
            from: sample, transfer: &transfer, pool: &pool, poolSize: &poolSize,
            format: &outFmt, target: CMVideoDimensions(width: Int32(w), height: Int32(h))
        ))

        // Zero-copy pass-through must never allocate VTPixelTransferSession or a second NV12 pool.
        XCTAssertNil(transfer)
        XCTAssertNil(pool)
        XCTAssertNil(outFmt)
        XCTAssertTrue(CMSampleBufferGetImageBuffer(out) === nv12PB)

        let desc = try XCTUnwrap(CMSampleBufferGetFormatDescription(out))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(desc), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let ext = CMFormatDescriptionGetExtensions(desc) as? [CFString: Any]
        XCTAssertEqual(ext?[kCMFormatDescriptionExtension_ColorPrimaries] as? String,
                       kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
        XCTAssertEqual(ext?[kCMFormatDescriptionExtension_TransferFunction] as? String,
                       kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(ext?[kCMFormatDescriptionExtension_YCbCrMatrix] as? String,
                       kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
    }

    func testBGRAConverterRoundTripsDirectNV12ForReplayAndLegacySink() throws {
        let w = 64, h = 48
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let renderer = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let bgraPool = BufPool(w, h, kCVPixelFormatType_32BGRA)
        let empty = CIImage(color: .clear).cropped(to: extent)
        let black = CIImage(color: .black).cropped(to: extent)
        let converter = VirtualCam.BGRAConverter()

        let swatches: [(String, UInt8, UInt8, UInt8)] = [
            ("gray50", 128, 128, 128),
            ("skin_light", 224, 178, 152),
            ("skin_mid", 184, 130, 102),
            ("warm_wall", 210, 196, 178),
        ]

        for (name, r, g, b) in swatches {
            let room = makeRGBImage(width: w, height: h) { _, _ in self.linearColor(r, g, b) }
            var inputs = BoundaryInputs(room: room, person: black, mask: empty, foreground: empty, history: empty)
            inputs.foregroundEmpty = true
            inputs.historyEmpty = true

            let nv12PB = try makeNV12Buffer(width: w, height: h)
            let doneNV12 = expectation(description: "nv12 \(name)")
            XCTAssertTrue(renderer.submit(inputs, into: nv12PB) { ok, _ in
                XCTAssertTrue(ok)
                doneNV12.fulfill()
            })
            wait(for: [doneNV12], timeout: 5)

            let bgraRef = try XCTUnwrap(bgraPool.make())
            let doneBGRA = expectation(description: "bgra \(name)")
            XCTAssertTrue(renderer.submit(inputs, into: bgraRef) { ok, _ in
                XCTAssertTrue(ok)
                doneBGRA.fulfill()
            })
            wait(for: [doneBGRA], timeout: 5)

            let converted = try XCTUnwrap(converter.convert(nv12PB))
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(converted), kCVPixelFormatType_32BGRA)
            XCTAssertEqual(
                CVBufferCopyAttachment(converted, kCVImageBufferTransferFunctionKey, nil) as? String,
                kCVImageBufferTransferFunction_sRGB as String
            )

            CVPixelBufferLockBaseAddress(converted, .readOnly)
            CVPixelBufferLockBaseAddress(bgraRef, .readOnly)
            defer {
                CVPixelBufferUnlockBaseAddress(bgraRef, .readOnly)
                CVPixelBufferUnlockBaseAddress(converted, .readOnly)
            }
            let cPtr = CVPixelBufferGetBaseAddress(converted)!.assumingMemoryBound(to: UInt8.self)
            let rPtr = CVPixelBufferGetBaseAddress(bgraRef)!.assumingMemoryBound(to: UInt8.self)
            for ch in 0..<3 {
                XCTAssertLessThanOrEqual(abs(Int(cPtr[ch]) - Int(rPtr[ch])), 2,
                                         "\(name) channel \(ch) roundtrip mismatch: \(cPtr[ch]) vs \(rPtr[ch])")
            }
        }
    }

    private func renderDirectNV12(width w: Int, height h: Int, color: SIMD4<Float>) throws -> CVPixelBuffer {
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let renderer = try XCTUnwrap(MetalRoomOutput(width: w, height: h))
        let nv12PB = try makeNV12Buffer(width: w, height: h)
        let room = makeRGBImage(width: w, height: h) { _, _ in color }
        let empty = CIImage(color: .clear).cropped(to: extent)
        let black = CIImage(color: .black).cropped(to: extent)
        var inputs = BoundaryInputs(room: room, person: black, mask: empty, foreground: empty, history: empty)
        inputs.foregroundEmpty = true
        inputs.historyEmpty = true

        let sem = DispatchSemaphore(value: 0)
        var succeeded = false
        XCTAssertTrue(renderer.submit(inputs, into: nv12PB) { ok, _ in
            succeeded = ok
            sem.signal()
        })
        XCTAssertEqual(sem.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(succeeded)
        return nv12PB
    }

    @MainActor func testPreviewRendererDisplaysDirectNV12SampleBuffer() throws {
        _ = NSApplication.shared
        let w = 64, h = 36
        let nv12PB = try renderDirectNV12(width: w, height: h, color: linearColor(184, 130, 102))

        let fmt = try XCTUnwrap(VirtualCam.makeNV12FormatDescription(width: w, height: h))
        let future = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(seconds: 60, preferredTimescale: 600)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: future,
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        XCTAssertEqual(
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: nv12PB,
                                                     formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb),
            noErr
        )
        let sample = try XCTUnwrap(sb)

        let view = PreviewSurfaceView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }

        let videoRenderer = view.videoLayer.sampleBufferRenderer
        videoRenderer.enqueuePreview(sample)
        let deadline = Date(timeIntervalSinceNow: 1)
        while videoRenderer.displayedPixelBuffer() == nil && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        let shown = try XCTUnwrap(videoRenderer.displayedPixelBuffer())
        XCTAssertEqual(CVPixelBufferGetWidth(shown), w)
        XCTAssertEqual(CVPixelBufferGetHeight(shown), h)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(shown), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(videoRenderer.status, .rendering)
    }
}
