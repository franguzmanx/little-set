import CoreML
import CoreVideo
import XCTest
@testable import LiveSplat

final class DepthModeSwitchTests: XCTestCase {
    private func makeBGRAFrame(width: Int = 64, height: Int = 48) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pb)
    }

    private func makeMatte(width: Int = 128, height: Int = 72, fill: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, nil, &pb)
        XCTAssertEqual(status, kCVReturnSuccess)
        let matte = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(matte, [])
        defer { CVPixelBufferUnlockBaseAddress(matte, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(matte)
        for y in 0..<height {
            for x in 0..<width {
                base[y * stride + x] = fill(x, y)
            }
        }
        return matte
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

    func testExitRejectsLateRescueEvenAfterPresenterReturns() throws {
        let camera = try makeBGRAFrame()
        let present = try makeMatte { x, y in x > 40 && x < 80 && y > 10 ? 255 : 0 }
        let empty = try makeMatte { x, y in x == 50 && y == 40 ? 255 : 0 }
        var reference = BackgroundEvidence()
        let rescue = ForegroundRescue(mode: .off)
        let old = ForegroundRescue.ProbeResult(buffer: present)
        XCTAssertTrue(rescue.publish(old, at: 1, generation: 0))
        XCTAssertNil(rescue.currentMask(at: 0.99))
        XCTAssertNotNil(rescue.currentMask(at: 1.01))
        let gone = try XCTUnwrap(reference.observe(camera: camera, matte: empty, frame: 1))
        XCTAssertFalse(gone.hasPresenter)
        rescue.submit(camera: camera, personMask: empty, faceBox: nil, rejectedFaces: [],
                      background: gone, at: 1.03)
        XCTAssertNil(rescue.currentMask(at: 1.03))
        let returned = try XCTUnwrap(reference.observe(camera: camera, matte: present, frame: 2))
        XCTAssertTrue(returned.hasPresenter)
        XCTAssertFalse(rescue.publish(old, at: 1.01, generation: 0))
        XCTAssertNil(rescue.currentMask(at: 1.06))
        XCTAssertTrue(rescue.publish(.init(buffer: present), at: 1.07, generation: 1))
        XCTAssertNotNil(rescue.currentMask(at: 1.08))
        XCTAssertTrue(rescue.publish(.init(), at: 1.09, generation: 1))
        XCTAssertNil(rescue.currentMask(at: 1.10))
    }

    func testRestartedCameraClockDoesNotReviveARescue() throws {
        let camera = try makeBGRAFrame()
        let empty = try makeMatte { _, _ in 0 }
        let mask = try makeMatte { _, _ in 255 }
        let rescue = ForegroundRescue(mode: .gated)
        rescue.submit(camera: camera, personMask: empty, faceBox: nil, rejectedFaces: [],
                      at: 2, waitForGatedReplay: true)
        XCTAssertTrue(rescue.publish(.init(buffer: mask), at: 2, generation: 0))
        XCTAssertNotNil(rescue.currentMask(at: 2.01))
        rescue.submit(camera: camera, personMask: empty, faceBox: nil, rejectedFaces: [],
                      at: 1.98, waitForGatedReplay: true)
        XCTAssertFalse(rescue.publish(.init(buffer: mask), at: 2, generation: 0))
        XCTAssertNil(rescue.currentMask(at: 2.02))
    }

    func testSidewaysMovementDoesNotLeaveOldHeadInDepthCache() throws {
        let rescue = ForegroundRescue(mode: .off)
        let matte = try makeMatte(width: 256, height: 256) { x, y in
            (100...156).contains(x) && y >= 64 ? 255 : 0
        }
        var alpha = [UInt8](repeating: 0, count: 256 * 256)
        var depth = [Float](repeating: 0.12, count: alpha.count)
        for y in 64...255 {
            for x in 100...156 { depth[y * 256 + x] = 0.52 }
            if y < 110 {
                for x in 82...138 {
                    alpha[y * 256 + x] = 255
                    depth[y * 256 + x] = 0.52
                }
            }
        }
        let face = CGRect(x: 0.40, y: 0.50, width: 0.20, height: 0.25)
        func visible(_ time: Double) -> Bool {
            rescue.composeSync(personMask: matte, depth: depth, faceBox: face, at: time) != nil
        }
        let empty = [UInt8](repeating: 0, count: alpha.count)
        XCTAssertTrue(rescue.publish(.init(foreground: (alpha, empty)), at: 1, generation: 0))
        XCTAssertFalse(visible(0.99))
        XCTAssertTrue(visible(1.01))
        XCTAssertTrue(rescue.publish(.init(), at: 1.02, generation: 0))
        XCTAssertFalse(visible(1.03))
        XCTAssertTrue(rescue.publish(.init(foreground: (alpha, alpha)), at: 1.04, generation: 0))
        XCTAssertFalse(visible(1.05))
    }

    func testDepthModeParsingDefaultsToGatedAndRecognizesOnOffAndGated() {
        XCTAssertEqual(DepthMode.parse(nil), .gated)
        XCTAssertEqual(DepthMode.parse(""), .gated)
        XCTAssertEqual(DepthMode.parse("   "), .gated)
        XCTAssertEqual(DepthMode.parse("unknown-value"), .gated)

        XCTAssertEqual(DepthMode.parse("on"), .on)
        XCTAssertEqual(DepthMode.parse("ON"), .on)
        XCTAssertEqual(DepthMode.parse("1"), .on)
        XCTAssertEqual(DepthMode.parse("true"), .on)
        XCTAssertEqual(DepthMode.parse("always"), .on)

        XCTAssertEqual(DepthMode.parse("off"), .off)
        XCTAssertEqual(DepthMode.parse(" OFF "), .off)
        XCTAssertEqual(DepthMode.parse("0"), .off)
        XCTAssertEqual(DepthMode.parse("false"), .off)
        XCTAssertEqual(DepthMode.parse("disabled"), .off)
        XCTAssertEqual(DepthMode.parse("none"), .off)

        XCTAssertEqual(DepthMode.parse("gated"), .gated)
        XCTAssertEqual(DepthMode.parse("GATED"), .gated)
        XCTAssertEqual(DepthMode.parse("lazy"), .gated)
        XCTAssertEqual(DepthMode.parse("auto"), .gated)
        XCTAssertEqual(DepthMode.parse("conditional"), .gated)
    }

    func testComputeModeAndIdleFgProbeDefaultsAndOverrides() {
        let suite = "com.littleset.tests.depthmode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(NearFieldDepth.resolveComputeMode(environment: [:], defaults: defaults), .gpu)
        XCTAssertEqual(NearFieldDepth.ComputeMode.ane.mlComputeUnits, .cpuAndNeuralEngine)
        XCTAssertEqual(NearFieldDepth.ComputeMode.gpu.mlComputeUnits, .cpuAndGPU)
        XCTAssertEqual(NearFieldDepth.ComputeMode.all.mlComputeUnits, .all)
        XCTAssertEqual(ForegroundRescue.resolveFgProbeIdleHz(environment: [:], defaults: defaults), 16.7, accuracy: 1e-6)

        defaults.set("ane", forKey: NearFieldDepth.computeDefaultsKey)
        defaults.set(4.0, forKey: ForegroundRescue.fgProbeIdleHzDefaultsKey)
        defaults.set("on", forKey: DepthMode.defaultsKey)
        XCTAssertEqual(NearFieldDepth.resolveComputeMode(environment: [:], defaults: defaults), .ane)
        XCTAssertEqual(ForegroundRescue.resolveFgProbeIdleHz(environment: [:], defaults: defaults), 4.0, accuracy: 1e-6)
        XCTAssertEqual(DepthMode.resolve(environment: [:], defaults: defaults), .on)

        let env = [
            "LS_DEPTH_MODE": "gated",
            "LS_DEPTH_COMPUTE": "all",
            "LS_FG_PROBE_IDLE_HZ": "4"
        ]
        XCTAssertEqual(DepthMode.resolve(environment: env, defaults: defaults), .gated)
        XCTAssertEqual(NearFieldDepth.resolveComputeMode(environment: env, defaults: defaults), .all)
        XCTAssertEqual(ForegroundRescue.resolveFgProbeIdleHz(environment: env, defaults: defaults), 4.0, accuracy: 1e-6)

        let rescueGatedThrottled = ForegroundRescue(mode: .gated, computeMode: .gpu, fgProbeIdleHz: 4.0)
        XCTAssertEqual(rescueGatedThrottled.fgProbeInterval(active: false, lowPowerMode: false), 0.25, accuracy: 1e-6)
        XCTAssertEqual(rescueGatedThrottled.fgProbeInterval(active: true, lowPowerMode: false), ForegroundRescue.minInterval, accuracy: 1e-6)
        XCTAssertEqual(rescueGatedThrottled.fgProbeInterval(active: true, lowPowerMode: true), 0.14, accuracy: 1e-6)

        let rescueGatedDefault = ForegroundRescue(mode: .gated)
        XCTAssertEqual(rescueGatedDefault.fgProbeInterval(active: false, lowPowerMode: false), ForegroundRescue.minInterval, accuracy: 1e-6)

        let rescueOn = ForegroundRescue(mode: .on, computeMode: .gpu, fgProbeIdleHz: 4.0)
        XCTAssertEqual(rescueOn.fgProbeInterval(active: false, lowPowerMode: false), ForegroundRescue.minInterval, accuracy: 1e-6)
    }

    func testOffModeLoadsZeroModelAllocatesZeroBuffersAndReturnsNilCleanly() throws {
        let camera = try makeBGRAFrame()
        let depth = NearFieldDepth(mode: .off)
        XCTAssertTrue(depth.isDisabled)
        XCTAssertFalse(depth.ready)

        depth.load(wait: true)
        depth.load(wait: false)
        XCTAssertEqual(depth.loadAttempts, 0, "LS_DEPTH_MODE=off must never attempt to load DepthAnythingV2SmallF16")
        XCTAssertFalse(depth.ready)
        XCTAssertFalse(depth.hasAllocatedBuffers)

        let pred = depth.predict(camera: camera, outWidth: ForegroundRescue.depthWorkWidth,
                                 outHeight: ForegroundRescue.depthWorkHeight)
        XCTAssertNil(pred)
        XCTAssertEqual(depth.predictionCount, 0)
        XCTAssertEqual(depth.loadAttempts, 0)
        XCTAssertFalse(depth.hasAllocatedBuffers, "LS_DEPTH_MODE=off must allocate 0 depth/vImage/scaledPB buffers")

        let rescue = ForegroundRescue(mode: .off)
        rescue.warmUp()
        let task = rescue.startDepth(camera: camera, at: 1.0, waitForLoad: true)
        XCTAssertNil(task, "LS_DEPTH_MODE=off must not schedule any DepthTask")
        XCTAssertEqual(rescue.depthLoadAttempts, 0)
        XCTAssertEqual(rescue.depthPredictionCount, 0)
        XCTAssertFalse(rescue.depthHasAllocatedBuffers)

        // PresenterMatte must cleanly accept depth: nil without crashing or altering clean lone presenter output.
        let matte = try makeMatte { x, y in
            (y >= 14 && (44..<84).contains(x)) ? 255 : 0
        }
        var presenter = PresenterMatte()
        presenter.observe([CGRect(x: 0.42, y: 0.22, width: 0.16, height: 0.26)], frame: 1)
        let selection = presenter.selection(in: matte, rescue: nil, depth: nil, camera: camera, frame: 1)
        XCTAssertNil(selection, "Clean lone presenter with depth: nil keeps native Vision matte untouched")
    }

    func testGatedStateMachineCooldownAndClockReset() {
        var gate = DepthGate(cooldownSeconds: 1.0)
        XCTAssertFalse(gate.isActive(at: 0.0))
        XCTAssertFalse(gate.isActive(at: 10.0))
        XCTAssertEqual(gate.triggerCount, 0)
        XCTAssertNil(gate.lastReason)

        // First trigger transitions inactive -> active and holds for 1.0 s.
        let woke1 = gate.trigger(.fgDeficit, at: 10.0)
        XCTAssertTrue(woke1)
        XCTAssertTrue(gate.isActive(at: 10.0))
        XCTAssertTrue(gate.isActive(at: 10.5))
        XCTAssertTrue(gate.isActive(at: 11.0))
        XCTAssertFalse(gate.isActive(at: 11.01))
        XCTAssertEqual(gate.lastReason, .fgDeficit)
        XCTAssertEqual(gate.triggerCount, 1)

        // Re-triggering while active extends cooldown without reporting a fresh wake transition.
        let woke2 = gate.trigger(.multiPerson, at: 10.8)
        XCTAssertFalse(woke2)
        XCTAssertTrue(gate.isActive(at: 11.5))
        XCTAssertTrue(gate.isActive(at: 11.8))
        XCTAssertFalse(gate.isActive(at: 11.81))
        XCTAssertEqual(gate.lastReason, .multiPerson)
        XCTAssertEqual(gate.triggerCount, 2)

        // Clock jump backwards (e.g. camera PTS restart) expires the old window safely.
        XCTAssertFalse(gate.isActive(at: 0.2))

        // Reset clears all state.
        gate.reset()
        XCTAssertFalse(gate.isActive(at: 10.9))
        XCTAssertEqual(gate.triggerCount, 0)
        XCTAssertNil(gate.lastReason)
    }

    func testWeakTriggerCanWakeImmediatelyAndUseAShorterHold() {
        var gate = DepthGate(shortWeakHold: true)
        XCTAssertTrue(gate.trigger(.weakFarPatch, at: 1.0))
        XCTAssertTrue(gate.isActive(at: 1.0))
        XCTAssertTrue(gate.isActive(at: 1.25))
        XCTAssertFalse(gate.isActive(at: 1.251))

        XCTAssertFalse(gate.trigger(.weakFarPatch, at: 1.125))
        XCTAssertTrue(gate.isActive(at: 1.375))
        let expired = gate.checkActive(at: 1.376)
        XCTAssertFalse(expired.active)
        XCTAssertTrue(expired.wentToSleep)
        XCTAssertEqual(gate.wakeCount, 1)
        XCTAssertEqual(gate.sleepCount, 1)
    }

    func testWeakTriggerPreservesStrongerDeadlineAndDefaultCooldowns() {
        var gate = DepthGate(shortWeakHold: true)
        XCTAssertTrue(gate.trigger(.detachedIsland, at: 10))
        XCTAssertFalse(gate.trigger(.weakFarPatch, at: 10.1))
        XCTAssertTrue(gate.isActive(at: 11))
        XCTAssertFalse(gate.isActive(at: 11.001))

        XCTAssertTrue(gate.trigger(.weakFarPatch, at: 1))
        XCTAssertEqual(gate.activeUntil, 1.25)

        var baseline = DepthGate(shortWeakHold: false)
        XCTAssertTrue(baseline.trigger(.weakFarPatch, at: 1))
        XCTAssertEqual(baseline.activeUntil, 2)

        var custom = DepthGate(cooldownSeconds: 0.125, shortWeakHold: true)
        XCTAssertTrue(custom.trigger(.weakFarPatch, at: 1))
        XCTAssertEqual(custom.activeUntil, 1.125)
    }

    func testGatedForegroundRescueSkipsLoadAndPredictionWhenIdle() throws {
        let camera = try makeBGRAFrame()
        let rescue = ForegroundRescue(mode: .gated, gateCooldown: 1.0)

        // warmUp in gated mode must NOT eagerly load the model.
        rescue.warmUp()
        XCTAssertEqual(rescue.depthLoadAttempts, 0)
        XCTAssertFalse(rescue.isDepthGateActive(at: 0.0))

        // Normal talking frames without triggers run 0 depth predictions and never load the model.
        for i in 0..<10 {
            let t = Double(i) * (1.0 / 30.0)
            XCTAssertNil(rescue.startDepth(camera: camera, at: t, waitForLoad: false))
        }
        XCTAssertEqual(rescue.depthLoadAttempts, 0)
        XCTAssertEqual(rescue.depthPredictionCount, 0)

        // Trigger activates gate for 1.0 s, then expires back to inactive.
        rescue.noteGateTrigger(.fgDeficit, at: 2.0)
        XCTAssertTrue(rescue.isDepthGateActive(at: 2.0))
        XCTAssertTrue(rescue.isDepthGateActive(at: 2.95))
        XCTAssertFalse(rescue.isDepthGateActive(at: 3.05))
        XCTAssertEqual(rescue.depthGateLastReason, .fgDeficit)
        XCTAssertEqual(rescue.depthGateTriggerCount, 1)

        rescue.reset()
        XCTAssertFalse(rescue.isDepthGateActive(at: 2.5))
        XCTAssertEqual(rescue.depthGateTriggerCount, 0)
    }

    func testGatedUncertaintyTriggerProtectsBareHandAndHairWhileWakingOnHeldObjectAndFaceHole() {
        let w = 256, h = 256
        let faceBox = CGRect(x: 0.35, y: 0.55, width: 0.18, height: 0.22)

        // 1. Bare open hand with spread fingers + 2 px fgAlpha rim lag: MUST NOT trigger (Rule 4).
        var person = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)
        fillRect(&person, width: w, height: h, x0: 90, y0: 58, x1: 136, y1: 114, value: 255)
        fillRect(&person, width: w, height: h, x0: 64, y0: 114, x1: 162, y1: 255, value: 255)
        // Spread fingers
        fillRect(&person, width: w, height: h, x0: 168, y0: 155, x1: 224, y1: 215, value: 255)
        for f in 0..<4 {
            let fx = 168 + f * 15
            fillRect(&person, width: w, height: h, x0: fx, y0: 116, x1: fx + 9, y1: 155, value: 255)
        }
        // Thin 2 px fgAlpha rim + bridged 5 px finger gaps
        fillRect(&fgLabels, width: w, height: h, x0: 88, y0: 56, x1: 138, y1: 114, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 62, y0: 114, x1: 164, y1: 255, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 166, y0: 114, x1: 226, y1: 217, value: 1)
        for i in fgLabels.indices where fgLabels[i] == 1 { fgAlpha[i] = 255 }

        let handTrigger = ForegroundRescue.detectUncertaintyTrigger(
            fgAlpha: fgAlpha, labels: fgLabels, personMask: person,
            width: w, height: h, faceBox: faceBox
        )
        XCTAssertNil(handTrigger, "Rule 4: bare open hand, spread fingers, and thin rim lag must not wake depth")

        // 2. Thick held phone in front of chest (personMask translucent 80, fgAlpha solid 255): MUST wake depth.
        var phonePerson = person
        fillRect(&phonePerson, width: w, height: h, x0: 95, y0: 145, x1: 132, y1: 205, value: 80)
        let phoneTrigger = ForegroundRescue.detectUncertaintyTrigger(
            fgAlpha: fgAlpha, labels: fgLabels, personMask: phonePerson,
            width: w, height: h, faceBox: faceBox
        )
        XCTAssertEqual(phoneTrigger, .fgDeficit)

        // 3. Enclosed interior face hole (personMask drops to 90 inside solid face, fgAlpha=0): MUST wake depth.
        var holePerson = [UInt8](repeating: 0, count: w * h)
        let emptyFg = [UInt8](repeating: 0, count: w * h)
        fillRect(&holePerson, width: w, height: h, x0: 90, y0: 58, x1: 136, y1: 114, value: 255)
        fillRect(&holePerson, width: w, height: h, x0: 64, y0: 114, x1: 162, y1: 255, value: 255)
        fillRect(&holePerson, width: w, height: h, x0: 108, y0: 78, x1: 118, y1: 90, value: 90)
        let holeTrigger = ForegroundRescue.detectUncertaintyTrigger(
            fgAlpha: emptyFg, labels: emptyFg, personMask: holePerson,
            width: w, height: h, faceBox: faceBox
        )
        XCTAssertEqual(holeTrigger, .faceHole)
    }

    func testPresenterMatteUncertaintyDetectorFiresOnBystanderDetachedIslandAndSoftShoulderPatch() throws {
        let camera = try makeBGRAFrame()
        let face = CGRect(x: 0.42, y: 0.22, width: 0.16, height: 0.26)

        // 1. Clean lone presenter -> nil trigger.
        let cleanMatte = try makeMatte { x, y in
            (y >= 14 && (44..<84).contains(x)) ? 255 : 0
        }
        var presenter = PresenterMatte()
        presenter.observe([face], frame: 1)
        _ = presenter.selection(in: cleanMatte, camera: camera, frame: 1, trackUncertainty: true)
        XCTAssertNil(presenter.depthTrigger)

        // 2. Detached island (e.g. unfaced second person entering or detached foreground object) -> .detachedIsland.
        let islandMatte = try makeMatte { x, y in
            if y >= 14 && (44..<84).contains(x) { return 255 }
            if (20..<40).contains(y) && (98..<114).contains(x) { return 255 }
            return 0
        }
        _ = presenter.selection(in: islandMatte, camera: camera, frame: 2, trackUncertainty: true)
        XCTAssertEqual(presenter.depthTrigger, .detachedIsland)

        // 3. Broad soft shoulder cushion patch (alpha 140 beside right shoulder) -> .weakFarPatch.
        let cushionMatte = try makeMatte { x, y in
            if y >= 14 && (44..<84).contains(x) { return 255 }
            if (38..<64).contains(y) && (84..<98).contains(x) { return 140 }
            return 0
        }
        var cushionPresenter = PresenterMatte()
        cushionPresenter.observe([face], frame: 1)
        _ = cushionPresenter.selection(in: cushionMatte, camera: camera, frame: 1, trackUncertainty: true)
        XCTAssertEqual(cushionPresenter.depthTrigger, .weakFarPatch)

        // 4. Active bystander face detected -> .multiPerson.
        var multiPresenter = PresenterMatte()
        multiPresenter.observe([face, CGRect(x: 0.78, y: 0.28, width: 0.08, height: 0.12)], frame: 1)
        _ = multiPresenter.selection(in: cleanMatte, camera: camera, frame: 1, trackUncertainty: true)
        XCTAssertEqual(multiPresenter.depthTrigger, .multiPerson)
    }

    // The same camera samples are visible through the moving fingers.
    // Only the hand and the optional object differ from the clear view.
    private func waveBackground(holdingObject: Bool = false) throws -> BackgroundEvidence.Matches {
        let camera = try makeBGRAFrame(width: 128, height: 72)
        func paint(waving: Bool) throws {
            CVPixelBufferLockBaseAddress(camera, [])
            defer { CVPixelBufferUnlockBaseAddress(camera, []) }
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(camera)).assumingMemoryBound(to: UInt32.self)
            let stride = CVPixelBufferGetBytesPerRow(camera) / 4
            for y in 0..<72 {
                for x in 0..<128 {
                    let finger = (84..<104).contains(x) && (x - 84) % 5 < 2 && (32..<48).contains(y)
                    let palm = (84..<104).contains(x) && (48..<64).contains(y)
                    let object = holdingObject && (54..<74).contains(x) && (40..<62).contains(y)
                    let wall: UInt32 = x % 2 == 0 ? 0xff806040 : 0xffbbbbbb
                    pixels[y * stride + x] = waving && (finger || palm || object) ? 0xfff9f8f7 : wall
                }
            }
        }
        var reference = BackgroundEvidence()
        let clear = try makeMatte { x, y in
            (44..<84).contains(x) && y >= 14 ? 255 : 0
        }
        try paint(waving: false)
        for frame in 1...15 {
            _ = reference.observe(camera: camera, matte: clear, frame: frame)
        }
        try paint(waving: true)
        return try XCTUnwrap(reference.observe(camera: camera, matte: clear, frame: 16))
    }

    func testSoftWaveOverRecordedBackgroundDoesNotWakeRearGuard() throws {
        let camera = try makeBGRAFrame()
        let matte = try makeMatte { x, y in
            if (44..<84).contains(x) && y >= 14 { return 255 }
            if (84..<104).contains(x) && (32..<64).contains(y) {
                return y >= 48 || (x - 84) % 5 < 2 ? 255 : 135
            }
            if (84..<104).contains(x) && (25..<32).contains(y) { return 120 }
            return 0
        }
        let face = CGRect(x: 0.42, y: 0.22, width: 0.16, height: 0.26)
        var presenter = PresenterMatte()
        presenter.observe([face], frame: 1)
        _ = presenter.selection(in: matte, camera: camera, frame: 1, trackUncertainty: true)
        XCTAssertEqual(presenter.depthTrigger, .weakFarPatch)
        _ = presenter.selection(in: matte, camera: camera, frame: 2,
                                background: try waveBackground(), trackUncertainty: true)
        XCTAssertNil(presenter.depthTrigger)
    }

    func testRaisedHandAndMugUseIndependentRescueEvidence() throws {
        let face = CGRect(x: 0.42, y: 0.45, width: 0.16, height: 0.26)
        for holdingObject in [false, true] {
            let background = try waveBackground(holdingObject: holdingObject)
            for side in [256, 512] {
                var person = [UInt8](repeating: 0, count: side * side)
                var fg = person
                var depth = [Float](repeating: 0.1, count: person.count)
                for i in person.indices {
                    let x = (i % side) * 128 / side, y = (i / side) * 72 / side
                    let body = (44..<84).contains(x) && y >= 14
                    let hand = (84..<104).contains(x) && (32..<64).contains(y)
                    let mug = holdingObject && (54..<74).contains(x) && (40..<62).contains(y)
                    if body || hand {
                        fg[i] = 255
                        person[i] = body || y >= 48 || (x - 84) % 5 < 2 ? 255 : 0
                        depth[i] = hand || mug ? 0.95 : 0.5
                        if mug { person[i] = 65 }
                    }
                    // Vision merges a strip of room above the fingertips into the presenter.
                    if (84..<104).contains(x) && (24..<32).contains(y) {
                        person[i] = 80
                        fg[i] = 255
                        depth[i] = 0.95
                    }
                }
                let labels: [UInt8] = fg.map { $0 == 0 ? 0 : 1 }
                if !holdingObject {
                    let withoutReference = ForegroundRescue.detectUncertaintyTrigger(
                        fgAlpha: fg, labels: labels, personMask: person,
                        width: side, height: side, faceBox: face)
                    XCTAssertEqual(withoutReference, .fgDeficit)
                }
                var supported = fg
                background.excludeStationary(&supported, width: side, height: side)
                let legacy = ForegroundRescue.composeRescueMask(
                    fgAlpha: supported, labels: labels, personMask: person, width: side, height: side,
                    faceBox: face, attachedInstances: [])
                let reason = ForegroundRescue.detectUncertaintyTrigger(
                    fgAlpha: supported, labels: labels, personMask: person,
                    width: side, height: side, faceBox: face, rescueBytes: legacy)
                XCTAssertEqual(reason, holdingObject ? .fgDeficit : nil)
                var scratch = ForegroundRescue.ComposeScratch()
                ForegroundRescue.composeDepthAnchoredRescueMask(
                    fgAlpha: fg, labels: labels, personMask: person, depth: depth,
                    width: side, height: side, faceBox: face, background: background, scratch: &scratch)
                for rescue in [legacy, scratch.out] {
                    let changed = rescue.indices.filter { rescue[$0] > 0 && $0 % side >= 84 * side / 128 }
                    XCTAssertEqual(changed.count, 0)
                    if holdingObject {
                        XCTAssertEqual(rescue[side * 3 / 4 * side + side / 2], 255)
                    } else {
                        XCTAssertFalse(rescue.contains { $0 != 0 })
                    }
                }
            }
        }
    }

    func testRule5NaturalBlurFloorRemainsIndependentOfDepthMode() {
        let floor = CameraLensFit.naturalFloor(wallMetres: 3.80, zoomScale: 1.0)
        XCTAssertEqual(floor, 0.70, accuracy: 1e-6, "Rule 5: natural blur floor at 3.8 m / 1x must stay ~0.70 px")
        let combined = CameraLensFit.combineBlur(dofFloor: floor, cameraResolutionSigma: 0, lowLightSigma: 0)
        XCTAssertGreaterThanOrEqual(combined, 0.70)
    }

    func testGatedCleanSceneIgnoresBackgroundInstancesSinglePixelSpecksAndNonDeficitAttached() {
        let w = 256, h = 256
        let faceBox = CGRect(x: 0.35, y: 0.55, width: 0.18, height: 0.22)

        var person = [UInt8](repeating: 0, count: w * h)
        var fgLabels = [UInt8](repeating: 0, count: w * h)
        var fgAlpha = [UInt8](repeating: 0, count: w * h)
        fillRect(&person, width: w, height: h, x0: 90, y0: 58, x1: 136, y1: 114, value: 255)
        fillRect(&person, width: w, height: h, x0: 64, y0: 114, x1: 162, y1: 255, value: 255)
        fillRect(&fgLabels, width: w, height: h, x0: 90, y0: 58, x1: 136, y1: 114, value: 1)
        fillRect(&fgLabels, width: w, height: h, x0: 64, y0: 114, x1: 162, y1: 255, value: 1)
        for i in fgLabels.indices where fgLabels[i] == 1 { fgAlpha[i] = 255 }

        // Add a background wall object (id=2, fgAlpha=0) touching the presenter silhouette,
        // plus a tiny 2x2 face dip (4 px < 16 px threshold), plus an attached instance already covered by personMask.
        fillRect(&fgLabels, width: w, height: h, x0: 163, y0: 80, x1: 210, y1: 160, value: 2)
        fillRect(&person, width: w, height: h, x0: 110, y0: 82, x1: 111, y1: 83, value: 110)

        let trigger = ForegroundRescue.detectUncertaintyTrigger(
            fgAlpha: fgAlpha, labels: fgLabels, personMask: person,
            width: w, height: h, faceBox: faceBox,
            attachedInstances: [3]
        )
        XCTAssertNil(trigger, "Clean scene with rejected bg instance, tiny 4px face dip, or covered attachedInstance must keep depth asleep")
    }

    func testGatedNoSelfLatchAndReturnToSleepAfterCooldown() throws {
        let w = 256, h = 256
        // 1. Small feather/speck rescue mask (< 40 strong pixels) MUST NOT sustain the gate.
        var tinyRescue = [UInt8](repeating: 0, count: w * h)
        fillRect(&tinyRescue, width: w, height: h, x0: 100, y0: 100, x1: 104, y1: 104, value: 200) // 25 px
        fillRect(&tinyRescue, width: w, height: h, x0: 10, y0: 10, x1: 40, y1: 40, value: 64)    // feathered < 128
        XCTAssertFalse(ForegroundRescue.hasSubstantialRescue(tinyRescue, width: w, height: h))

        // 2. Genuine held cup/sleeve rescue mask (>= 40 strong pixels) MUST sustain the gate.
        var cupRescue = [UInt8](repeating: 0, count: w * h)
        fillRect(&cupRescue, width: w, height: h, x0: 100, y0: 140, x1: 119, y1: 159, value: 255) // 400 px
        XCTAssertTrue(ForegroundRescue.hasSubstantialRescue(cupRescue, width: w, height: h))

        // 3. End-to-end ForegroundRescue wake -> active -> cooldown expires -> return to sleep (0 runs).
        let camera = try makeBGRAFrame()
        let rescue = ForegroundRescue(mode: .gated, gateCooldown: 1.0)
        // Clean frames before trigger: asleep, 0 loads, 0 runs.
        XCTAssertNil(rescue.startDepth(camera: camera, at: 0.0, frame: 1, waitForLoad: false))
        XCTAssertNil(rescue.startDepth(camera: camera, at: 0.5, frame: 15, waitForLoad: false))
        XCTAssertEqual(rescue.depthGateWakeCount, 0)
        XCTAssertEqual(rescue.depthGateSleepCount, 0)

        // Hard trigger wakes depth at t=1.0 s.
        XCTAssertTrue(rescue.noteGateTrigger(.fgDeficit, at: 1.0, frame: 30))
        XCTAssertTrue(rescue.isDepthGateActive(at: 1.5))
        XCTAssertEqual(rescue.depthGateWakeCount, 1)
        XCTAssertEqual(rescue.depthGateSleepCount, 0)

        // Trigger clears (no further noteGateTrigger). After 1.0 s cooldown, startDepth returns nil and logs sleep.
        XCTAssertNil(rescue.startDepth(camera: camera, at: 2.1, frame: 63, waitForLoad: false))
        XCTAssertFalse(rescue.isDepthGateActive(at: 2.1))
        XCTAssertEqual(rescue.depthGateWakeCount, 1)
        XCTAssertEqual(rescue.depthGateSleepCount, 1)

        let tel = rescue.depthTelemetry()
        XCTAssertEqual(tel.depthMode, "gated")
        XCTAssertEqual(tel.wakeCount, 1)
        XCTAssertEqual(tel.sleepCount, 1)
        XCTAssertEqual(tel.framesTotal, 3)
        XCTAssertEqual(tel.framesSlept, 3)
        XCTAssertEqual(tel.triggerReasons["fg-deficit"], 1)
    }

    func testPresenterMatteOnDemandSyncWakeProtectsDetachedHandOnSameFrame() throws {
        let camera = try makeBGRAFrame()
        let face = CGRect(x: 0.42, y: 0.22, width: 0.16, height: 0.26)
        // Primary presenter in center + detached gesturing hand in bottom-right.
        let matte = try makeMatte { x, y in
            if y >= 14 && (44..<84).contains(x) { return 255 }
            if (44..<68).contains(y) && (96..<116).contains(x) { return 255 }
            return 0
        }
        // Synthetic near-field depth: background=0.1, torso=0.5, detached gesturing hand=0.9 (closer than torso).
        let dw = ForegroundRescue.depthWorkWidth, dh = ForegroundRescue.depthWorkHeight
        var depthMap = [Float](repeating: 0.1, count: dw * dh)
        for y in 0..<dh {
            for x in 0..<dw {
                let cx = x * 128 / dw, cy = y * 72 / dh
                if cy >= 14 && (44..<84).contains(cx) { depthMap[y * dw + x] = 0.5 }
                if (44..<68).contains(cy) && (96..<116).contains(cx) { depthMap[y * dw + x] = 0.9 }
            }
        }
        var presenter = PresenterMatte(skipDepthLookaheadWithMap: true)
        presenter.observe([face], frame: 1)
        var demandedReason: DepthGate.TriggerReason?
        let selection = presenter.selection(
            in: matte, depth: nil, camera: camera, frame: 1,
            trackUncertainty: true,
            onDemandDepth: { reason in
                demandedReason = reason
                return depthMap
            }
        )
        XCTAssertEqual(demandedReason, .detachedIsland, "Detached hand must wake depth synchronously on the very first frame")
        XCTAssertEqual(presenter.depthTrigger, .detachedIsland)
        // Because depth kept the detached hand alongside primary (all components kept, no rearGuard),
        // selection returns nil meaning 100% of native matte (including the detached hand!) is preserved!
        XCTAssertNil(selection, "Near-field detached hand must be preserved on the exact frame it appears")
    }
}
