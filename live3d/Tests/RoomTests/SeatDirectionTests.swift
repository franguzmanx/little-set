import AppKit
import CoreImage
import simd
import XCTest
@testable import LiveSplat

final class SeatDirectionTests: XCTestCase {
    func testStableCheeksCanStartButCannotReverseAnEstablishedKey() {
        for sign in [-1.0, 1.0] {
            var direction = FaceDirection()
            direction.observe(nil, at: 0, stableOpening: true)
            direction.observe(sign * 0.25, at: 0.5, stableOpening: true)
            XCTAssertNil(direction.accepted)
            direction.observe(sign * 0.79, at: 1, stableOpening: true)
            XCTAssertEqual(direction.accepted, sign * 0.79)
            for time in 2...11 {
                direction.observe(-sign * 0.43, at: Double(time), stableOpening: true)
                XCTAssertEqual(direction.accepted, sign * 0.79)
            }
            direction.observe(-sign * 0.43, at: 12, stableOpening: true)
            XCTAssertEqual(direction.accepted, -sign * 0.43)
        }
    }

    func testEarlyRimRequiresAgreementAndRespectsCallLock() {
        var choice = RoomOrientation()
        choice.observeRim(at: 0) { -1 }
        choice.observeRim(at: 0.01) { XCTFail("duplicate frame"); return -1 }
        choice.observeRim(at: 0.10) { -1 }
        XCTAssertFalse(choice.locked)
        var call = choice
        call.readersChanged(true)
        call.observeRim(at: 0.24) { XCTFail("already in a call"); return -1 }
        XCTAssertEqual(call.mirror(forKeyX: 0.72), false)
        XCTAssertNil(call.confirmedRim)
        choice.observeRim(at: 0.24) { -1 }
        XCTAssertEqual(choice.confirmedRim, -1)
        XCTAssertEqual(choice.mirror(forKeyX: 0.72), true)
        XCTAssertEqual(choice.mirror(forKeyX: -0.72), false)
        XCTAssertEqual(choice.mirror(forKeyX: 0), false)
    }

    func testAmbiguousRimDefersToExistingCheekMeter() {
        for votes in [[-1, 1, -1, -1], [0, 0, 0, 0], [1, 1, 0, 0]] {
            var choice = RoomOrientation()
            for (i, vote) in votes.enumerated() {
                choice.observeRim(at: Double(i) / 10) { vote }
            }
            XCTAssertFalse(choice.locked)
            choice.observe(-0.4, at: 1.2, maximumGap: 1)
            choice.observe(-0.4, at: 1.8, maximumGap: 1)
            choice.advance(to: 2.3)
            XCTAssertEqual(choice.mirror(forKeyX: 0.72), true)
        }
    }

    func testEmptyPreviewDoesNotUseUpTheFirstLightVote() {
        var choice = RoomOrientation()
        for i in 0...90 { choice.advance(to: Double(i) / 30) }
        XCTAssertFalse(choice.locked)
        choice.observe(0.61, at: 3.2, maximumGap: 1)
        choice.observe(0.63, at: 3.8, maximumGap: 1)
        choice.advance(to: 4.3)
        XCTAssertEqual(choice.mirror(forKeyX: -0.68), true)
    }

    func testOrientationLocksToSustainedLeftLightAndSurvivesReversal() {
        var choice = RoomOrientation()
        choice.observe(-0.4, at: 0.0, maximumGap: 1)
        choice.observe(-0.4, at: 0.5, maximumGap: 1)
        XCTAssertNil(choice.mirror(forKeyX: 1))
        XCTAssertFalse(choice.locked)
        choice.observe(-0.4, at: 1.0, maximumGap: 1)
        XCTAssertEqual(choice.mirror(forKeyX: 1), true)
        XCTAssertTrue(choice.locked)
        for t in 2...60 { choice.observe(0.6, at: Double(t), maximumGap: 1) }
        XCTAssertEqual(choice.mirror(forKeyX: 1), true)
    }

    func testOneCameraVoteResolvesEachAuthoredKeyIndependently() {
        for side in [-0.4, 0.4, 0.0] {
            var choice = RoomOrientation()
            choice.observe(side, at: 0, maximumGap: 1)
            choice.observe(side, at: 0.6, maximumGap: 1)
            choice.lock()
            XCTAssertEqual(choice.mirror(forKeyX: -0.72), side > 0)
            XCTAssertEqual(choice.mirror(forKeyX: 0.72), side < 0)
            XCTAssertEqual(choice.mirror(forKeyX: -0.03), false)
            XCTAssertEqual(choice.mirror(forKeyX: -0.72), side > 0)
        }
    }

    func testOrientationDefaultsToAuthoredRoomForWeakConflictingOrMissingLight() {
        for readings: [Double?] in [
            [0.4, 0.4, 0.4], [-0.03, -0.03, -0.03],
            [-0.45, 0.5, 0.5], [nil, nil, nil],
            [nil, nil, -0.5]
        ] {
            var choice = RoomOrientation()
            for (i, side) in readings.enumerated() {
                choice.observe(side, at: Double(i) * 0.5, maximumGap: 1)
            }
            for t in 2...50 { choice.observe(-0.8, at: Double(t), maximumGap: 1) }
            XCTAssertEqual(choice.mirror(forKeyX: 1), false)
            XCTAssertTrue(choice.locked)
        }
        var gap = RoomOrientation()
        gap.observe(-0.7, at: 0, maximumGap: 0.4)
        gap.observe(-0.7, at: 1.2, maximumGap: 0.4)
        gap.advance(to: 1.5)
        XCTAssertEqual(gap.mirror(forKeyX: 1), false)
        XCTAssertTrue(gap.locked)
    }

    func testOrientationNeverFlipsWhenVirtualCameraReaderConnectsOrAfterLock() {
        // Case 1: Settled mirrored=true in preview; reader connecting must NOT reset or flip it.
        var settled = RoomOrientation()
        settled.observe(-0.6, at: 0.0, maximumGap: 1)
        settled.observe(-0.6, at: 0.5, maximumGap: 1)
        settled.observe(-0.6, at: 1.0, maximumGap: 1)
        XCTAssertEqual(settled.mirror(forKeyX: 1), true)
        XCTAssertTrue(settled.locked)
        XCTAssertFalse(settled.readersChanged(true))
        XCTAssertEqual(settled.mirror(forKeyX: 1), true)
        for t in 2...60 { settled.observe(0.8, at: Double(t), maximumGap: 1) }
        XCTAssertEqual(settled.mirror(forKeyX: 1), true)
        XCTAssertFalse(settled.readersChanged(false))
        XCTAssertFalse(settled.readersChanged(true))
        XCTAssertEqual(settled.mirror(forKeyX: 1), true)

        // Case 2: Reader connects before decideSeconds elapses; orientation locks immediately
        // and ignores subsequent lighting changes or pauses (AE swings).
        var earlyCall = RoomOrientation()
        earlyCall.observe(-0.6, at: 0.0, maximumGap: 1)
        earlyCall.observe(-0.6, at: 0.2, maximumGap: 1)
        XCTAssertNil(earlyCall.mirror(forKeyX: 1))
        XCTAssertFalse(earlyCall.readersChanged(true))
        XCTAssertTrue(earlyCall.locked)
        XCTAssertEqual(earlyCall.mirror(forKeyX: 1), false)
        earlyCall.pause(at: 1.0)
        for t in 2...30 { earlyCall.observe(-0.8, at: Double(t), maximumGap: 1) }
        XCTAssertEqual(earlyCall.mirror(forKeyX: 1), false)
    }

    func testOrientationLockAtEndOfPreRollResolvesAccumulatedContrastAndFreezes() {
        var replay = RoomOrientation()
        replay.observe(-0.35, at: -1.0, maximumGap: 1)
        replay.observe(-0.35, at: -0.5, maximumGap: 1)
        replay.observe(-0.35, at: -0.05, maximumGap: 1)
        // Even 50ms before decideSeconds completes, explicit lock() resolves accumulated contrast (>0.5s).
        replay.lock()
        XCTAssertTrue(replay.locked)
        XCTAssertEqual(replay.mirror(forKeyX: 1), true)
        // Mid-clip reversal or pause must never flip orientation.
        replay.pause(at: 1.0)
        for t in 2...20 { replay.observe(0.7, at: Double(t), maximumGap: 1) }
        XCTAssertEqual(replay.mirror(forKeyX: 1), true)
    }

    func testUnreadableArtworkKeepsTheAuthoredOrientation() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertFalse(RoomPrint.permitsMirror(in: missing))
    }

    func testReadableTextBlocksMirrorWhilePlainArtworkAllowsIt() throws {
        func makeRoom(text: String?, vertical: Bool = false) throws -> URL {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor(white: 0.9, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 512, height: 512).fill()
            if let text {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.boldSystemFont(ofSize: 64),
                    .foregroundColor: NSColor.black
                ]
                if vertical {
                    let xform = NSAffineTransform()
                    xform.translateX(by: 256, yBy: 256)
                    xform.rotate(byDegrees: 90)
                    xform.concat()
                    (text as NSString).draw(at: NSPoint(x: -120, y: -32), withAttributes: attrs)
                } else {
                    (text as NSString).draw(at: NSPoint(x: 110, y: 220), withAttributes: attrs)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: dir.appendingPathComponent("beauty.png"))
            return dir
        }

        let plain = try makeRoom(text: nil)
        let horizontal = try makeRoom(text: "STUDIO")
        let vertical = try makeRoom(text: "STUDIO", vertical: true)
        defer {
            try? FileManager.default.removeItem(at: plain)
            try? FileManager.default.removeItem(at: horizontal)
            try? FileManager.default.removeItem(at: vertical)
        }
        XCTAssertTrue(RoomPrint.permitsMirror(in: plain))
        XCTAssertFalse(RoomPrint.permitsMirror(in: horizontal))
        XCTAssertFalse(RoomPrint.permitsMirror(in: vertical))

        let artwork = plain.appendingPathComponent("beauty.png")
        let original = try Data(contentsOf: artwork)
        try Data(contentsOf: horizontal.appendingPathComponent("beauty.png")).write(to: artwork, options: .atomic)
        XCTAssertFalse(RoomPrint.permitsMirror(in: plain))
        try original.write(to: artwork, options: .atomic)
        XCTAssertTrue(RoomPrint.permitsMirror(in: plain))
    }

    func testDirectionNeedsFrontalUnclippedSkinAndRejectsABriefReversal() throws {
        func sample(right: Float) -> RoomMatch.Face? {
            let rgba: [Float] = (0..<32).flatMap { i -> [Float] in
                let value: Float = i % 8 < 4 ? 0.2 : right
                return [value, value, value, 1]
            }
            return RoomMatch.cheeks(rgba, matte: Array(repeating: 1, count: 32))
        }
        let valid = try XCTUnwrap(sample(right: 0.8))
        XCTAssertEqual(try XCTUnwrap(valid.sideForDirection(yaw: 0)), 0.6, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(valid.sideForDirection(yaw: 0, mirroredSet: true)), -0.6, accuracy: 1e-6)
        XCTAssertNil(valid.sideForDirection(yaw: 0.35))
        XCTAssertNil(valid.sideForDirection(yaw: nil))
        XCTAssertNil(sample(right: 1))
        var direction = FaceDirection()
        for time in stride(from: 0.0, to: 10.0, by: 0.5) { direction.observe(0.6, at: time) }
        XCTAssertNil(direction.accepted)
        direction.observe(0.6, at: 10)
        for time in 11...15 { direction.observe(-0.6, at: Double(time)) }
        direction.observe(valid.sideForDirection(yaw: 0.5), at: 16)
        for time in 17...26 { direction.observe(-0.6, at: Double(time)) }
        XCTAssertEqual(direction.accepted, 0.6)
        direction.observe(-0.6, at: 27)
        XCTAssertEqual(direction.accepted, -0.6)
        var slowCamera = FaceDirection()
        for time in stride(from: 0.0, through: 10.5, by: 1.5) {
            slowCamera.observe(0.6, at: time, maximumGap: 1.6)
        }
        XCTAssertEqual(slowCamera.accepted, 0.6)
    }

    func testStableAmbientLightHoldsBackgroundExposureAcrossCheekReflectanceChanges() throws {
        let matte = Array(repeating: Float(1), count: 32)
        func settledFace(reflectance: Float) throws -> RoomMatch.Face {
            let rgba = (0..<32).flatMap { index -> [Float] in
                let incident: Float = index % 8 < 4 ? 0.25 : 0.5
                let value = incident * reflectance
                return [value, value, value, 1]
            }
            let sample = try XCTUnwrap(RoomMatch.cheeks(rgba, matte: matte))
            var meter = RoomMatch()
            for tick in 0..<5 { meter.observe(sample, at: Double(tick) * 0.25) }
            return try XCTUnwrap(meter.exposureFace)
        }
        let baseline = try settledFace(reflectance: 0.25)
        let alternate = try settledFace(reflectance: 0.5)
        XCTAssertEqual(alternate.side, baseline.side, accuracy: 1e-6)
        XCTAssertEqual(alternate.luminance / baseline.luminance, 2, accuracy: 1e-6)

        // Without an ambient reading a change of reflectance is indistinguishable
        // from a change of light. RealWorldScenarioMatrixTests covers that fallback.
        var hold = SeatExposureHold()
        XCTAssertFalse(hold.lightChanged(lux: 150, faceLuminance: Double(baseline.luminance)))
        XCTAssertEqual(hold.exposure(in: "synthetic", measuredEV: 0.25, face: baseline), 0.25)
        XCTAssertFalse(hold.lightChanged(lux: 150, faceLuminance: Double(alternate.luminance)))
        XCTAssertEqual(hold.cached(in: "synthetic"), 0.25)
        XCTAssertTrue(hold.lightChanged(lux: 300, faceLuminance: Double(alternate.luminance)))
        XCTAssertNil(hold.cached(in: "synthetic"))
    }

    func testFirstKeyCountsOnlyTimeBetweenUsableCheeks() {
        var direction = FaceDirection()
        for t in 0...5 { direction.observe(0.5, at: Double(t)) }
        direction.observe(nil, at: 6)
        for t in 9...13 { direction.observe(0.5, at: Double(t)) }
        XCTAssertNil(direction.accepted)
        direction.observe(0.5, at: 14)
        XCTAssertEqual(direction.accepted, 0.5)
    }

    func testAnOcclusionAfterEvenLightCannotEstablishANewKey() {
        var direction = FaceDirection()
        for time in [0.0, 0.5, 1] { direction.observe(0.05, at: time) }
        for time in stride(from: 1.5, through: 3.5, by: 0.5) { direction.observe(-0.45, at: time) }
        direction.observe(nil, at: 4)
        XCTAssertEqual(direction.accepted, 0.05)
        for time in stride(from: 5.0, through: 15.0, by: 0.5) { direction.observe(-0.45, at: time) }
        XCTAssertEqual(direction.accepted, -0.45)
    }

    func testBenchMovesContinuouslyAtConstantPowerAndHoldsWithoutDirections() throws {
        let mix = StateMix()
        let m = PersonLight.neutralM
        let recipe = StateMix.Recipe(level: [0,1,0], mired: [m,m,m], cam: m)
        mix.states = ["day": recipe]
        let mean: [CGFloat] = [0.5,1,2], col: [[CGFloat]] = Array(repeating: [1,1,1], count: 3)
        for (i,x) in [-1.0,0,1].enumerated() {
            mix.fixtures.append(.init(name: String(i), at: i, level: 2, mired: m, baked: nil,
                                      sun: false, lit: true, source: .init(direction: CGPoint(x:x,y:0),kind:"area")))
        }
        var previous = -Double.infinity
        for side: Double in [-0.95,-0.6,-0.3,-0.20001,-0.2,0,0.15,0.2,0.20001,0.3,0.7,0.95] {
            let levels = mix.fitDirection(recipe, side: side, altitude: -18, mean: mean, col: col).level
            let power = zip(levels,mean).map(*)
            XCTAssertEqual(power.reduce(0,+), 1, accuracy: 1e-9)
            let balance = power[2] - power[0]
            let threshold = Double(Float(0.20))
            let fraction = min(1, max(0, (abs(side) - threshold) / (0.33 - threshold)))
            XCTAssertEqual(balance, fraction * side, accuracy: 1e-9)
            XCTAssertGreaterThanOrEqual(balance, previous)
            previous = balance
        }
        for i in mix.fixtures.indices {
            let position = try XCTUnwrap(mix.fixtures[i].source).direction
            mix.fixtures[i].source = .init(direction: position, kind: "point")
        }
        let practicals = mix.fitDirection(recipe, side: -0.7, altitude: -18, mean: mean, col: col)
        XCTAssertEqual(practicals.level[0] * mean[0], 0.7, accuracy: 1e-9)
        for i in mix.fixtures.indices { mix.fixtures[i].source = nil }
        XCTAssertEqual(mix.fitDirection(recipe, side: 0.8, altitude: 20, mean: mean, col: col).level, recipe.level)
    }

    // Asset integration. The original EXRs are distributed separately from SwiftPM.
    func testBenchSwitchesOnInstalledRoomAssets() throws {
        guard let root = ProcessInfo.processInfo.environment["SIDE_TEST_PLACES"] else {
            throw XCTSkip("Set SIDE_TEST_PLACES to the directory containing the three original room sets.")
        }
        for name in ["b12_it20_tall", "b13_08_r8", "b14_10_r8"] {
            try checkRoom(URL(fileURLWithPath: root).appendingPathComponent(name))
        }
    }

    private func loadRig(_ folder: URL) throws -> (StateMix, [CGFloat], [[CGFloat]]) {
        let mix = StateMix(), context = CIContext(), space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("set.json"))) as? [String:Any])
        let rig = try XCTUnwrap(json["lights3d"] as? [String:Any])
        let h = try XCTUnwrap(rig["head"] as? [Double]), head = SIMD3(h[0],h[1],h[2])
        var mean = [CGFloat](), col = [[CGFloat]]()
        for f in try XCTUnwrap(json["fixtures"] as? [[String:Any]]) {
            let name = try XCTUnwrap(f["name"] as? String)
            var rgb = SIMD3<Double>.zero
            if let file = f["person"] as? String {
                let image = try XCTUnwrap(CIImage(contentsOf: folder.appendingPathComponent(file)))
                let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey:CIVector(cgRect:image.extent)])
                var p = SIMD4<Float>.zero
                context.render(average, toBitmap:&p, rowBytes:16, bounds:CGRect(x:0,y:0,width:1,height:1), format:.RGBAf, colorSpace:space)
                rgb = SIMD3(Double(p.x),Double(p.y),Double(p.z)) / Double(max(0.0001,p.w))
            }
            let y = simd_dot(rgb, SIMD3(0.2126,0.7152,0.0722))
            let baked = (f["plate"] as? String).flatMap { Double($0.prefix(while: { $0.isNumber })) }
            mix.fixtures.append(.init(name:name, at:mean.count, level:try XCTUnwrap(f["level"] as? Double),
                mired:1e6 / (try XCTUnwrap(f["kelvin"] as? Double)), baked:baked, sun:false, lit:true,
                source:SeatSource.read(rig[name],head:head)))
            mean.append(y)
            col.append(y > 0 ? [rgb.x/y,rgb.y/y,rgb.z/y] : [1,1,1])
        }
        mix.states = try XCTUnwrap(mix.decodeRecipes(json, mean: mean, col: col))
        return (mix, mean, col)
    }

    func testUnconfirmedSidePreservesDiffuseLevelsInAllThreeRooms() throws {
        guard let root = ProcessInfo.processInfo.environment["SIDE_TEST_PLACES"] else {
            throw XCTSkip("The room fixtures are installed separately.")
        }
        for name in ["b12_it20_tall", "b13_08_r8", "b14_10_r8"] {
            let (mix, mean, col) = try loadRig(URL(fileURLWithPath: root).appendingPathComponent(name))
            for sensors in [false, true] {
                mix.resetCamera()
                mix.test = ["STATE_ALT": 39]
                if sensors { mix.test["STATE_LUX"] = 618; mix.test["STATE_K"] = 6519 }
                let state = sensors && mix.states["overcast"] != nil ? "overcast" : "day"
                let recipe = try XCTUnwrap(mix.states[state])
                let authored = recipe.level.map { Double(($0 * 1000).rounded() / 1000).bitPattern }
                mix.sunOwner = state
                func step(_ side: Double?, _ tick: Int) throws -> [UInt64] {
                    mix.test["STATE_SIDE"] = side
                    let seen = mix.seen(at: Double(tick), solarAltitude: 0)
                    mix.applied = StateRule.shares(seen, available: Array(mix.states.keys))
                    XCTAssertEqual(mix.applied, [state: 1])
                    mix.updateDirection(seen: seen, elapsed: 1, mean: mean, col: col)
                    return try XCTUnwrap(mix.targetRecipe).level.map { Double($0).bitPattern }
                }
                XCTAssertEqual(try step(nil, 0), authored, name)
                // A soft measurement replaces direct sun with diffuse light.
                // A missing reading above must still preserve the original recipe.
                let diffuse = try step(-0.19, 1)
                let expected = mix.states["overcast"] ?? recipe
                for (bits, level) in zip(diffuse, expected.level) {
                    XCTAssertEqual(Double(bitPattern: bits), level, accuracy: 0.00051, name)
                }
                for tick in 2...12 { XCTAssertEqual(try step(-0.19, tick), diffuse, name) }
                for tick in 13...24 { XCTAssertEqual(try step(Double(Float(0.20)), tick), diffuse, name) }
                for tick in 25...34 { XCTAssertEqual(try step(0.8, tick), diffuse, name) }
                XCTAssertNotEqual(try step(0.8, 35), diffuse, name)
                XCTAssertNotEqual(try step(0.05, 36), diffuse, name)
                XCTAssertEqual(mix.confirmedSide, 0.8)
                for tick in 37...120 { _ = try step(0.05, tick) }
                XCTAssertEqual(try step(0.05, 121), diffuse, name)
            }
        }
    }

    private func checkRoom(_ folder: URL) throws {
        let (mix, mean, col) = try loadRig(folder)
        mix.applied = ["day": 1]
        mix.sunOwner = "day"
        let recipe = mix.blendedRecipe(count: mean.count)
        let diffuse = mix.fitDirection(recipe, side: 0, altitude: 35, mean: mean, col: col)
        for sign in [-1.0, 1.0] {
            let side = sign * (StateRule.softSide + 1e-10)
            let fitted = mix.fitDirection(recipe, side: side, altitude: 35, mean: mean, col: col)
            for (original, adjusted) in zip(diffuse.level, fitted.level) {
                XCTAssertEqual(adjusted, original, accuracy: 1e-6, folder.lastPathComponent)
            }
        }
        func levels(_ side: Double, sensors: Bool, altitude: Double = 35) throws -> StateMix.Recipe {
            mix.resetCamera()
            mix.test = ["STATE_ALT":altitude, "STATE_SIDE":side]
            if sensors {
                mix.test["STATE_LUX"] = altitude > 0 ? 400 : 14
                mix.test["STATE_K"] = altitude > 0 ? 5500 : 2917
            }
            var seen = mix.seen(at:0,solarAltitude:0)
            for time in stride(from:0.5,through:120,by:0.5) {
                seen = mix.seen(at:time,solarAltitude:0)
                let shares = StateRule.shares(seen, available: Array(mix.states.keys))
                mix.applied = shares
                mix.updateDirection(seen:seen, elapsed:0.5, mean:mean, col:col)
            }
            return try XCTUnwrap(mix.targetRecipe)
        }
        let left = try levels(-0.5,sensors:true), right = try levels(0.5,sensors:true), even = try levels(0,sensors:true)
        XCTAssertEqual(left.level, try levels(-0.5,sensors:false).level)
        XCTAssertEqual(right.level, try levels(0.5,sensors:false).level)
        XCTAssertEqual(even.level, try levels(0,sensors:false).level)
        func light(_ fitted: StateMix.Recipe) -> (power: Double, moment: Double) {
            let wb = PersonLight.gain(mired: fitted.cam)
            var power = 0.0, moment = 0.0
            for f in mix.fixtures {
                let i = f.at, tint = f.plateGain(mired: fitted.mired[i])
                let rgb = (0..<3).map { col[i][$0] * tint[$0] / wb[$0] }
                let y = fitted.level[i] * mean[i] * (0.2126*rgb[0] + 0.7152*rgb[1] + 0.0722*rgb[2])
                power += y
                moment += y * (f.source?.x ?? 0)
            }
            return (power, moment / power)
        }
        XCTAssertLessThan(light(left).moment, 0, folder.lastPathComponent)
        XCTAssertGreaterThan(light(right).moment, 0, folder.lastPathComponent)
        // Direction redistributes the available power after the daylight mix
        // has selected its white point and the share of direct sunlight.
        let keySign = (mix.authoredDayKey(mean: mean) ?? 0) < 0 ? -1.0 : 1.0
        for (side, fitted) in [(-0.5, left), (0.5, right), (0.0, even)] {
            let sun = StateRule.ramp(side * keySign, StateRule.softSide, StateRule.hardSideFull)
            let base = mix.states["overcast"] == nil ? recipe :
                mix.blendedRecipe(count: mean.count, shares: ["day": sun, "overcast": 1 - sun])
            XCTAssertEqual(light(fitted).power, light(base).power, accuracy: 1e-9)
        }
        _ = try levels(0.5, sensors: false)
        mix.test["STATE_SIDE"] = -0.5
        let turn = mix.seen(at: 120.5, solarAltitude: 35)
        XCTAssertEqual(turn.side, 0.5)
        mix.updateDirection(seen: turn, elapsed: 0.5, mean: mean, col: col)
        for (held, before) in zip(try XCTUnwrap(mix.targetRecipe).level, right.level) {
            XCTAssertEqual(held, before, accuracy: 0.00001)
        }
        print("Bench \(folder.lastPathComponent): left \(light(left)), even \(light(even)), right \(light(right)), authored seat \(light(recipe).power)")
        mix.applied = ["day":0.4, (mix.states["night"] != nil ? "night" : "evening"):0.6]
        let blended = mix.blendedRecipe(count: mean.count)
        let fit = mix.fitDirection(blended, side: -0.6, altitude: 0, mean: mean, col: col)
        let cameraGain = PersonLight.gain(mired: blended.cam)
        let viewed = col.map { color in zip(color, cameraGain).map { $0 / $1 } }
        XCTAssertEqual(mix.seatLight(blended,mean:mean,col:viewed).0,
                       mix.seatLight(fit,mean:mean,col:viewed).0, accuracy: 1e-9)
        let night = try levels(0.8,sensors:false,altitude:-20)
        XCTAssertEqual(night.level, try levels(0.8,sensors:true,altitude:-20).level)
        let warm = try levels(0.19,sensors:true,altitude:-25)
        XCTAssertEqual(warm.level, try levels(0.19,sensors:false,altitude:-25).level)
        print("Warm sensor and nil \(folder.lastPathComponent): " + zip(mix.fixtures,warm.level).map { String(format:"%@ %.6f",$0.name,$1) }.joined(separator:" "))
        for f in mix.fixtures where f.source?.kind == "sun" {
            XCTAssertEqual(even.level[f.at], 0)
            XCTAssertEqual(night.level[f.at], 0)
        }
    }
}
