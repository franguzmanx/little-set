import XCTest
@testable import LiveSplat

/// Verifies the camera extension's sink consumption pacer, placeholder watchdog schedule,
/// and VirtualCam's bound/unbound CoreMediaIO poll cadence.
final class CameraExtensionPacingTests: XCTestCase {
    private var extensionDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../camera/Extension")
            .standardizedFileURL
    }

    func testVirtualCamWatchPollScheduleRelaxesWhenBound() {
        let unbound = VirtualCam.watchPollSchedule(bound: false)
        let bound = VirtualCam.watchPollSchedule(bound: true)
        XCTAssertEqual(unbound.intervalSeconds, 2.0, accuracy: 0.001)
        XCTAssertEqual(unbound.leewaySeconds, 0.5, accuracy: 0.001)
        XCTAssertEqual(bound.intervalSeconds, 10.0, accuracy: 0.001)
        XCTAssertEqual(bound.leewaySeconds, 2.0, accuracy: 0.001)
        XCTAssertGreaterThan(bound.intervalSeconds, unbound.intervalSeconds)
    }

    func testCameraExtensionSourcesCompileAndRemoveSpinLoopAndStrictTimer() throws {
        let providerURL = extensionDir.appendingPathComponent("Provider.swift")
        let mainURL = extensionDir.appendingPathComponent("main.swift")
        let source = try String(contentsOf: providerURL, encoding: .utf8)

        XCTAssertTrue(source.contains("struct SinkPollPacer"), "Provider.swift must define SinkPollPacer")
        XCTAssertTrue(source.contains("struct PlaceholderTimerSchedule"), "Provider.swift must define PlaceholderTimerSchedule")
        XCTAssertTrue(source.contains("hasMore"), "consumeSampleBuffer must inspect hasMoreSampleBuffers")
        XCTAssertFalse(source.contains("flags: .strict"), "Placeholder timer must not wake with strict hardware timers")

        let check = try runProcess("/usr/bin/xcrun", arguments: [
            "swiftc", "-typecheck", providerURL.path, mainURL.path,
        ])
        XCTAssertEqual(check.status, 0, "Camera extension failed to typecheck:\n\(check.output)")
    }

    func testSinkPollPacerAndPlaceholderTimerScheduleBehavior() throws {
        let providerURL = extensionDir.appendingPathComponent("Provider.swift")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CameraExtensionPacingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harnessURL = tempDir.appendingPathComponent("main.swift")
        let binaryURL = tempDir.appendingPathComponent("pacer-test")

        let harnessSource = """
        import Foundation

        func check(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
            if !condition() {
                fputs("FAIL line \\(line): \\(message)\\n", stderr)
                exit(1)
            }
        }

        let nsPerMs: UInt64 = 1_000_000
        let frame30Ns: UInt64 = 33_333_333

        // 1. Empty polls must never return delay 0 and must back off to 16 ms.
        do {
            var pacer = SinkPollPacer(frameDurationNs: frame30Ns)
            var delays: [UInt64] = []
            for _ in 0..<24 {
                let (d, _) = pacer.nextPoll(receivedSample: false, hasMore: false, frameDurationNs: frame30Ns)
                check(d >= 2 * nsPerMs, "empty poll delay must be >= 2 ms, got \\(d)")
                delays.append(d)
            }
            check(delays[0] == 2 * nsPerMs, "first empty poll should be 2 ms")
            check(delays[4] == 3 * nsPerMs, "5th empty poll should be 3 ms")
            check(delays[6] == 4 * nsPerMs, "7th empty poll should be 4 ms")
            check(delays[14] == 8 * nsPerMs, "15th empty poll should be 8 ms")
            check(delays.last == 16 * nsPerMs, "idle backoff must cap at 16 ms")

            // Receiving a sample resets emptyPolls immediately.
            let (afterFrame, _) = pacer.nextPoll(receivedSample: true, hasMore: false, frameDurationNs: frame30Ns)
            check(pacer.emptyPolls == 0, "emptyPolls must reset on frame receipt")
            check(afterFrame == SinkPollPacer.initialPostFrameNs, "first post-frame sleep should use initialPostFrameNs")
        }

        // 2. hasMore == true must drain immediately with 0 delay and shorten postFrameDelayNs.
        do {
            var pacer = SinkPollPacer(frameDurationNs: frame30Ns)
            let before = pacer.postFrameDelayNs
            let (d, l) = pacer.nextPoll(receivedSample: true, hasMore: true, frameDurationNs: frame30Ns)
            check(d == 0 && l == 0, "hasMore == true must re-arm immediately")
            check(pacer.postFrameDelayNs == before / 2, "hasMore == true must halve postFrameDelayNs")
        }

        // 3. Simulate producer timelines and verify latency + wakeup count.
        func simulate(
            name: String,
            frameIntervalsNs: [UInt64],
            warmupFrames: Int,
            maxAllowedLatencyNs: UInt64,
            maxAllowedPollsPerSec: Double
        ) {
            var pacer = SinkPollPacer(frameDurationNs: frame30Ns)
            var arrivalTimes: [UInt64] = [0]
            for dt in frameIntervalsNs {
                arrivalTimes.append(arrivalTimes.last! + dt)
            }

            var nextFrameIdx = 0
            var nowNs: UInt64 = 0
            var totalPolls = 0
            var maxLatencyNs: UInt64 = 0
            var sumLatencyNs: UInt64 = 0
            var measuredFrames = 0

            while nextFrameIdx < arrivalTimes.count {
                totalPolls += 1
                if nowNs >= arrivalTimes[nextFrameIdx] {
                    let latency = nowNs - arrivalTimes[nextFrameIdx]
                    if nextFrameIdx >= warmupFrames {
                        maxLatencyNs = max(maxLatencyNs, latency)
                        sumLatencyNs += latency
                        measuredFrames += 1
                    }
                    nextFrameIdx += 1
                    let hasMore = nextFrameIdx < arrivalTimes.count && nowNs >= arrivalTimes[nextFrameIdx]
                    let (delayNs, _) = pacer.nextPoll(receivedSample: true, hasMore: hasMore, frameDurationNs: frame30Ns)
                    nowNs += delayNs
                } else {
                    let (delayNs, _) = pacer.nextPoll(receivedSample: false, hasMore: false, frameDurationNs: frame30Ns)
                    check(delayNs > 0, "\\(name): empty poll returned 0 delay")
                    nowNs += delayNs
                }
            }

            let totalSec = Double(arrivalTimes.last!) / 1_000_000_000.0
            let pollsPerSec = Double(totalPolls) / max(totalSec, 0.001)
            let avgLatencyMs = Double(sumLatencyNs) / Double(max(measuredFrames, 1)) / 1_000_000.0
            check(
                maxLatencyNs <= maxAllowedLatencyNs,
                "\\(name): max latency \\(Double(maxLatencyNs) / 1e6) ms exceeded \\(Double(maxAllowedLatencyNs) / 1e6) ms (avg \\(avgLatencyMs) ms)"
            )
            check(
                pollsPerSec <= maxAllowedPollsPerSec,
                "\\(name): polls/sec \\(pollsPerSec) exceeded \\(maxAllowedPollsPerSec)"
            )
        }

        // Steady 30 fps (10 seconds).
        simulate(
            name: "30fps-steady",
            frameIntervalsNs: Array(repeating: 33_333_333, count: 300),
            warmupFrames: 5,
            maxAllowedLatencyNs: 4 * nsPerMs,
            maxAllowedPollsPerSec: 130.0
        )

        // 30 fps with alternating +-2.5 ms jitter.
        let jittered30: [UInt64] = (0..<300).map { i in
            i % 2 == 0 ? 30_833_333 : 35_833_333
        }
        simulate(
            name: "30fps-jittered",
            frameIntervalsNs: jittered30,
            warmupFrames: 8,
            maxAllowedLatencyNs: 4 * nsPerMs,
            maxAllowedPollsPerSec: 150.0
        )

        // Low-light 24 fps.
        simulate(
            name: "24fps-lowlight",
            frameIntervalsNs: Array(repeating: 41_666_667, count: 120),
            warmupFrames: 5,
            maxAllowedLatencyNs: 4 * nsPerMs,
            maxAllowedPollsPerSec: 180.0
        )

        // Low-light 15 fps then sudden return to 30 fps.
        let switch15To30 = Array(repeating: UInt64(66_666_667), count: 60) + Array(repeating: UInt64(33_333_333), count: 120)
        simulate(
            name: "15fps-to-30fps",
            frameIntervalsNs: switch15To30,
            warmupFrames: 5,
            maxAllowedLatencyNs: 4 * nsPerMs,
            maxAllowedPollsPerSec: 230.0
        )

        // 60 fps producer adaptation.
        simulate(
            name: "60fps-burst",
            frameIntervalsNs: Array(repeating: 16_666_667, count: 180),
            warmupFrames: 10,
            maxAllowedLatencyNs: 4 * nsPerMs,
            maxAllowedPollsPerSec: 260.0
        )

        // 4. PlaceholderTimerSchedule tests.
        do {
            // App closed (lastFrame == 0): immediate card repeating at source duration.
            let closed = PlaceholderTimerSchedule.initial(nowNs: 10_000_000_000, lastFrameNs: 0, frameDurationNs: frame30Ns)
            check(closed.mode == .card, "closed app must start in card mode")
            check(closed.update == .scheduleRepeating(initialDelayNs: 0, intervalNs: frame30Ns, leewayNs: PlaceholderTimerSchedule.cardLeewayNs),
                  "closed app must start repeating card immediately")

            // First live frame while in card mode switches straight to 500 ms watchdog.
            let switched = PlaceholderTimerSchedule.onLiveFrame(currentMode: .card)
            check(switched?.mode == .watchdog, "live frame must switch card mode to watchdog")
            check(switched?.update == .scheduleOneShot(delayNs: PlaceholderTimerSchedule.timeoutNs, leewayNs: PlaceholderTimerSchedule.watchdogLeewayNs),
                  "watchdog should sleep full 500 ms timeout")

            // Subsequent live frames in watchdog mode cause zero timer churn.
            check(PlaceholderTimerSchedule.onLiveFrame(currentMode: .watchdog) == nil,
                  "live frames in watchdog mode must not reschedule timer")

            // Active stream tick (last frame 33 ms ago): no card, reschedule for ~467 ms.
            let activeTick = PlaceholderTimerSchedule.onTick(
                currentMode: .watchdog,
                nowNs: 10_500_000_000,
                lastFrameNs: 10_467_000_000,
                frameDurationNs: frame30Ns
            )
            check(activeTick.mode == .watchdog && !activeTick.sendCard, "active stream must stay in watchdog without card")
            check(activeTick.update == .scheduleOneShot(delayNs: 467_000_000, leewayNs: PlaceholderTimerSchedule.watchdogLeewayNs),
                  "watchdog should sleep exact remaining time until 500 ms timeout")

            // Near-boundary tick (elapsed 495 ms): clamps to minWatchdogDelayNs so it never spins.
            let nearTick = PlaceholderTimerSchedule.onTick(
                currentMode: .watchdog,
                nowNs: 10_495_000_000,
                lastFrameNs: 10_000_000_000,
                frameDurationNs: frame30Ns
            )
            check(nearTick.mode == .watchdog && !nearTick.sendCard, "495 ms elapsed is still within timeout")
            check(nearTick.update == .scheduleOneShot(delayNs: PlaceholderTimerSchedule.minWatchdogDelayNs, leewayNs: PlaceholderTimerSchedule.watchdogLeewayNs),
                  "near-timeout watchdog must clamp to minWatchdogDelayNs")

            // Timeout reached (elapsed == 500 ms): send card immediately and repeat starting next frame slot.
            let timeoutTick = PlaceholderTimerSchedule.onTick(
                currentMode: .watchdog,
                nowNs: 10_500_000_000,
                lastFrameNs: 10_000_000_000,
                frameDurationNs: frame30Ns
            )
            check(timeoutTick.mode == .card && timeoutTick.sendCard, "500 ms silence must immediately emit card")
            check(timeoutTick.update == .scheduleRepeating(initialDelayNs: frame30Ns, intervalNs: frame30Ns, leewayNs: PlaceholderTimerSchedule.cardLeewayNs),
                  "transition to card must schedule next repeating tick one frame later")

            // Steady card tick while silent keeps existing repeating schedule.
            let steadyCard = PlaceholderTimerSchedule.onTick(
                currentMode: .card,
                nowNs: 10_533_333_333,
                lastFrameNs: 10_000_000_000,
                frameDurationNs: frame30Ns
            )
            check(steadyCard.mode == .card && steadyCard.sendCard && steadyCard.update == .keepCurrent,
                  "steady card ticks must keep current repeating schedule")
        }

        print("OK")
        """

        try harnessSource.write(to: harnessURL, atomically: true, encoding: .utf8)

        let compile = try runProcess("/usr/bin/xcrun", arguments: [
            "swiftc", "-O", providerURL.path, harnessURL.path, "-o", binaryURL.path,
        ])
        XCTAssertEqual(compile.status, 0, "Failed to compile Provider.swift test harness:\n\(compile.output)")

        let run = try runProcess(binaryURL.path, arguments: [])
        XCTAssertEqual(run.status, 0, "Provider.swift pacing checks failed:\n\(run.output)")
        XCTAssertTrue(run.output.contains("OK"))
    }

    private func runProcess(_ executable: String, arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, text)
    }
}
