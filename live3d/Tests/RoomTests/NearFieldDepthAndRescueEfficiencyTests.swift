import Accelerate
import CoreML
import CoreVideo
import XCTest
@testable import LiveSplat

final class NearFieldDepthAndRescueEfficiencyTests: XCTestCase {
    private func makePixelBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        let status = CVPixelBufferCreate(nil, width, height, format, attrs as CFDictionary, &pb)
        return status == kCVReturnSuccess ? pb : nil
    }

    private func fillRect(_ buf: inout [UInt8], width: Int, height: Int,
                          x0: Int, y0: Int, x1: Int, y1: Int, value: UInt8) {
        for y in max(0, y0)...min(height - 1, y1) {
            let row = y * width
            for x in max(0, x0)...min(width - 1, x1) {
                buf[row + x] = value
            }
        }
    }

    func testHistogramQuartilesMatchSortedAcrossEdgeCases() {
        XCTAssertNil(ForegroundRescue.histogramQuartiles(histogram: [Int](repeating: 0, count: 256), totalCount: 0))

        func verify(_ values: [Int], bins: Int = 256, file: StaticString = #filePath, line: UInt = #line) {
            var hist = [Int](repeating: 0, count: bins)
            for v in values { hist[v] += 1 }
            let sorted = values.sorted()
            let expected25 = sorted[sorted.count / 4]
            let expected75 = sorted[min(sorted.count - 1, (sorted.count * 3) / 4)]
            guard let actual = ForegroundRescue.histogramQuartiles(histogram: hist, totalCount: values.count) else {
                XCTFail("Expected non-nil quartiles for n=\(values.count)", file: file, line: line)
                return
            }
            XCTAssertEqual(actual.q25, expected25, "q25 mismatch for n=\(values.count)", file: file, line: line)
            XCTAssertEqual(actual.q75, expected75, "q75 mismatch for n=\(values.count)", file: file, line: line)
        }

        // Sweep every n = 1...500 with deterministic mixed distributions.
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextRand(_ upper: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(upper))
        }

        for n in 1...500 {
            // Uniform across 0..<256
            let uniform = (0..<n).map { _ in nextRand(256) }
            verify(uniform)

            // Even-only x coordinates matching stride-2 scan
            let evenOnly = (0..<n).map { _ in (nextRand(128)) * 2 }
            verify(evenOnly)

            // All ties (min, mid, max bins)
            if n <= 64 || n % 17 == 0 {
                verify([Int](repeating: 0, count: n))
                verify([Int](repeating: 128, count: n))
                verify([Int](repeating: 255, count: n))
            }

            // Heavily skewed distributions (left-skewed and right-skewed)
            if n <= 64 || n % 11 == 0 {
                let leftSkewed = (0..<n).map { i in (i * 5 < n * 4) ? 12 : (12 + nextRand(244)) }
                verify(leftSkewed)
                let rightSkewed = (0..<n).map { i in (i * 5 < n * 4) ? 240 : nextRand(240) }
                verify(rightSkewed)
                let bimodal = (0..<n).map { i in (i % 4 == 0) ? 20 : 200 }
                verify(bimodal)
            }
        }

        // Larger 512-bin width (used in 512x512 native matte tests).
        let wide512 = (0..<333).map { _ in nextRand(256) * 2 }
        verify(wide512, bins: 512)
    }

    func testComposeDepthAnchoredPreservesMinPersonCountPredicate() {
        let w = 256, h = 256
        var person = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var depth = [Float](repeating: 0.10, count: w * h)

        // Exactly 31 sampled stride-2 pixels with personMask >= 220 (< 32 guard).
        for k in 0..<31 {
            let x = 20 + k * 2
            let y = 100
            person[y * w + x] = 255
            depth[y * w + x] = 0.50
        }
        // Bright near-field object right next to it must still yield 0 because n < 32.
        for y in 120...180 {
            for x in 100...160 {
                depth[y * w + x] = 0.95
                fgAlpha[y * w + x] = 255
                fgLabels[y * w + x] = 2
            }
        }

        let rescue = ForegroundRescue.composeDepthAnchoredRescueMask(
            fgAlpha: fgAlpha, labels: fgLabels, personMask: person, depth: depth,
            width: w, height: h, faceBox: nil
        )
        XCTAssertTrue(rescue.allSatisfy { $0 == 0 }, "n < 32 guard must return strictly all zeros")
    }

    func testNearestXIndexTablesMatchExactIntegerDivision() {
        let pairs: [(Int, Int)] = [
            (518, 256), (518, 518), (2016, 256), (2016, 512),
            (1920, 256), (1280, 256), (640, 256), (512, 256),
            (256, 256), (256, 512), (319, 256), (321, 256),
            (1, 256), (256, 1), (17, 13), (13, 17)
        ]
        var cache = ForegroundRescue.XIndexTableCache()
        for (sw, ow) in pairs {
            let expected = (0..<ow).map { x in min(sw - 1, (x * sw) / ow) }
            XCTAssertEqual(NearFieldDepth.nearestXIndices(sourceWidth: sw, outputWidth: ow), expected,
                           "NearFieldDepth table mismatch for (\(sw), \(ow))")
            XCTAssertEqual(ForegroundRescue.nearestXIndices(sourceWidth: sw, outputWidth: ow), expected,
                           "ForegroundRescue table mismatch for (\(sw), \(ow))")
            XCTAssertEqual(cache.table(sourceWidth: sw, outputWidth: ow), expected,
                           "Cache miss mismatch for (\(sw), \(ow))")
            XCTAssertEqual(cache.table(sourceWidth: sw, outputWidth: ow), expected,
                           "Cache hit mismatch for (\(sw), \(ow))")
        }
    }

    func testNearFieldDepthReadDisparityBitIdenticalAndCoWSafe() throws {
        let sw = 518, sh = 392, ow = 256, oh = 256

        // 1. Float16 depth buffer
        let pb16 = try XCTUnwrap(makePixelBuffer(width: sw, height: sh, format: kCVPixelFormatType_OneComponent16Half))
        CVPixelBufferLockBaseAddress(pb16, [])
        let base16 = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb16))
        let bpr16 = CVPixelBufferGetBytesPerRow(pb16)
        for y in 0..<sh {
            let row = base16.advanced(by: y * bpr16).assumingMemoryBound(to: Float16.self)
            for x in 0..<sw {
                row[x] = Float16(Float((x * 37 + y * 13) % 1024) / 1024.0)
            }
        }
        var expected16 = [Float](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let sy = min(sh - 1, (y * sh) / oh)
            let row = base16.advanced(by: sy * bpr16).assumingMemoryBound(to: Float16.self)
            for x in 0..<ow {
                let sx = min(sw - 1, (x * sw) / ow)
                expected16[y * ow + x] = Float(row[sx])
            }
        }
        CVPixelBufferUnlockBaseAddress(pb16, [])

        let xTable = NearFieldDepth.nearestXIndices(sourceWidth: sw, outputWidth: ow)
        var scratch: [Float] = []
        XCTAssertTrue(NearFieldDepth.readDisparity(pb16, outWidth: ow, outHeight: oh, xIndices: xTable, into: &scratch))
        XCTAssertEqual(scratch.map(\.bitPattern), expected16.map(\.bitPattern))
        let snapshot16 = scratch

        // 2. Float32 depth buffer reused into the same scratch while snapshot16 is still retained
        let pb32 = try XCTUnwrap(makePixelBuffer(width: sw, height: sh, format: kCVPixelFormatType_OneComponent32Float))
        CVPixelBufferLockBaseAddress(pb32, [])
        let base32 = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb32))
        let bpr32 = CVPixelBufferGetBytesPerRow(pb32)
        for y in 0..<sh {
            let row = base32.advanced(by: y * bpr32).assumingMemoryBound(to: Float.self)
            for x in 0..<sw {
                row[x] = Float((x * 19 + y * 29 + 7) % 4096) / 4096.0
            }
        }
        var expected32 = [Float](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let sy = min(sh - 1, (y * sh) / oh)
            let row = base32.advanced(by: sy * bpr32).assumingMemoryBound(to: Float.self)
            for x in 0..<ow {
                let sx = min(sw - 1, (x * sw) / ow)
                expected32[y * ow + x] = row[sx]
            }
        }
        CVPixelBufferUnlockBaseAddress(pb32, [])

        XCTAssertTrue(NearFieldDepth.readDisparity(pb32, outWidth: ow, outHeight: oh, xIndices: xTable, into: &scratch))
        XCTAssertEqual(scratch.map(\.bitPattern), expected32.map(\.bitPattern))
        XCTAssertEqual(snapshot16.map(\.bitPattern), expected16.map(\.bitPattern),
                       "Retained snapshot must remain untouched when scratch is reused")
    }

    func testForegroundRescueResamplersMatchDirectDivisionBitForBit() throws {
        let sw = 640, sh = 360, ow = 256, oh = 256

        // 1. OneComponent8 personMask downsample
        let pb8 = try XCTUnwrap(makePixelBuffer(width: sw, height: sh, format: kCVPixelFormatType_OneComponent8))
        CVPixelBufferLockBaseAddress(pb8, [])
        let base8 = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb8)?.assumingMemoryBound(to: UInt8.self))
        let bpr8 = CVPixelBufferGetBytesPerRow(pb8)
        for y in 0..<sh {
            let row = base8.advanced(by: y * bpr8)
            for x in 0..<sw {
                row[x] = UInt8((x * 7 + y * 11 + 3) & 0xFF)
            }
        }
        var expected8 = [UInt8](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let sy = min(sh - 1, (y * sh) / oh)
            let row = base8.advanced(by: sy * bpr8)
            for x in 0..<ow {
                let sx = min(sw - 1, (x * sw) / ow)
                expected8[y * ow + x] = row[sx]
            }
        }
        CVPixelBufferUnlockBaseAddress(pb8, [])

        var cache = ForegroundRescue.XIndexTableCache()
        var outBuf = [UInt8](repeating: 99, count: ow * oh)
        ForegroundRescue.downsamplePersonMask(pb8, width: ow, height: oh, xTableCache: &cache, into: &outBuf)
        XCTAssertEqual(outBuf, expected8)

        // 2. OneComponent32Float alpha read
        let pbF = try XCTUnwrap(makePixelBuffer(width: sw, height: sh, format: kCVPixelFormatType_OneComponent32Float))
        CVPixelBufferLockBaseAddress(pbF, [])
        let baseF = try XCTUnwrap(CVPixelBufferGetBaseAddress(pbF))
        let bprF = CVPixelBufferGetBytesPerRow(pbF)
        for y in 0..<sh {
            let row = baseF.advanced(by: y * bprF).assumingMemoryBound(to: Float.self)
            for x in 0..<sw {
                row[x] = Float((x * 5 + y * 17) % 300 - 20) / 255.0
            }
        }
        var expectedF = [UInt8](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let sy = min(sh - 1, (y * sh) / oh)
            let row = baseF.advanced(by: sy * bprF).assumingMemoryBound(to: Float.self)
            for x in 0..<ow {
                let sx = min(sw - 1, (x * sw) / ow)
                let v = row[sx]
                expectedF[y * ow + x] = v <= 0 ? 0 : (v >= 1 ? 255 : UInt8(v * 255.0 + 0.5))
            }
        }
        CVPixelBufferUnlockBaseAddress(pbF, [])

        ForegroundRescue.readAlphaAsUInt8(pbF, width: ow, height: oh, xTableCache: &cache, into: &outBuf)
        XCTAssertEqual(outBuf, expectedF)

        // 3. OneComponent8 alpha read reusing same buffer
        ForegroundRescue.readAlphaAsUInt8(pb8, width: ow, height: oh, xTableCache: &cache, into: &outBuf)
        XCTAssertEqual(outBuf, expected8)

        // 4. Unsupported format must cleanly zero reused buffer (no stale pixels)
        let pbBGRA = try XCTUnwrap(makePixelBuffer(width: 64, height: 64, format: kCVPixelFormatType_32BGRA))
        ForegroundRescue.readAlphaAsUInt8(pbBGRA, width: ow, height: oh, xTableCache: &cache, into: &outBuf)
        XCTAssertTrue(outBuf.allSatisfy { $0 == 0 })

        // 5. downsampleUInt8
        let src512 = (0..<(512 * 512)).map { UInt8(($0 * 13 + 5) & 0xFF) }
        var expectedDown = [UInt8](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let sy = min(511, (y * 512) / oh)
            for x in 0..<ow {
                let sx = min(511, (x * 512) / ow)
                expectedDown[y * ow + x] = src512[sy * 512 + sx]
            }
        }
        ForegroundRescue.downsampleUInt8(src512, srcW: 512, srcH: 512, dstW: ow, dstH: oh,
                                         xTableCache: &cache, into: &outBuf)
        XCTAssertEqual(outBuf, expectedDown)
    }

    func testComposeScratchReuseProducesBitIdenticalResultsAcrossDiverseFrames() {
        struct FrameInput {
            let name: String
            let width: Int
            let height: Int
            let fgAlpha: [UInt8]
            let labels: [UInt8]
            let personMask: [UInt8]
            let depth: [Float]
            let faceBox: CGRect?
        }

        let w = 256, h = 256
        let faceBox = CGRect(x: 0.40, y: 0.56, width: 0.20, height: 0.22)

        // Frame 1: Held mug touching bottom + chair behind shoulder
        var f1Person = [UInt8](repeating: 0, count: w * h)
        var f1Labels = [UInt8](repeating: 0, count: w * h)
        var f1Alpha = [UInt8](repeating: 0, count: w * h)
        var f1Depth = [Float](repeating: 0.12, count: w * h)
        fillRect(&f1Person, width: w, height: h, x0: 102, y0: 56, x1: 154, y1: 112, value: 255)
        fillRect(&f1Person, width: w, height: h, x0: 76, y0: 112, x1: 180, y1: 255, value: 255)
        for y in 56...255 {
            for x in 76...180 where f1Person[y * w + x] > 0 { f1Depth[y * w + x] = 0.52 }
        }
        fillRect(&f1Person, width: w, height: h, x0: 96, y0: 170, x1: 170, y1: 255, value: 0)
        for y in 170...255 {
            for x in 96...170 {
                f1Depth[y * w + x] = 0.92
                f1Labels[y * w + x] = 2
                f1Alpha[y * w + x] = 255
            }
        }
        for y in 120...245 {
            for x in 32...75 {
                f1Depth[y * w + x] = 0.38
                f1Labels[y * w + x] = 1
                f1Alpha[y * w + x] = 255
            }
        }

        // Frame 2: Over-ear headphones + enclosed face hole
        var f2Person = [UInt8](repeating: 0, count: w * h)
        var f2Labels = [UInt8](repeating: 0, count: w * h)
        var f2Alpha = [UInt8](repeating: 0, count: w * h)
        var f2Depth = [Float](repeating: 0.10, count: w * h)
        fillRect(&f2Person, width: w, height: h, x0: 102, y0: 56, x1: 154, y1: 112, value: 255)
        fillRect(&f2Person, width: w, height: h, x0: 76, y0: 112, x1: 180, y1: 255, value: 255)
        fillRect(&f2Person, width: w, height: h, x0: 120, y0: 78, x1: 128, y1: 86, value: 70)
        for y in 40...255 {
            for x in 76...180 { f2Depth[y * w + x] = 0.55 }
        }
        fillRect(&f2Alpha, width: w, height: h, x0: 84, y0: 66, x1: 101, y1: 102, value: 255)
        fillRect(&f2Alpha, width: w, height: h, x0: 155, y0: 66, x1: 172, y1: 102, value: 255)
        fillRect(&f2Labels, width: w, height: h, x0: 84, y0: 66, x1: 172, y1: 102, value: 1)

        // Frame 3: Ultra-near bombilla straw protrusion
        var f3Person = [UInt8](repeating: 0, count: w * h)
        let f3Labels = [UInt8](repeating: 0, count: w * h)
        let f3Alpha = [UInt8](repeating: 0, count: w * h)
        var f3Depth = [Float](repeating: 0.02, count: w * h)
        fillRect(&f3Person, width: w, height: h, x0: 96, y0: 64, x1: 148, y1: 128, value: 255)
        fillRect(&f3Person, width: w, height: h, x0: 70, y0: 128, x1: 185, y1: 255, value: 255)
        for y in 64...255 {
            for x in 70...185 where f3Person[y * w + x] > 0 { f3Depth[y * w + x] = 0.14 }
        }
        fillRect(&f3Person, width: w, height: h, x0: 196, y0: 165, x1: 244, y1: 235, value: 255)
        for y in 165...235 {
            for x in 196...244 { f3Depth[y * w + x] = 0.88 }
        }
        for y in 127..<165 {
            for x in 208...211 { f3Depth[y * w + x] = 0.68 }
        }

        // Frame 4: Clean person + open spread-finger hand (Rule 4: strictly 0 pixels!)
        var f4Person = [UInt8](repeating: 0, count: w * h)
        fillRect(&f4Person, width: w, height: h, x0: 64, y0: 58, x1: 110, y1: 114, value: 255)
        fillRect(&f4Person, width: w, height: h, x0: 40, y0: 114, x1: 140, y1: 255, value: 255)
        fillRect(&f4Person, width: w, height: h, x0: 148, y0: 155, x1: 210, y1: 215, value: 255)
        for f in 0..<4 {
            let fx = 148 + f * 16
            fillRect(&f4Person, width: w, height: h, x0: fx, y0: 115, x1: fx + 9, y1: 155, value: 255)
        }
        var f4Alpha = f4Person
        var f4Depth = [Float](repeating: 0.12, count: w * h)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                f4Alpha[i] = max(f4Person[i], f4Person[i - 1], f4Person[i + 1], f4Person[i - w], f4Person[i + w])
                if f4Alpha[i] > 0 { f4Depth[i] = 0.58 }
            }
        }
        let f4Labels = f4Alpha.map { $0 > 0 ? UInt8(1) : UInt8(0) }

        // Frame 5: Empty frame (< 32 person pixels)
        let f5Zeros = [UInt8](repeating: 0, count: w * h)
        let f5Depth = [Float](repeating: 0.5, count: w * h)

        let sequence: [FrameInput] = [
            FrameInput(name: "empty-first", width: w, height: h, fgAlpha: f5Zeros, labels: f5Zeros,
                       personMask: f5Zeros, depth: f5Depth, faceBox: nil),
            FrameInput(name: "held-mug", width: w, height: h, fgAlpha: f1Alpha, labels: f1Labels,
                       personMask: f1Person, depth: f1Depth, faceBox: faceBox),
            FrameInput(name: "headphones-and-face-hole", width: w, height: h, fgAlpha: f2Alpha, labels: f2Labels,
                       personMask: f2Person, depth: f2Depth, faceBox: faceBox),
            FrameInput(name: "bombilla-straw", width: w, height: h, fgAlpha: f3Alpha, labels: f3Labels,
                       personMask: f3Person, depth: f3Depth, faceBox: CGRect(x: 0.38, y: 0.50, width: 0.20, height: 0.25)),
            FrameInput(name: "rule4-open-hand-after-heavy-rescue", width: w, height: h, fgAlpha: f4Alpha, labels: f4Labels,
                       personMask: f4Person, depth: f4Depth, faceBox: CGRect(x: 0.25, y: 0.55, width: 0.18, height: 0.22)),
            FrameInput(name: "empty-after-rescue", width: w, height: h, fgAlpha: f5Zeros, labels: f5Zeros,
                       personMask: f5Zeros, depth: f5Depth, faceBox: nil),
            FrameInput(name: "held-mug-repeat", width: w, height: h, fgAlpha: f1Alpha, labels: f1Labels,
                       personMask: f1Person, depth: f1Depth, faceBox: faceBox)
        ]

        var reusedScratch = ForegroundRescue.ComposeScratch()
        for frame in sequence {
            let fresh = ForegroundRescue.composeDepthAnchoredRescueMask(
                fgAlpha: frame.fgAlpha, labels: frame.labels, personMask: frame.personMask, depth: frame.depth,
                width: frame.width, height: frame.height, faceBox: frame.faceBox
            )
            ForegroundRescue.composeDepthAnchoredRescueMask(
                fgAlpha: frame.fgAlpha, labels: frame.labels, personMask: frame.personMask, depth: frame.depth,
                width: frame.width, height: frame.height, faceBox: frame.faceBox,
                scratch: &reusedScratch
            )
            XCTAssertEqual(reusedScratch.out, fresh,
                           "Reused ComposeScratch diverged from fresh run on frame '\(frame.name)'")
            if frame.name == "rule4-open-hand-after-heavy-rescue" {
                XCTAssertEqual(reusedScratch.out.filter { $0 != 0 }.count, 0,
                               "Rule 4: zero rescue pixels on open hand even after heavy rescue frames")
            }
        }
    }

    func testNearFieldDepthOutputBackingMatchesUnbackedPredictionWhenModelConfigured() throws {
        guard let modelPath = ProcessInfo.processInfo.environment["DEPTH_MODEL"],
              !modelPath.isEmpty,
              FileManager.default.fileExists(atPath: modelPath) else {
            return
        }

        let depth = NearFieldDepth(mode: .on, computeMode: .gpu)
        depth.load(wait: true)
        XCTAssertTrue(depth.ready, "NearFieldDepth should load when DEPTH_MODEL is valid")

        let camA = try XCTUnwrap(makePixelBuffer(width: 640, height: 360, format: kCVPixelFormatType_32BGRA))
        let camB = try XCTUnwrap(makePixelBuffer(width: 640, height: 360, format: kCVPixelFormatType_32BGRA))
        func fillCamera(_ pb: CVPixelBuffer, seed: Int) {
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<360 {
                let row = base.advanced(by: y * bpr)
                for x in 0..<640 {
                    row[x * 4 + 0] = UInt8((x + seed * 17) & 0xFF)
                    row[x * 4 + 1] = UInt8((y + seed * 31) & 0xFF)
                    row[x * 4 + 2] = UInt8(((x ^ y) + seed * 53) & 0xFF)
                    row[x * 4 + 3] = 255
                }
            }
        }
        fillCamera(camA, seed: 1)
        fillCamera(camB, seed: 2)

        let resA1 = try XCTUnwrap(depth.predict(camera: camA, outWidth: 256, outHeight: 256))
        XCTAssertTrue(depth.isUsingOutputBacking, "Core ML outputBackings must stay active for DepthAnythingV2SmallF16")
        let snapshotA1 = resA1.map(\.bitPattern)

        do {
            let coldDepth = NearFieldDepth(mode: .gated, computeMode: .gpu, skipBlankWarmup: true)
            coldDepth.load(wait: true)
            let coldA = try XCTUnwrap(coldDepth.predict(camera: camA, outWidth: 256, outHeight: 256))
            XCTAssertEqual(coldA.map(\.bitPattern), snapshotA1, "First real prediction must match with blank warm-up skipped")
        }

        let resB = try XCTUnwrap(depth.predict(camera: camB, outWidth: 256, outHeight: 256))
        XCTAssertEqual(resA1.map(\.bitPattern), snapshotA1, "Double-buffered output must not alias prior frame")
        XCTAssertNotEqual(resB.map(\.bitPattern), snapshotA1, "Distinct camera frames must produce distinct depth")

        let resA2 = try XCTUnwrap(depth.predict(camera: camA, outWidth: 256, outHeight: 256))
        XCTAssertEqual(resA2.map(\.bitPattern), snapshotA1, "Repeated prediction on same frame must be bit-identical")

        // Compare against unbacked Core ML prediction on the exact same vImage-resized input.
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndGPU
        let refModel = try MLModel(contentsOf: URL(fileURLWithPath: modelPath), configuration: cfg)
        let scaled = try XCTUnwrap(makePixelBuffer(width: NearFieldDepth.inputWidth, height: NearFieldDepth.inputHeight,
                                                   format: kCVPixelFormatType_32BGRA))
        CVPixelBufferLockBaseAddress(camA, .readOnly)
        CVPixelBufferLockBaseAddress(scaled, [])
        var srcBuf = vImage_Buffer(
            data: CVPixelBufferGetBaseAddress(camA),
            height: 360, width: 640, rowBytes: CVPixelBufferGetBytesPerRow(camA)
        )
        var dstBuf = vImage_Buffer(
            data: CVPixelBufferGetBaseAddress(scaled),
            height: vImagePixelCount(NearFieldDepth.inputHeight),
            width: vImagePixelCount(NearFieldDepth.inputWidth),
            rowBytes: CVPixelBufferGetBytesPerRow(scaled)
        )
        XCTAssertEqual(vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags)), kvImageNoError)
        CVPixelBufferUnlockBaseAddress(scaled, [])
        CVPixelBufferUnlockBaseAddress(camA, .readOnly)

        let refOut = try refModel.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: scaled)
        ]))
        let refPB = try XCTUnwrap(refOut.featureValue(for: "depth")?.imageBufferValue)
        let refDisparity = try XCTUnwrap(NearFieldDepth.readDisparity(refPB, outWidth: 256, outHeight: 256))
        XCTAssertEqual(resA1.map(\.bitPattern), refDisparity.map(\.bitPattern),
                       "Backed prediction must be 100% bit-identical to unbacked Core ML prediction")
    }

    func testComposeSyncReusesScratchWithoutExclusivityConflict() throws {
        let rescue = ForegroundRescue(mode: .on, computeMode: .gpu)
        let maskPB = try XCTUnwrap(makePixelBuffer(width: 512, height: 512, format: kCVPixelFormatType_OneComponent8))
        CVPixelBufferLockBaseAddress(maskPB, [])
        if let base = CVPixelBufferGetBaseAddress(maskPB)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(maskPB)
            for y in 0..<512 {
                let row = base.advanced(by: y * bpr)
                for x in 0..<512 {
                    let inTorso = x >= 150 && x <= 360 && y >= 120 && y <= 500
                    row[x] = inTorso ? 255 : 0
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(maskPB, [])
        let depthMap = [Float](repeating: 0.25, count: ForegroundRescue.depthWorkWidth * ForegroundRescue.depthWorkHeight)
        let face = CGRect(x: 0.42, y: 0.20, width: 0.16, height: 0.22)
        for step in 0..<3 {
            let state = rescue.composeSync(personMask: maskPB, depth: depthMap, faceBox: face, at: Double(step) * 0.033)
            XCTAssertNil(state, "Clean person without held object must stay nil on composeSync step \(step)")
        }
    }
}
