import CoreImage
import XCTest
@testable import LiveSplat

final class CameraToneOpeningTests: XCTestCase {
    func testLateralOpeningNeedsOneClearSideAndStableExposure() {
        let base = camera()
        var codes = [UInt8](repeating: 175, count: base.codes.count)
        for column in [0, 30] {
            for row in 0..<12 {
                let start = row * 32 + column
                codes[start] = 245
                codes[start + 1] = 245
            }
            let sample = CaptureLuma.Sample(codes: codes, matte: base.matte, sRGB: true)
            var reading = CameraToneOpening()
            reading.observe(sample, metadata: [:], at: 0)
            XCTAssertEqual(reading.lateralOpening, column == 0)
            XCTAssertFalse(reading.validFrame)
            let empty = CaptureLuma.Sample(codes: codes, matte: Array(repeating: 0, count: codes.count), sRGB: true)
            var waiting = CameraToneOpening()
            waiting.observe(empty, metadata: [:], at: 0)
            XCTAssertEqual(waiting.lateralOpening, column == 0)
            XCTAssertFalse(waiting.validFrame)
            XCTAssertFalse(waiting.admitsCheeks)
            reading.observe(sample, metadata: ["AWBStable": 0], at: 0.05)
            XCTAssertFalse(reading.lateralOpening)
        }
    }

    func testWindowCanBeLocatedWhileAWBIsSettlingWithoutAdmittingColor() {
        var opening = CameraToneOpening()
        let base = camera()
        var codes = base.codes
        for row in 0..<12 {
            codes[row * 32] = 241
            codes[row * 32 + 1] = 241
        }
        let sample = CaptureLuma.Sample(codes: codes, matte: base.matte, sRGB: true)
        opening.observe(sample, metadata: ["AWBStable": 0], at: 0)
        XCTAssertTrue(opening.brightOpening(onRight: false))
        XCTAssertFalse(opening.brightOpening(onRight: true))
        XCTAssertFalse(opening.validFrame)
        opening.observe(sample, metadata: ["AEAverage": 20, "AETarget": 200], at: 0.1)
        XCTAssertFalse(opening.brightOpening(onRight: false))
        opening.suspend()
        XCTAssertFalse(opening.brightOpening(onRight: false))
    }

    private func camera(shift: Int = 0, left: Int = 10, dark: Bool = false) -> CaptureLuma.Sample {
        var codes = [UInt8](), mask = [UInt8]()
        for y in 0..<18 {
            for x in 0..<32 {
                codes.append(dark ? 1 : UInt8(((x+shift)/4) % 2 == 0 ? 75 : 134))
                mask.append((left..<(left+10)).contains(x) && y > 3 ? 255 : 0)
            }
        }
        return .init(codes: codes, matte: mask, sRGB: false, knownTransfer: false)
    }

    func testHardwareRampAndUnstableGainCannotAdmitAFrame() {
        var opening = CameraToneOpening()
        for i in 0..<90 {
            let meta = ["AEAverage": i < 40 ? 20.0 : 200.0, "AETarget": 200,
                        "AGC": i.isMultiple(of: 2) ? 256.0 : 2048.0]
            opening.observe(camera(), metadata: meta, at: Double(i)/30)
            XCTAssertFalse(opening.settled)
        }
        for i in 90...125 {
            opening.observe(camera(), metadata: ["AEAverage": 200,"AETarget": 200,"AGC": 2048], at: Double(i)/30)
        }
        XCTAssertTrue(opening.validFrame)
        opening.observe(camera(dark: true), metadata: ["AEAverage": 20,"AETarget": 200,"AGC": 256], at: 4.2)
        XCTAssertFalse(opening.settled)
        XCTAssertFalse(opening.validFrame)
    }

    func testFlatPairsCanStartBeforeSilhouetteSettlesButNeverDuringHardwareRamps() {
        var opening = CameraToneOpening()
        let steady = ["AEAverage": 200.0, "AETarget": 200, "AGC": 256]
        opening.observe(camera(), metadata: steady, at: 0)
        opening.observe(camera(), metadata: steady, at: 0.04)
        XCTAssertTrue(opening.admitsStartupPair)
        XCTAssertFalse(opening.validFrame)
        opening.observe(camera(), metadata: steady.merging(["AWBStable":0]) { _,new in new }, at: 0.08)
        XCTAssertFalse(opening.admitsStartupPair)
        opening.observe(camera(), metadata: ["AEAverage": 40,"AETarget": 200], at: 0.12)
        XCTAssertFalse(opening.admitsStartupPair)
    }

    func testBackgroundGrainRequiresStablePairsWithoutOpeningToneOrFaceReads() {
        let steady = ["AEAverage": 200.0, "AETarget": 200, "AGC": 256]
        func empty(_ shift: Int = 0) -> CaptureLuma.Sample {
            let sample = camera(shift: shift)
            return .init(codes: sample.codes, matte: Array(repeating: 0, count: sample.codes.count), sRGB: false)
        }
        var opening = CameraToneOpening()
        opening.observe(empty(), metadata: steady, at: 0)
        XCTAssertFalse(opening.admitsBackgroundGrain)
        opening.observe(empty(), metadata: steady, at: 0.04)
        XCTAssertTrue(opening.admitsBackgroundGrain)
        XCTAssertFalse(opening.validFrame)
        XCTAssertFalse(opening.admitsStartupPair)
        XCTAssertFalse(opening.admitsCheeks)
        XCTAssertFalse(opening.settled)
        opening.observe(empty(4), metadata: steady, at: 0.08)
        XCTAssertFalse(opening.admitsBackgroundGrain, "A pan can retain the same histogram")
        opening.observe(empty(4), metadata: steady, at: 0.12)
        XCTAssertTrue(opening.admitsBackgroundGrain)
        opening.observe(empty(4), metadata: ["AEAverage": 100, "AETarget": 200, "AGC": 256], at: 0.16)
        XCTAssertFalse(opening.admitsBackgroundGrain)
        opening.observe(empty(4), metadata: steady, at: 0.20)
        XCTAssertFalse(opening.admitsBackgroundGrain, "A pair cannot cross an AE excursion")
        opening.observe(empty(4), metadata: steady, at: 0.24)
        XCTAssertTrue(opening.admitsBackgroundGrain)
        opening.observe(empty(4), metadata: ["AWBStable": 0, "AGC": 256], at: 0.28)
        XCTAssertFalse(opening.admitsBackgroundGrain)
        opening.observe(empty(4), metadata: steady, at: 0.32)
        XCTAssertFalse(opening.admitsBackgroundGrain, "A pair cannot cross an AWB excursion")
        opening.observe(empty(4), metadata: steady, at: 0.36)
        XCTAssertTrue(opening.admitsBackgroundGrain)
        opening.observe(empty(4), metadata: ["AGC": 512], at: 0.40)
        XCTAssertFalse(opening.admitsBackgroundGrain)
        opening.observe(camera(shift: 4), metadata: steady, at: 0.44)
        XCTAssertFalse(opening.admitsBackgroundGrain, "An opaque presenter uses normal admission")
    }

    func testSilhouetteChangesAllowCheeksOnlyAfterSettlingWithStableHardware() {
        var opening = CameraToneOpening()
        let steady = ["AEAverage": 200.0, "AETarget": 200, "AGC": 256]
        opening.observe(camera(), metadata: steady, at: 0)
        opening.observe(camera(left: 2), metadata: steady, at: 0.04)
        XCTAssertFalse(opening.admitsCheeks)
        for i in 2...40 { opening.observe(camera(), metadata: steady, at: Double(i)/30) }
        XCTAssertTrue(opening.validFrame)
        // The wall repeats every eight columns. Keep its histogram identical.
        opening.observe(camera(left: 2), metadata: steady, at: 1.4)
        XCTAssertTrue(opening.admitsCheeks)
        XCTAssertFalse(opening.validFrame)
        opening.observe(camera(left: 2), metadata: ["AWBStable": 0], at: 1.45)
        XCTAssertFalse(opening.admitsCheeks)
        opening.observe(camera(), metadata: ["AEAverage": 100, "AETarget": 200], at: 1.5)
        XCTAssertFalse(opening.admitsCheeks)
        opening.suspend()
        opening.observe(camera(), metadata: steady, at: 3)
        opening.observe(camera(left: 2), metadata: steady, at: 3.04)
        XCTAssertFalse(opening.admitsCheeks)
    }

    func testOurOwnStopKeepsWhatWasSettledThroughTheExposureRamp() {
        var opening = CameraToneOpening()
        let steady = ["AEAverage": 200.0, "AETarget": 200, "AGC": 2048]
        for i in 0..<45 { opening.observe(camera(), metadata: steady, at: Double(i)/30) }
        XCTAssertTrue(opening.settled)
        opening.suspend()
        XCTAssertTrue(opening.settled)
        XCTAssertFalse(opening.validFrame)
        // 40 s later the camera opens dark and ramps up: held, but nothing new is admitted.
        for i in 0..<12 {
            opening.observe(camera(dark: i < 4), metadata: ["AEAverage": i < 8 ? 12.0 : 200, "AETarget": 200, "AGC": 256], at: 41.5 + Double(i)/30)
            XCTAssertTrue(opening.settled)
            XCTAssertFalse(opening.validFrame)
        }
        for i in 12..<60 { opening.observe(camera(), metadata: steady, at: 41.5 + Double(i)/30) }
        XCTAssertTrue(opening.validFrame)
        // Steady again: an unannounced hardware restart discards as before.
        opening.observe(camera(dark: true), metadata: ["AEAverage": 20, "AETarget": 200, "AGC": 256], at: 43.6)
        XCTAssertFalse(opening.settled)
    }

    func testAStopBeforeSettlingKeepsNothing() {
        var opening = CameraToneOpening()
        opening.observe(camera(), metadata: [:], at: 0)
        opening.suspend()
        XCTAssertFalse(opening.settled)
        XCTAssertEqual(opening.reason, "opening")
    }

    func testFallbackRequiresResolvedSignalStableMaskAndStationaryBackgroundRays() {
        var opening = CameraToneOpening()
        for i in 0..<50 {
            opening.observe(camera(dark: true), metadata: [:], at: Double(i)/30)
            XCTAssertFalse(opening.settled)
        }
        for i in 50..<115 {
            opening.observe(camera(left: i.isMultiple(of: 2) ? 2 : 18), metadata: [:], at: Double(i)/30)
            XCTAssertFalse(opening.settled)
        }
        for i in 115..<170 {
            opening.observe(camera(shift: i.isMultiple(of: 2) ? 0 : 4), metadata: [:], at: Double(i)/30)
            XCTAssertFalse(opening.settled)
        }
        for i in 170...205 { opening.observe(camera(), metadata: [:], at: Double(i)/30) }
        XCTAssertTrue(opening.validFrame)
        opening.observe(camera(shift: 4), metadata: [:], at: 6.9)
        XCTAssertFalse(opening.validFrame)
        XCTAssertTrue(opening.settled)
        opening.observe(camera(), metadata: [:], at: 15)
        XCTAssertFalse(opening.settled)
    }

    func testFiveStartsWithDifferentOpeningFramesKeepTheRoomPercentiles() throws {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])
        func patch(_ offset: Float) throws -> DarkMaterial {
            try XCTUnwrap(DarkMaterial(levels: (0..<1024).map { (offset+Float($0%8))/255 }))
        }
        for level: Float in [7, 18, 25] {
            let pixels = (0..<1000).map { i -> SIMD4<Float> in
                let y = (i < 100 ? level + Float(i%8) : 110 + Float(i%72))/255
                return SIMD4(y,y,y,1)
            }
            let input = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: 16000,
                                size: CGSize(width:1000,height:1), format:.RGBAf, colorSpace:srgb)
            var p1 = [Float](), p50 = [Float]()
            for start in 0..<5 {
                var gate = CameraToneOpening(), tone = RoomTone(), garment = DarkMaterial.Opening()
                let material = try patch(level), unstable = try patch(0)
                let shirts = try [patch(2), patch(2.5), patch(3)]
                for i in 0..<120 {
                    let ramp = i < 7+3*start
                    let meta = start.isMultiple(of:2) ? ["AEAverage": ramp ? 20.0:200,"AETarget":200,"AGC":ramp ? 256:2048] : [:]
                    gate.observe(camera(dark:ramp), metadata:meta, at:Double(i)/30)
                    if gate.validFrame, i.isMultiple(of:6) {
                        garment.observe(ramp ? unstable : shirts[(i/6+start)%shirts.count])
                        tone.observeBlack(presenter:garment.accepted, material:material)
                    }
                    if ramp { XCTAssertEqual(tone.value.source,.zero) }
                }
                XCTAssertTrue(gate.validFrame)
                XCTAssertNotNil(garment.accepted)
                var output = pixels
                context.render(tone.apply(input), toBitmap:&output, rowBytes:16000, bounds:input.extent, format:.RGBAf, colorSpace:srgb)
                let ordered = output.map { $0.x*255 }.sorted()
                p1.append(ordered[10]); p50.append(ordered[500])
            }
            XCTAssertLessThanOrEqual(try XCTUnwrap(p1.max()) - XCTUnwrap(p1.min()), 2)
            XCTAssertLessThanOrEqual(try XCTUnwrap(p50.max()) - XCTUnwrap(p50.min()), 2)
        }
    }

    func testNoiseRequiresIndependentFlatPairsAtTheReportedGain() {
        let width = 1280, height = 720, size = CGSize(width: width, height: height)
        let bounds = CGRect(origin:.zero,size:size)
        let color = CGColorSpace(name:CGColorSpace.sRGB)!
        func noiseFrame(_ seed: UInt64) -> CIImage {
            var rng = SeededGenerator(seed), bytes = [UInt8](repeating:255,count:width*height*4)
            for i in stride(from:0,to:bytes.count,by:4) {
                let v = UInt8(112 + (rng.next() >> 32) % 5)
                bytes[i] = v; bytes[i+1] = v; bytes[i+2] = v
            }
            return CIImage(bitmapData:Data(bytes),bytesPerRow:width*4,size:size,format:.RGBA8,colorSpace:color)
        }
        let frames = [noiseFrame(1),noiseFrame(2)]
        let room = CIImage(color:CIColor(red:0.4,green:0.4,blue:0.4)).cropped(to:bounds)
        let mask = CIImage(color:.white).cropped(to:CGRect(x:500,y:100,width:250,height:500))
            .composited(over:CIImage(color:.black).cropped(to:bounds))
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])
        var grain = CameraGrain()
        func feed(_ i: Int, _ valid: Bool, _ gain: Double?) {
            _ = grain.apply(to:room,camera:frames[i%2],people:mask,frame:i,vignette:0,protectToe:true,
                            valid:valid,reportedGain:gain,context:context)
        }
        // A zero-amplitude atlas must represent 0.5 in the shader's linear
        // space. Display-sRGB 0.5 used to subtract about ten output codes.
        let untouched = grain.apply(to:room,camera:frames[0],people:mask,frame:0,vignette:0,protectToe:true,
                                    valid:false,reportedGain:nil,captureAtlas:true,context:context)
        func pixel(_ image: CIImage, _ space: CGColorSpace) -> SIMD4<Float> {
            var result = SIMD4<Float>.zero
            context.render(image,toBitmap:&result,rowBytes:16,bounds:CGRect(x:0,y:0,width:1,height:1),
                           format:.RGBAf,colorSpace:space)
            return result
        }
        let linear = CGColorSpace(name:CGColorSpace.linearSRGB)!
        XCTAssertEqual(pixel(grain.atlas!.current,linear).x,0.5,accuracy:0.0001)
        XCTAssertEqual(pixel(untouched,color).x,pixel(room,color).x,accuracy:0.5/255)
        for i in 0..<20 { feed(i,false,800) }
        XCTAssertEqual(grain.source,"neutral")
        XCTAssertEqual(grain.rms,0)
        // Re-rendering one identical exposure supplies no temporal noise evidence.
        for i in 20..<36 {
            _ = grain.apply(to:room,camera:frames[0],people:mask,frame:i,vignette:0,protectToe:true,
                            valid:true,reportedGain:800,context:context)
        }
        XCTAssertEqual(grain.source,"neutral", "Re-rendering one exposure supplies no temporal noise evidence")
        // Independent flat pairs calibrate cleanly even without vendor AGC/ISO (USB webcams / OBS).
        var usbGrain = CameraGrain()
        for i in 0..<20 {
            _ = usbGrain.apply(to:room,camera:frames[i%2],people:mask,frame:i,vignette:0,protectToe:true,
                               valid:true,reportedGain:nil,context:context)
        }
        XCTAssertEqual(usbGrain.source,"settled-flat-pairs")
        XCTAssertGreaterThan(usbGrain.rms,0.3)
        // The background-only gate can seed an atlas while tone still awaits a person.
        let plate = camera()
        let empty = CaptureLuma.Sample(codes: plate.codes, matte: Array(repeating: 0, count: plate.codes.count), sRGB: true)
        let emptyMask = CIImage(color: .black).cropped(to: bounds)
        var opening = CameraToneOpening()
        var background = CameraGrain()
        for i in 0..<18 {
            opening.observe(empty, metadata: ["AGC": 800], at: Double(i) / 30)
            _ = background.apply(to: room, camera: frames[i % 2], people: emptyMask, frame: i,
                                 vignette: 0, protectToe: true, valid: false, reportedGain: opening.gain,
                                 context: context, settled: false, provisionalBackground: opening.admitsBackgroundGrain)
        }
        XCTAssertFalse(opening.settled)
        XCTAssertGreaterThan(background.appliedRMS, 0.3)
        // Settled pairs with reported gain calibrate and stay smooth across gain changes.
        for i in 36..<65 { feed(i,true,800) }
        XCTAssertEqual(grain.source,"settled-flat-pairs")
        XCTAssertGreaterThan(grain.rms,0.3)
        XCTAssertLessThan(grain.rms,3)
        let accepted = grain.rms
        // A new stage starts counting frames at zero on the same capture.
        var replacement = grain
        replacement.rebaseFrame()
        XCTAssertEqual(replacement.rms, accepted)
        for i in 0..<12 {
            _ = replacement.apply(to: room, camera: frames[i%2], people: mask, frame: i, vignette: 0,
                                  protectToe: true, valid: false, reportedGain: 3200, context: context)
            XCTAssertEqual(replacement.rms, accepted)
        }
        for i in 65..<80 { feed(i,false,800) }
        XCTAssertEqual(grain.rms,accepted)
        // Minor AE breathing (~10% gain nudge) and larger AE steps must not flash grain to zero.
        feed(80, false, 880)
        XCTAssertEqual(grain.rms, accepted)
        XCTAssertEqual(grain.source, "settled-flat-pairs")
        feed(81, false, 1600)
        XCTAssertEqual(grain.rms, accepted)
        XCTAssertEqual(grain.source, "settled-flat-pairs")
    }

    func testGrainSamplesNativePatchesInTheRightThirdOf1080p() {
        let width = 1920, height = 1080
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func frame(_ seed: UInt64) -> CIImage {
            var rng = SeededGenerator(seed)
            var data = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 1280..<width {
                    let level = UInt8(110 + rng.next() % 7)
                    let i = (y * width + x) * 4
                    data[i] = level
                    data[i + 1] = level
                    data[i + 2] = level
                }
            }
            return CIImage(bitmapData: Data(data), bytesPerRow: width * 4, size: bounds.size,
                           format: .RGBA8, colorSpace: srgb)
        }
        let frames = [frame(13), frame(14)]
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])
        let room = CIImage(color: .black).cropped(to: bounds)
        let mask = CIImage(color: .white).cropped(to: CGRect(x: 1280, y: 0, width: 640, height: height))
            .composited(over: room)
        var grain = CameraGrain()
        for i in 0..<12 {
            _ = grain.apply(to: room, camera: frames[i % 2], people: mask, frame: i, vignette: 0,
                            protectToe: true, valid: true, reportedGain: 100, context: context)
        }
        XCTAssertEqual(grain.rms, 2, accuracy: 0.35)
    }

    func testMissingGrainBandsInterpolateWithoutLiftingDeepShadows() {
        XCTAssertEqual(CameraGrain.fillMissingBands([1.2, nil, 0.8, nil]), SIMD4(1.2, 1.0, 0.8, 0))
        XCTAssertEqual(CameraGrain.fillMissingBands([nil, 1.1, nil, nil]), SIMD4(1.1, 1.1, 1.1, 0))
        XCTAssertEqual(CameraGrain.fillMissingBands([nil, nil, 0.9, 0.4]), SIMD4(0.9, 0.9, 0.9, 0.4))
        XCTAssertEqual(CameraGrain.fillMissingBands([nil, nil, nil, nil]), .zero)
        XCTAssertEqual(CameraGrain.fillMissingBands([0, nil, 2, nil]), SIMD4(0, 1, 2, 0))
    }

    func testChromaNoiseIsMeasuredOnColorFramesAndZeroOnMonochromeFrames() {
        let width = 1280, height = 720
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        func frame(_ seed: UInt64, chromatic: Bool) -> CIImage {
            var gen = SeededGenerator(seed)
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for i in 0..<(width * height) {
                let d0 = Int(gen.next() % 5) - 2
                let dr = chromatic ? Int(gen.next() % 5) - 2 : d0
                let db = chromatic ? Int(gen.next() % 5) - 2 : d0
                let o = 4 * i
                bytes[o] = UInt8(120 + dr)
                bytes[o+1] = UInt8(120 + d0)
                bytes[o+2] = UInt8(120 + db)
            }
            return CIImage(bitmapData: Data(bytes), bytesPerRow: width * 4, size: bounds.size, format: .RGBA8, colorSpace: color)
        }
        let room = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4)).cropped(to: bounds)
        let mask = CIImage(color: .black).cropped(to: bounds)
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])

        var mono = CameraGrain()
        let monoFrames = [frame(10, chromatic: false), frame(11, chromatic: false)]
        for i in 0..<20 {
            _ = mono.apply(to: room, camera: monoFrames[i % 2], people: mask, frame: i, vignette: 0, protectToe: true, valid: true, reportedGain: 400, context: context)
        }
        XCTAssertGreaterThan(mono.rms, 0.3)
        XCTAssertEqual(mono.chromaRMS.x, 0, accuracy: 0.001)
        XCTAssertEqual(mono.chromaRMS.y, 0, accuracy: 0.001)

        var rgb = CameraGrain()
        let colorFrames = [frame(20, chromatic: true), frame(21, chromatic: true)]
        for i in 0..<20 {
            _ = rgb.apply(to: room, camera: colorFrames[i % 2], people: mask, frame: i, vignette: 0, protectToe: true, valid: true, reportedGain: 400, context: context)
        }
        XCTAssertGreaterThan(rgb.rms, 0.3)
        XCTAssertGreaterThan(rgb.chromaRMS.x, 0.3)
        XCTAssertGreaterThan(rgb.chromaRMS.y, 0.3)
    }

    func testUnsettledAWBBlocksOpeningUntilCameraWhiteBalanceSettles() {
        var opening = CameraToneOpening()
        for i in 0..<45 {
            let meta: [String: Double] = [
                "AEAverage": 200, "AETarget": 200, "AGC": 439,
                "AWBStable": 0, "CCT": 4030,
                "AWBRGain": 7903, "AWBGGain": 4096, "AWBBGain": 9120,
                "AWBComputedRGain": 9209, "AWBComputedGGain": 4096, "AWBComputedBGain": 7075,
            ]
            opening.observe(camera(), metadata: meta, at: Double(i) / 30)
            XCTAssertFalse(opening.validFrame)
            XCTAssertEqual(opening.reason, "AWB")
            XCTAssertNil(opening.cameraCCT)
        }
        for i in 45..<90 {
            let meta: [String: Double] = [
                "AEAverage": 200, "AETarget": 200, "AGC": 439,
                "AWBStable": 1, "CCT": 5504,
                "AWBRGain": 9035, "AWBGGain": 4096, "AWBBGain": 7206,
                "AWBComputedRGain": 9035, "AWBComputedGGain": 4096, "AWBComputedBGain": 7206,
            ]
            opening.observe(camera(), metadata: meta, at: Double(i) / 30)
        }
        XCTAssertTrue(opening.validFrame)
        XCTAssertEqual(opening.cameraCCT, 5504)
        XCTAssertEqual(opening.awbGainRatio?.x ?? 0, 1, accuracy: 1e-6)
        XCTAssertEqual(opening.awbGainRatio?.z ?? 0, 1, accuracy: 1e-6)
    }

    func testGrainCalibratesInBusyRoomsWithLimitedFlatPatches() {
        let width = 1280, height = 720
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        func busyFrame(_ seed: UInt64) -> CIImage {
            var gen = SeededGenerator(seed)
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let o = 4 * (y * width + x)
                    // Only a small corner (~25 patches across 2 brightness bands) is flat;
                    // the rest is high-contrast striped clutter.
                    let v: UInt8
                    if x < 160 && y < 120 {
                        let base = y < 60 ? 70 : 130
                        v = UInt8(base + Int(gen.next() % 5) - 2)
                    } else {
                        v = ((x + y) % 4 < 2) ? 40 : 210
                    }
                    bytes[o] = v; bytes[o+1] = v; bytes[o+2] = v
                }
            }
            return CIImage(bitmapData: Data(bytes), bytesPerRow: width * 4, size: bounds.size, format: .RGBA8, colorSpace: color)
        }
        let room = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4)).cropped(to: bounds)
        let mask = CIImage(color: .black).cropped(to: bounds)
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])
        let frames = [busyFrame(31), busyFrame(32)]
        var grain = CameraGrain()
        for i in 0..<20 {
            _ = grain.apply(to: room, camera: frames[i % 2], people: mask, frame: i, vignette: 0, protectToe: true, valid: true, reportedGain: 500, context: context)
        }
        XCTAssertEqual(grain.source, "settled-flat-pairs")
        XCTAssertGreaterThan(grain.rms, 0.3)
    }
}
