import CoreImage
import XCTest
@testable import LiveSplat

final class RealismCandidateTests: XCTestCase {
    private let extent = CGRect(x: 0, y: 0, width: 256, height: 128)
    private let ctx = CIContext(options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf])
    private func solid(_ value: CGFloat) -> CIImage {
        var pixel = SIMD4(Float(value), Float(value), Float(value), 1)
        return withUnsafeBytes(of: &pixel) {
            CIImage(bitmapData: Data($0), bytesPerRow: 16, size: CGSize(width: 1, height: 1),
                    format: .RGBAf, colorSpace: nil).clampedToExtent().cropped(to: extent)
        }
    }
    private func read(_ image: CIImage, _ x: Int = 128) -> Float {
        var p = SIMD4<Float>.zero
        ctx.render(image, toBitmap: &p, rowBytes: 16, bounds: CGRect(x: x, y: 64, width: 1, height: 1),
                   format: .RGBAf, colorSpace: nil)
        return p.x
    }

    func testSwitchesAreIndependentAndDefaultOn() {
        let names = ["SOFTNESS", "SHADOW", "VEIL", "CLOCK", "EXPOSURE"]
        for disabled in -1..<5 {
            let env = Dictionary(uniqueKeysWithValues: names.enumerated().map { ("REALISM_" + $0.element, $0.offset == disabled ? "0" : "1") })
            for config in disabled == -1 ? [RoomRealism([:]), RoomRealism(env)] : [RoomRealism(env)] {
                XCTAssertEqual([config.softness, config.shadow, config.veil, config.clock, config.exposure],
                               names.indices.map { $0 != disabled })
            }
        }
    }

    func testBandMatchInterpolatesHighEnergyEvenWithIdenticalFineMidRatio() throws {
        func sample(_ radius: Double, _ mid: Double) -> RoomBandwidth.Point {
            let r = RoomBandwidth.Reading(sharp: 0.25, noise: 0.5, midEdgeEnergy: mid)
            return .init(blur: radius, detail: 0, bare: r, grained: r)
        }
        let reference = RoomBandwidth.Reference(points: [sample(0.7, 8), sample(2.7, 4)])
        let camera = RoomBandwidth.Reading(sharp: 0.25, noise: 0.5, midEdgeEnergy: 6)
        let target = try XCTUnwrap(reference.target(camera: camera))
        // Either radius has the same normalized bandwidth; break the tie using fine energy.
        XCTAssertGreaterThan(target.blur, 0.7)
        XCTAssertLessThan(target.blur, 1.7)
        let floor = CameraLensFit.naturalFloor(wallMetres: 3.8)
        XCTAssertEqual(floor, 0.7, accuracy: 1e-10)
        XCTAssertEqual(CameraLensFit.outputBlur(baseline: floor, lens: 1, matched: 3, wall: 1.5), 1.5)
        var fit = RoomBandwidth.Fit()
        for _ in 0..<3 { fit.observe(camera) }
        fit.advance(seconds: 0, at: 0, valid: false)
        fit.advance(seconds: 0, at: 5, valid: false)
        fit.aim(reference: reference, applied: floor, appliedGrain: 1)
        fit.advance(seconds: 0.1, at: 5.1, valid: true)
        XCTAssertEqual(try XCTUnwrap(fit.blur), floor + 0.005, accuracy: 1e-9)
    }

    func testSensorTransitionWithdrawsStaleFineDetailWithoutReset() {
        var confidence = RoomBandwidth.DetailConfidence()
        for _ in 0..<30 { confidence.observe(stable: false, adjusting: true, seconds: 1.0/30) }
        XCTAssertLessThan(confidence.value, 0.05)
        XCTAssertEqual(confidence.recovery(neutralRatio: 0.72), 1)
        XCTAssertEqual(confidence.recovery(neutralRatio: 0.93), confidence.value, accuracy: 1e-9)
        XCTAssertGreaterThan(confidence.recovery(neutralRatio: 0.85), confidence.value)
        let held = confidence.value
        confidence.observe(stable: false, adjusting: false, seconds: 1)
        XCTAssertEqual(confidence.value, held)
        confidence.observe(stable: true, adjusting: false, seconds: 1.0/30)
        XCTAssertGreaterThan(confidence.value, held)
        XCTAssertLessThan(confidence.value, held + 0.03)
    }

    func testSettledGrainCarriesToNoisyPlateAndRespondsOnlyToSensor() throws {
        func reference(noise: Double) -> RoomBandwidth.Reference {
            let bare = RoomBandwidth.Reading(sharp: 0.4, noise: noise)
            let probe = RoomBandwidth.Reading(sharp: 0.45, noise: hypot(noise, 2))
            return .init(points: [.init(blur: 0.8, detail: 0, bare: bare, grained: probe)])
        }
        var fit = RoomBandwidth.Fit()
        for _ in 0..<3 { fit.observe(.init(sharp: 0.4, noise: 1.2)) }
        fit.aim(reference: reference(noise: 0.2), applied: 0.8, appliedGrain: 1)
        for i in 0..<120 { fit.advance(seconds: 1.0/30, at: Double(i)/30, valid: true, cameraGrain: 1) }
        let held = try XCTUnwrap(fit.amplitude)
        fit.aim(reference: reference(noise: 2), applied: 0.8, appliedGrain: held, roomChanged: true, carryGrain: true)
        for i in 120..<180 { fit.advance(seconds: 1.0/30, at: Double(i)/30, valid: true, cameraGrain: 1) }
        XCTAssertEqual(fit.amplitude, held)
        fit.advance(seconds: 0.1, at: 6.1, valid: true, cameraGrain: 2)
        XCTAssertGreaterThan(try XCTUnwrap(fit.amplitude), held)
    }

    private func shade(_ room: CIImage, depth: CIImage, matte: CIImage, side: Double, subject: Double) -> CIImage {
        let shadow = RoomRealism.shadowField(depth: depth, matte: matte, side: side, subject: subject)
        XCTAssertNotNil(shadow)
        return shadow.map { RoomRealism.shade(room, shadow: $0) } ?? room
    }

    func testShadowRejectsEmittersInvalidDepthAndDistantReceivers() {
        XCTAssertEqual(read(RoomRealism.wallDepth(5.81)), 5.81, accuracy: 0.005)
        XCTAssertEqual(read(RoomRealism.wallDepth(.nan)), 0)
        for depth in [0.0, 0.5, 6, 30] {
            let image = shade(solid(0.4), depth: solid(depth), matte: solid(1), side: 0.6, subject: 0.8)
            XCTAssertEqual(read(image), read(solid(0.4)), accuracy: 0.00001)
        }
        for value in [1.0, 2.5] {
            XCTAssertEqual(read(shade(solid(value), depth: solid(2), matte: solid(1), side: 0, subject: 0.8)),
                           read(solid(value)), accuracy: 0.00001)
        }
        let lit = read(solid(0.4))
        let shaded = read(shade(solid(0.4), depth: solid(2), matte: solid(1), side: 0, subject: 0.8))
        XCTAssertLessThan(shaded, lit * 0.95)
        XCTAssertGreaterThan(shaded, lit * 0.75)
    }

    func testMetalGradeAppliesShadowOnEveryFrameOfACachedRoom() throws {
        let width = Int(extent.width), height = Int(extent.height)
        let room = solid(0.35), empty = solid(0)
        let depth = solid(8).cropped(to: CGRect(x: 176, y: 0, width: 80, height: height)).composited(over: solid(2))
        let gray = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 384))
        let atlas = CameraGrain.Atlas(old: gray, current: gray, phase: .zero, blend: 1, vignette: 0, deepScales: .zero,
                                      amplitudeScale: 0)
        let output = try XCTUnwrap(MetalRoomOutput(width: width, height: height))
        let context = CIContext()
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        func samples(_ coverage: CGFloat) throws -> [Float] {
            let shadow = try XCTUnwrap(RoomRealism.shadowField(depth: depth, matte: solid(coverage), side: 0, subject: 0.8))
            let recipe = RoomFinish(image: room, token: room, atlas: atlas, shadow: shadow,
                                    curve: SIMD4(1e6, 2e6, 0, 0), gain: 1, balance: SIMD3(repeating: 1), tone: .neutral)
            let clear = CIImage(color: .clear).cropped(to: extent)
            let frame = BoundaryInputs(foregroundEmpty: true, historyEmpty: true, recipe: recipe, room: room,
                                       person: empty, mask: empty, foreground: clear, history: clear)
            let buffer = try XCTUnwrap(BufPool(width, height, kCVPixelFormatType_32BGRA).make())
            let done = expectation(description: "Graded room")
            XCTAssertTrue(output.submit(frame, into: buffer) { ok, _ in XCTAssertTrue(ok); done.fulfill() })
            wait(for: [done], timeout: 5)
            let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
            return [80, 210].map { x in
                var pixel = SIMD4<Float>.zero
                context.render(image, toBitmap: &pixel, rowBytes: 16,
                               bounds: CGRect(x: x, y: 64, width: 1, height: 1), format: .RGBAf, colorSpace: color)
                return pixel.x
            }
        }
        let clear = try samples(0), shaded = try samples(1), cleared = try samples(0)
        XCTAssertLessThan(shaded[0], clear[0] - 0.02)
        XCTAssertEqual(shaded[1], clear[1])
        XCTAssertEqual(cleared, clear)
    }

    func testVeilRequiresHDRAndPreservesToeBesideEmitter() {
        let window = solid(4).cropped(to: CGRect(x: 140, y: 0, width: 116, height: 128))
        for v in [0.0, 0.01, 0.02] {
            let plate = window.composited(over: solid(v))
            XCTAssertEqual(read(RoomRealism.air(plate, depth: solid(20))), read(plate), accuracy: 0.00001)
        }
        let plate = window.composited(over: solid(0.22))
        XCTAssertGreaterThan(read(RoomRealism.air(plate, depth: solid(20))), read(plate))
        XCTAssertEqual(read(RoomRealism.air(solid(0.22), depth: solid(20))), read(solid(0.22)), accuracy: 0.00001)
    }

    func testClockAddsDaylightOnlyToWindow() {
        let window = solid(3).cropped(to: CGRect(x: 150, y: 0, width: 106, height: 128)).composited(over: solid(0.2))
        let day = RoomRealism.window(solid(0.3), plate: window, missing: RoomRealism.daylight(45))
        XCTAssertGreaterThan(read(day, 200), 3)
        XCTAssertEqual(read(day, 40), read(solid(0.3)), accuracy: 0.00001)
        XCTAssertEqual(RoomRealism.daylight(-10), 0)
        XCTAssertGreaterThan(RoomRealism.daylight(9), RoomRealism.daylight(-2))
    }

    func testWindowReadsClassIDsBeforeResizingAndProtectsBrightWalls() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data([0, 1, 5, 6])
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let labels = try XCTUnwrap(CGImage(width: 4, height: 1, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(file, labels, nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        let mask = try XCTUnwrap(RoomRealism.glassMask(url: url, glassID: 0))
            .transformed(by: CGAffineTransform(scaleX: 64, y: 128))
        let base = solid(1)
        let light = RoomRealism.window(base, plate: solid(2), missing: 0.5, mask: mask,
                                       tint: [0.75, 1, 1.25])
        XCTAssertEqual(read(light, 32), 1.75, accuracy: 0.002)
        for x in [96, 160, 224] {
            XCTAssertEqual(read(light, x), 1, accuracy: 0.002)
        }
        let cloudy = RoomRealism.window(base, plate: solid(1), missing: 0, mask: mask,
                                        level: 1, sky: [0.8, 1, 1.2])
        XCTAssertLessThan(read(cloudy, 32), 0.9)
        XCTAssertEqual(read(cloudy, 160), 1, accuracy: 0.002)
    }

    func testDimWindowRollsOffDaylightWithoutDimmingPracticalLights() {
        func output(_ day: CGFloat, lamp: CGFloat = 0.2, mask: CIImage? = nil,
                    shade: Double = 1) -> Float {
            read(RoomRealism.window(solid(day * 0.7 + lamp), plate: solid(day), missing: 0.4,
                                    mask: mask, level: 0.7, shade: shade))
        }
        XCTAssertEqual(output(0.1), 0.27, accuracy: 0.001)
        XCTAssertEqual(output(0, lamp: 1), 1, accuracy: 0.001)
        XCTAssertEqual(output(4, lamp: 0.7) - output(4), 0.5, accuracy: 0.002)
        XCTAssertGreaterThan(output(4), output(2))
        XCTAssertLessThan(output(4), output(4, shade: 0) * 0.5)
        XCTAssertEqual(output(4), output(4, mask: solid(1)), accuracy: 0.001)
        XCTAssertGreaterThan(output(0.8, mask: solid(0)), 0.68)
        XCTAssertEqual(output(4, shade: 0.5), (output(4, shade: 0) + output(4)) / 2, accuracy: 0.002)
    }

    func testSplitNightPlatesRecoverGlassWithoutLiftingTheFrame() throws {
        let pane = CGRect(x: 0, y: 0, width: 128, height: 128)
        let sky = solid(0.025).cropped(to: pane).composited(over: solid(0))
        let lamp = solid(0).cropped(to: pane).composited(over: solid(0.2))
        let mask = try XCTUnwrap(RoomRealism.splitGlass(sky: sky, lamp: lamp, context: ctx))
        let dusk = RoomRealism.window(solid(1), plate: solid(1), missing: 0, mask: mask,
                                      level: 0.8, daylight: 0.5)
        XCTAssertEqual(read(dusk, 40), 0.6, accuracy: 0.001)
        XCTAssertEqual(read(dusk, 200), 1, accuracy: 0.001)
        let dark = try XCTUnwrap(RoomRealism.splitGlass(sky: solid(0), lamp: solid(0), context: ctx))
        XCTAssertEqual(read(dark), 0)
    }

    func testExposurePlateCannotIntroduceWhiteFringeAtNativeFingerEdges() throws {
        let width = 2016, height = 1512
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        var alpha = [UInt8](repeating: 0, count: width * height)
        // Narrow hair strands, a palm, five separated fingers and fractional coverage.
        func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
            for row in y..<y+h {
                for col in x..<x+w {
                    let edge = col == x || row == y || col == x+w-1 || row == y+h-1
                    alpha[row * width + col] = edge ? 128 : 255
                }
            }
        }
        fill(1100, 400, 300, 200)
        for i in 0..<5 { fill(1100 + i*62, 599, 38, 148 + i*5) }
        for i in 0..<60 { fill(450 + i*4, 600, 2, 62 + i%8) }
        let mask = CIImage(bitmapData: Data(alpha), bytesPerRow: width, size: rect.size, format: .L8, colorSpace: nil)
        let person = CIImage(color: CIColor(red: 0.18, green: 0.18, blue: 0.18)).cropped(to: rect)
        let blank = CIImage(color: .clear).cropped(to: rect)
        for ev in [-1.0, 1.0] {
            let level = 0.14 * exp2(ev)
            let room = CIImage(color: CIColor(red: level, green: level, blue: level)).cropped(to: rect)
            let edge = SubjectEdge()
            let image = try XCTUnwrap(edge.compose(room: room, person: person, native: mask,
                                                   foreground: blank, frame: 0, pose: .zero,
                                                   cameraToMatte: .identity, hasOwnership: false, useMetal: false))
            var samples = [Float](repeating: 0, count: alpha.count)
            ctx.render(image, toBitmap: &samples, rowBytes: width*4, bounds: rect, format: .Rf, colorSpace: nil)
            var whiteFringe = 0
            for i in alpha.indices where alpha[i] == 128 && samples[i] > Float(max(level, 0.18)) + 0.003 {
                whiteFringe += 1
            }
            XCTAssertEqual(whiteFringe, 0)
        }
    }

    func testISORampCannotBrightenAnUnchangedImage() {
        var sensor = RoomRealism.Sensor()
        for iso in [160.0, 480, 80, 480] {
            for _ in 0..<90 {
                sensor.observe(seconds: 1.0/30, iso: iso, kelvin: nil, lumaEV: 0, dt: 1.0/30)
                XCTAssertEqual(sensor.ev, 0)
            }
        }
        for _ in 0..<120 {
            sensor.observe(seconds: 1.0/30, iso: 480, kelvin: nil, lumaEV: -0.5, dt: 1.0/30)
        }
        XCTAssertEqual(sensor.ev, -0.5, accuracy: 0.001)
        for _ in 0..<120 {
            sensor.observe(seconds: 1.0/30, iso: 480, kelvin: nil, lumaEV: 0, dt: 1.0/30)
        }
        XCTAssertEqual(sensor.ev, 0)
    }

    func testAEAndWhiteBalanceFollowRelativeChangesOnce() {
        var sensor = RoomRealism.Sensor()
        sensor.observe(seconds: 0.01, iso: 100, kelvin: 5200, lumaEV: 0, dt: 1.0/30)
        XCTAssertEqual(sensor.ev, 0)
        var last = 0.0
        for _ in 0..<120 {
            sensor.observe(seconds: 0.01, iso: 200, kelvin: 3900, lumaEV: 0.8, dt: 1.0/30)
            XCTAssertLessThan(sensor.ev - last, 0.09)
            last = sensor.ev
        }
        XCTAssertEqual(sensor.ev, 1, accuracy: 0.001)
        XCTAssertGreaterThan(sensor.white.z, 1)
        XCTAssertLessThan(sensor.white.x, 1)
        for _ in 0..<120 { sensor.observe(seconds: nil, iso: nil, kelvin: nil, lumaEV: -0.35, dt: 1.0/30) }
        XCTAssertEqual(sensor.ev, -0.35, accuracy: 0.001)
    }
}
