import AVFoundation
import CoreMedia
import XCTest
@testable import LiveSplat

final class CadencePacingTests: XCTestCase {
    private func makeSample(pts seconds: Double) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 32, 18, kCVPixelFormatType_32BGRA, properties, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        let format = try CMVideoFormatDescription(imageBuffer: pixels)
        let timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        return try CMSampleBuffer(imageBuffer: pixels, formatDescription: format, sampleTiming: timing)
    }

    func testPTSPacingGateProducesExactSmoothSpacingFor30_24_20_15() {
        let totalSeconds = 10
        let inputFPS = 30.0
        let totalFrames = Int(Double(totalSeconds) * inputFPS)

        // 0 and 30 both pass 100% of frames through without drops.
        for bypass in [0.0, 30.0] {
            var pacer = FrameCadencePacer()
            pacer.setTargetFPS(bypass)
            var accepted = [Double]()
            for i in 0..<totalFrames {
                let pts = Double(i) / inputFPS
                if pacer.shouldAccept(pts: pts) { accepted.append(pts) }
            }
            XCTAssertEqual(accepted.count, totalFrames, "target \(bypass) should pass all frames")
        }

        // 24, 20, and 15 fps from a 30 fps camera keep exact rational counts and minimal spacing jitter.
        let targets: [(fps: Double, expectedCount: Int, minGap: Double, maxGap: Double)] = [
            (24, 240, 1.0 / 30.0, 2.0 / 30.0),
            (20, 200, 1.0 / 30.0, 2.0 / 30.0),
            (15, 150, 2.0 / 30.0, 2.0 / 30.0),
        ]
        for spec in targets {
            var pacer = FrameCadencePacer()
            pacer.setTargetFPS(spec.fps)
            var accepted = [Double]()
            for i in 0..<totalFrames {
                let pts = Double(i) / inputFPS
                if pacer.shouldAccept(pts: pts) { accepted.append(pts) }
            }
            XCTAssertEqual(accepted.count, spec.expectedCount, "unexpected accepted count for \(spec.fps) fps")
            let gaps = zip(accepted, accepted.dropFirst()).map { $1 - $0 }
            let meanGap = gaps.reduce(0, +) / Double(gaps.count)
            XCTAssertEqual(meanGap, 1.0 / spec.fps, accuracy: 0.001, "mean interval mismatch for \(spec.fps) fps")
            for gap in gaps {
                XCTAssertGreaterThanOrEqual(gap, spec.minGap - 1e-6, "gap too short at \(spec.fps) fps")
                XCTAssertLessThanOrEqual(gap, spec.maxGap + 1e-6, "gap too long at \(spec.fps) fps")
            }
        }
    }

    func testPTSPacingGateHandlesSensorJitterAndDiscontinuities() {
        // Sensor timestamps with deterministic +/- 1.5 ms jitter should keep exact 15 fps cadence.
        var pacer = FrameCadencePacer()
        pacer.setTargetFPS(15)
        let jitterMS: [Double] = [0, -1.2, 1.1, -0.8, 1.4, -1.5, 0.7, -0.5]
        var accepted = [Double]()
        for i in 0..<120 {
            let pts = Double(i) / 30.0 + jitterMS[i % jitterMS.count] / 1000.0
            if pacer.shouldAccept(pts: pts) { accepted.append(pts) }
        }
        XCTAssertEqual(accepted.count, 60)

        // A backwards PTS reset (camera switch) re-anchors cleanly without dropping the first new frame.
        XCTAssertTrue(pacer.shouldAccept(pts: 0.0))
        XCTAssertFalse(pacer.shouldAccept(pts: 1.0 / 30.0))
        XCTAssertTrue(pacer.shouldAccept(pts: 2.0 / 30.0))

        // A long pause (> 1 s) also re-anchors cleanly.
        XCTAssertTrue(pacer.shouldAccept(pts: 5.0))
        XCTAssertFalse(pacer.shouldAccept(pts: 5.0 + 1.0 / 30.0))
        XCTAssertTrue(pacer.shouldAccept(pts: 5.0 + 2.0 / 30.0))
    }

    func testPTSPacingGateHandles60FPSInputSmoothly() {
        for fps in [30.0, 24.0, 20.0, 15.0] {
            var pacer = FrameCadencePacer()
            pacer.setTargetFPS(fps)
            var accepted = [Double]()
            for i in 0..<600 {
                let pts = Double(i) / 60.0
                if pacer.shouldAccept(pts: pts) { accepted.append(pts) }
            }
            XCTAssertEqual(accepted.count, Int(fps * 10), "60 fps input paced to \(fps) fps")
            let gaps = zip(accepted, accepted.dropFirst()).map { $1 - $0 }
            let maxGap = gaps.max() ?? 0
            let minGap = gaps.min() ?? 0
            // Peak-to-peak interval jitter on a 60 Hz source cannot exceed 1 sensor tick (16.67 ms).
            XCTAssertLessThanOrEqual(maxGap - minGap, (1.0 / 60.0) + 1e-6)
        }
    }

    func testLiveCeilingKeepsSlowerCamerasAndJitter() {
        for fps in [15.0, 24.0, 29.97, 30.0] {
            var pacer = FrameCadencePacer()
            pacer.setTargetFPS(30)
            for i in 0..<600 {
                let jitter = i.isMultiple(of: 2) ? 0.0014 : -0.0014
                XCTAssertTrue(pacer.shouldAccept(pts: Double(i) / fps + jitter))
            }
        }
    }

    func testThermalAndLowPowerTransitionsAndHysteresisNeverOscillate() {
        let controller = ThermalCadenceController(
            config: .init(explicitTargetFPS: nil, thermalPacing: true),
            recoveryHold: 30.0,
            liveCapture: true,
            previewVisible: true
        )

        // Nominal starts at 30 fps.
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 0).fps, 30)

        // Escalation to .fair drops immediately to 24 fps (preview visible) and 20 fps (preview hidden).
        XCTAssertEqual(controller.evaluate(thermalState: .fair, lowPowerMode: false, at: 5).fps, 24)
        controller.setPreviewVisible(false)
        XCTAssertEqual(controller.evaluate(thermalState: .fair, lowPowerMode: false, at: 6).fps, 20)
        controller.setPreviewVisible(true)
        XCTAssertEqual(controller.evaluate(thermalState: .fair, lowPowerMode: false, at: 7).fps, 24)

        // Rapid flapping between .nominal and .fair every 5 s must NEVER oscillate back to 30 fps.
        var t = 10.0
        for cycle in 0..<20 {
            let state: ProcessInfo.ThermalState = (cycle % 2 == 0) ? .nominal : .fair
            let eval = controller.evaluate(thermalState: state, lowPowerMode: false, at: t)
            XCTAssertEqual(eval.fps, 24, "flapping cycle \(cycle) at t=\(t) must stay at 24 fps")
            t += 5.0
        }

        // Sustained .nominal for 29 s still holds 24 fps; at 30 s it recovers cleanly to 30 fps.
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 200).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 229).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 230).fps, 30)

        // Low Power Mode triggers 24 fps (or 20 fps hidden) and resists flapping.
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: true, at: 240).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 250).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: true, at: 260).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 270).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 300).fps, 30)

        // .serious and .critical drop immediately to 15 fps and step back up one tier per hold window.
        XCTAssertEqual(controller.evaluate(thermalState: .serious, lowPowerMode: false, at: 310).fps, 15)
        XCTAssertEqual(controller.evaluate(thermalState: .critical, lowPowerMode: false, at: 315).fps, 15)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 320).fps, 15)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 349).fps, 15)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 350).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 379).fps, 24)
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 380).fps, 30)
    }

    func testExplicitTargetFPSCombinesWithThermalCeiling() {
        let controller = ThermalCadenceController(
            config: .init(explicitTargetFPS: 20, thermalPacing: true),
            recoveryHold: 30.0,
            liveCapture: true,
            previewVisible: true
        )
        // Nominal honors LS_TARGET_FPS=20.
        XCTAssertEqual(controller.evaluate(thermalState: .nominal, lowPowerMode: false, at: 0).fps, 20)
        // Fair (24) stays capped by explicit 20.
        XCTAssertEqual(controller.evaluate(thermalState: .fair, lowPowerMode: false, at: 5).fps, 20)
        // Serious (15) further lowers below explicit 20.
        XCTAssertEqual(controller.evaluate(thermalState: .serious, lowPowerMode: false, at: 10).fps, 15)
    }

    func testDefaultTarget30WithThermalPacingOffPassesAllFramesIdentically() throws {
        let config = ThermalCadenceController.Config.load(
            env: ["LS_TARGET_FPS": "30", "LS_THERMAL_PACING": "0"],
            defaults: nil
        )
        XCTAssertEqual(config.explicitTargetFPS, 30)
        XCTAssertFalse(config.thermalPacing)

        let controller = ThermalCadenceController(config: config, liveCapture: true, previewVisible: false)
        for state in [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical] {
            XCTAssertEqual(controller.evaluate(thermalState: state, lowPowerMode: true, at: 0).fps, 30)
        }

        var consumed = [Double]()
        let lock = NSLock()
        let inbox = CameraInbox(waitForSpace: {}, consume: { frame in
            lock.withLock { consumed.append(frame.sample.presentationTimeStamp.seconds) }
        })
        inbox.setTargetFPS(controller.evaluate(thermalState: .critical, lowPowerMode: true, at: 1).fps)
        inbox.setActive(true)
        for i in 0..<30 {
            let pts = Double(i) / 30.0
            let sample = try makeSample(pts: pts)
            let result = inbox.offerPaced(sample, at: pts)
            if case .accepted = result {
                inbox.flush()
            } else {
                XCTFail("expected frame \(i) to be accepted when target=30 and thermal pacing=0")
            }
        }
        XCTAssertEqual(consumed.count, 30)
    }

    func testCameraInboxDropsExcessFramesBeforeConsumeCallback() throws {
        var consumed = [Double]()
        let lock = NSLock()
        let inbox = CameraInbox(waitForSpace: {}, consume: { frame in
            lock.withLock { consumed.append(frame.sample.presentationTimeStamp.seconds) }
        })
        inbox.setTargetFPS(15)
        inbox.setActive(true)

        var acceptedCount = 0
        var pacedCount = 0
        for i in 0..<30 {
            let pts = Double(i) / 30.0
            let sample = try makeSample(pts: pts)
            switch inbox.offerPaced(sample, at: pts) {
            case .accepted:
                acceptedCount += 1
                inbox.flush()
            case .paced:
                pacedCount += 1
            case .inactive:
                XCTFail("inbox should be active")
            }
        }
        XCTAssertEqual(acceptedCount, 15)
        XCTAssertEqual(pacedCount, 15)
        XCTAssertEqual(consumed.count, 15)
    }

    func testOfflineReplayUnaffectedWhenTargetFPSUnset() {
        let unsetConfig = ThermalCadenceController.Config.load(env: [:], defaults: nil)
        XCTAssertNil(unsetConfig.explicitTargetFPS)
        XCTAssertTrue(unsetConfig.thermalPacing)

        let offline = ThermalCadenceController(config: unsetConfig, liveCapture: false, previewVisible: false)
        for state in [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical] {
            XCTAssertEqual(offline.evaluate(thermalState: state, lowPowerMode: true, at: 0).fps, 30)
        }

        // Explicit LS_TARGET_FPS still works offline if intentionally requested.
        let explicitConfig = ThermalCadenceController.Config.load(env: ["LS_TARGET_FPS": "20"], defaults: nil)
        let explicitOffline = ThermalCadenceController(config: explicitConfig, liveCapture: false, previewVisible: true)
        XCTAssertEqual(explicitOffline.evaluate(thermalState: .nominal, lowPowerMode: false, at: 0).fps, 20)
    }

    func testConfigParsingEnvAndUserDefaults() {
        let suiteName = "com.littleset.cadence.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Defaults when nothing is set: explicitTargetFPS = nil, thermalPacing = true.
        let initial = ThermalCadenceController.Config.load(env: [:], defaults: defaults)
        XCTAssertNil(initial.explicitTargetFPS)
        XCTAssertTrue(initial.thermalPacing)

        // UserDefaults values are respected.
        defaults.set("24", forKey: ThermalCadenceController.targetFPSDefaultsKey)
        defaults.set(false, forKey: ThermalCadenceController.thermalPacingDefaultsKey)
        let fromDefaults = ThermalCadenceController.Config.load(env: [:], defaults: defaults)
        XCTAssertEqual(fromDefaults.explicitTargetFPS, 24)
        XCTAssertFalse(fromDefaults.thermalPacing)

        // Environment overrides UserDefaults.
        let fromEnv = ThermalCadenceController.Config.load(
            env: ["LS_TARGET_FPS": "15", "LS_THERMAL_PACING": "1"],
            defaults: defaults
        )
        XCTAssertEqual(fromEnv.explicitTargetFPS, 15)
        XCTAssertTrue(fromEnv.thermalPacing)

        // LS_TARGET_FPS=0 normalizes to full 30 fps.
        let zeroTarget = ThermalCadenceController.Config.load(env: ["LS_TARGET_FPS": "0"], defaults: defaults)
        XCTAssertEqual(zeroTarget.explicitTargetFPS, 30)
    }

    func testSupportedMinFrameDurationRangeMatching() {
        let continuous = [(minFPS: 1.0, maxFPS: 30.0,
                           minDuration: CMTime(value: 1, timescale: 30),
                           maxDuration: CMTime(value: 1, timescale: 1))]
        XCTAssertEqual(ThermalCadenceController.supportedMinFrameDuration(for: 24, in: continuous),
                       CMTime(value: 1, timescale: 24))
        XCTAssertEqual(ThermalCadenceController.supportedMinFrameDuration(for: 20, in: continuous),
                       CMTime(value: 1, timescale: 20))
        XCTAssertEqual(ThermalCadenceController.supportedMinFrameDuration(for: 15, in: continuous),
                       CMTime(value: 1, timescale: 15))
        XCTAssertNil(ThermalCadenceController.supportedMinFrameDuration(for: 30, in: continuous))
        XCTAssertNil(ThermalCadenceController.supportedMinFrameDuration(for: 0, in: continuous))

        let fixed30 = [(minFPS: 30.0, maxFPS: 30.0,
                        minDuration: CMTime(value: 1, timescale: 30),
                        maxDuration: CMTime(value: 1, timescale: 30))]
        XCTAssertNil(ThermalCadenceController.supportedMinFrameDuration(for: 24, in: fixed30))
        XCTAssertNil(ThermalCadenceController.supportedMinFrameDuration(for: 15, in: fixed30))
    }

    func testFramePlayoutSmoothlyPacesLowerCadenceWithoutFalseDrops() throws {
        let deliveredAll = expectation(description: "all 15 fps frames delivered")
        var deliveredCount = 0
        let playout = FramePlayout(metered: true) { _, preview, reader in
            XCTAssertTrue(preview)
            XCTAssertTrue(reader)
            deliveredCount += 1
            if deliveredCount == 6 { deliveredAll.fulfill() }
            return (preview, true)
        }
        defer { playout.reset() }
        playout.consumers(preview: true, reader: true)
        playout.setTargetFPS(15)

        let start = CACurrentMediaTime()
        for i in 0..<12 {
            let targetTime = start + Double(i) / 30.0
            let sleepFor = targetTime - CACurrentMediaTime()
            if sleepFor > 0 { Thread.sleep(forTimeInterval: sleepFor) }
            let pts = CMTime(value: Int64(i), timescale: 30)
            playout.capture(pts)
            if i % 2 == 0 {
                playout.offer(try makeSample(pts: Double(i) / 30.0))
            }
        }
        wait(for: [deliveredAll], timeout: 1.0)
        let diag = playout.diagnosticsSnapshot()
        XCTAssertEqual(diag.paceFPS, 15)
        XCTAssertEqual(diag.delivered, 6)
        XCTAssertEqual(diag.missed, 0)
        XCTAssertEqual(diag.overwritten, 0)
        XCTAssertEqual(diag.repeatThenJump, 0)
        XCTAssertEqual(diag.repeats, 0)
    }

    func testLiveFrameMeterTracksPaceFPS() {
        let meter = LiveFrameMeter()
        XCTAssertEqual(meter.paceFPS, 30)
        meter.paceFPS = 24
        XCTAssertEqual(meter.paceFPS, 24)
        meter.paceFPS = 15
        XCTAssertEqual(meter.paceFPS, 15)
        meter.paceFPS = 0
        XCTAssertEqual(meter.paceFPS, 30)
        meter.paceFPS = 60
        XCTAssertEqual(meter.paceFPS, 30)
    }
}
