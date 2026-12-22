// Rescues over-ear headphones (headband + ear cups) and held foreground objects
// (phones, mugs, newspapers, books, water bottles, microphones) that Vision's person-only
// segmentation drops or leaves translucent. Combines Apple Vision foreground-instance
// masks with CPU+GPU near-field monocular disparity (Depth Anything V2 Small, Apache-2.0)
// and geodesic depth connectivity so held objects stay solid while chairs, pillows,
// desks, and distant walls stay strictly at 0.
import Foundation
import CoreVideo
import CoreImage
import QuartzCore
import Vision

final class ForegroundRescue {
    static let maskWidth = 512
    static let maskHeight = 512
    static let depthWorkWidth = 256
    static let depthWorkHeight = 256
    private static let zeroMask256 = [UInt8](repeating: 0, count: depthWorkWidth * depthWorkHeight)
    private static let deferFurnitureDepth = ProcessInfo.processInfo.environment["LS_DEPTH_DEFER_FURNITURE_PERCENTILE"] == "1"

    /// Minimum strong (`>= 128`) rescued pixels at 256x256 required to sustain `LS_DEPTH_MODE=gated`
    /// while awake (prevents 1-pixel edge/feather self-latching after a held object leaves frame).
    static let gatedSustainedRescueMinPixels = 40
    /// Minimum strong (`>= 128`) face-hole pixels at 256x256 required to wake depth.
    static let gatedFaceHoleMinPixels = 16

    static let fgProbeIdleHzEnvKey = "LS_FG_PROBE_IDLE_HZ"
    static let fgProbeIdleHzDefaultsKey = "LSFgProbeHz"
    static let defaultFgProbeIdleHz: Double = 16.7
    /// Adaptive idle Vision probe interval (~5.5 Hz) used in `.gated` mode once consecutive
    /// clean probes confirm no active rescue or trigger, unless an explicit rate is configured.
    static let idleBackoffInterval: Double = 0.180

    private static func explicitFgProbeIdleHz(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Double? {
        if let raw = environment[fgProbeIdleHzEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let v = Double(raw), v.isFinite, v > 0 {
            return v
        }
        if let raw = defaults.object(forKey: fgProbeIdleHzDefaultsKey) {
            if let v = raw as? Double, v.isFinite, v > 0 { return v }
            if let s = raw as? String,
               let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)),
               v.isFinite, v > 0 {
                return v
            }
        }
        return nil
    }

    static func resolveFgProbeIdleHz(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Double {
        explicitFgProbeIdleHz(environment: environment, defaults: defaults) ?? defaultFgProbeIdleHz
    }

    struct DepthTelemetry: Equatable, Sendable {
        let depthMode: String
        let computeMode: String
        let fgProbeIdleHz: Double
        let modelLoaded: Bool
        let loadMs: Double?
        let framesTotal: Int
        let framesActive: Int
        let framesSlept: Int
        let wakeCount: Int
        let sleepCount: Int
        let firstWakeMs: Double?
        let triggerReasons: [String: Int]

        func jsonDictionary() -> [String: Any] {
            [
                "depth_mode": depthMode,
                "depth_compute": computeMode,
                "fg_probe_idle_hz": fgProbeIdleHz,
                "depth_model_loaded": modelLoaded,
                "depth_load_ms": loadMs.map { (($0 * 10.0).rounded() / 10.0) } ?? NSNull(),
                "depth_frames_total": framesTotal,
                "depth_frames_active": framesActive,
                "depth_frames_slept": framesSlept,
                "depth_wake_count": wakeCount,
                "depth_sleep_count": sleepCount,
                "depth_first_wake_ms": firstWakeMs.map { (($0 * 10.0).rounded() / 10.0) } ?? NSNull(),
                "depth_trigger_reasons": triggerReasons
            ]
        }
    }

    struct XIndexTableCache {
        private var sourceWidth = 0
        private var outputWidth = 0
        private var indices: [Int] = []

        mutating func table(sourceWidth sw: Int, outputWidth ow: Int) -> [Int] {
            if sourceWidth == sw && outputWidth == ow && indices.count == ow {
                return indices
            }
            let built = ForegroundRescue.nearestXIndices(sourceWidth: sw, outputWidth: ow)
            sourceWidth = sw
            outputWidth = ow
            indices = built
            return built
        }
    }

    struct ComposeScratch {
        var out: [UInt8] = []
        var personD: [Float] = []
        var personXHist: [Int] = []
        var faceD: [Float] = []
        var bgD: [Float] = []
        var allD: [Float] = []
        var nearCand: [Bool] = []
        var geoNear: [Bool] = []
        var viaBottom: [Bool] = []
        var upper: [Int] = []
        var lower: [Int] = []
        var rowLeft: [Int] = []
        var rowRight: [Int] = []
        var headCell: [Bool] = []
        var gridTmp: [Bool] = []
        var nearHead: [Bool] = []
        var headDeficit: [Bool] = []
        var faceHoleRescued: [Bool] = []
        var bodyRescued: [Bool] = []
        var headRescued: [Bool] = []
        var morphTmp: [Bool] = []
        var morphOut: [Bool] = []
        var morphOut2: [Bool] = []
        var filterVisited: [Bool] = []
        var filterOut: [Bool] = []
        var filterStack: [Int] = []
        var filterComp: [Int] = []
        var visitedCore: [Bool] = []
        var rDist: [Int16] = []
        var rTip: [Int16] = []
        var decision: [UInt8] = []
        var cStack: [Int] = []
        var compPixels: [Int] = []
        var rQueue: [Int] = []
        var grown: [Int] = []
        var depthSample: [Float] = []
        var extVisited: [Bool] = []
        var extAnchored: [Bool] = []
        var extStack: [Int] = []
        var extComp: [Int] = []
        var distFromSolid: [Int16] = []
        var dQueue: [Int] = []
        var outVisited: [Bool] = []
        var farSeeds: [Int] = []
        var keepExt: [Bool] = []
        var bQueue: [Int] = []
        var seamOverlap: [Bool] = []
        var rawOut: [UInt8] = []
    }

    private final class WorkerScratch {
        var labels512: [UInt8] = []
        var alphaSlot = 0
        var alpha256: [[UInt8]] = [[], []]
        var sourcePerson256: [[UInt8]] = [[], []]
        var person512: [UInt8] = []
        var fgAlpha512: [UInt8] = []
        var alphaXCache = XIndexTableCache()
        var legacyDownXCache = XIndexTableCache()
        var personXCache = XIndexTableCache()
    }

    let depthMode: DepthMode
    let fgProbeIdleHz: Double
    private let hasExplicitFgProbeIdleHz: Bool
    private let queue = DispatchQueue(label: "foreground-rescue", qos: .userInitiated)
    private let depthQueue = DispatchQueue(label: "foreground-rescue.depth", qos: .userInitiated)
    private let depth: NearFieldDepth
    private let lock = NSLock()
    private let composeLock = NSLock()
    private var composePersonXCache = XIndexTableCache()
    private var composePerson256: [UInt8] = []
    private var composeScratch = ComposeScratch()
    private let workerScratch = WorkerScratch()
    private var depthGate: DepthGate
    private var framesTotal = 0
    private var framesActive = 0
    private var framesSlept = 0
    private var firstWakeMs: Double?
    private var pendingWakeWallStart: Double?
    private var pendingWakeNumber: Int = 0
    private var pendingWakeReason: DepthGate.TriggerReason?
    private var pendingWakeFrame: Int = 0
    private var pendingWakePts: Double = 0
    private var lastDepthFrameIndex: Int = -1
    private var lastDepthFrameSlept = false
    private var busy = false
    private var generation = 0
    private var idleEmptyProbes = 0
    private var latestBuffer: CVPixelBuffer?
    private var latestTime: Double = -Double.infinity
    private var latestVersion: UInt64 = 0
    private var lastSubmittedAt: Double = -Double.infinity
    private var latestFgAlpha256: [UInt8]?
    private var latestSourcePerson256: [UInt8]?
    private var latestFgTime: Double = -Double.infinity
    private var pool: CVPixelBufferPool?
    private var pool256: CVPixelBufferPool?

    /// Minimum interval between async Vision foreground-instance passes (~15 Hz; ~8 Hz in Low Power Mode).
    /// Near-field depth runs in parallel with person segmentation on GPU at 30 Hz with 0 ms added latency.
    static let minInterval: Double = 0.060
    /// Expire stale foreground-instance masks quickly so fast motion never leaves trailing ghosts.
    static let maxAge: Double = 0.28

    struct MaskState {
        let buffer: CVPixelBuffer
        let version: UInt64
        let submitTime: Double
    }

    final class DepthTask {
        fileprivate let group = DispatchGroup()
        fileprivate var result: [Float]?
        func wait() -> [Float]? {
            group.wait()
            return result
        }
    }

    init(
        mode: DepthMode = .current,
        computeMode: NearFieldDepth.ComputeMode = NearFieldDepth.resolveComputeMode(),
        gateCooldown: Double = 1.0,
        fgProbeIdleHz: Double? = nil
    ) {
        self.depthMode = mode
        let configuredIdleHz = Self.explicitFgProbeIdleHz()
        self.hasExplicitFgProbeIdleHz = fgProbeIdleHz != nil || configuredIdleHz != nil
        self.fgProbeIdleHz = fgProbeIdleHz ?? configuredIdleHz ?? Self.defaultFgProbeIdleHz
        self.depth = NearFieldDepth(mode: mode, computeMode: computeMode)
        self.depthGate = DepthGate(cooldownSeconds: gateCooldown)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_OneComponent8,
            kCVPixelBufferWidthKey as String: Self.maskWidth,
            kCVPixelBufferHeightKey as String: Self.maskHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        if mode != .off {
            let attrs256: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_OneComponent8,
                kCVPixelBufferWidthKey as String: Self.depthWorkWidth,
                kCVPixelBufferHeightKey as String: Self.depthWorkHeight,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs256 as CFDictionary, &pool256)
        }
    }

    var depthReady: Bool { depth.ready }
    var depthComputeMode: NearFieldDepth.ComputeMode { depth.computeMode }
    var depthLoadAttempts: Int { depth.loadAttempts }
    var depthPredictionCount: Int { depth.predictionCount }
    var depthHasAllocatedBuffers: Bool { depth.hasAllocatedBuffers || pool256 != nil }
    func isDepthGateActive(at now: Double) -> Bool { lock.withLock { depthGate.isActive(at: now) } }
    var depthGateTriggerCount: Int { lock.withLock { depthGate.triggerCount } }
    var depthGateWakeCount: Int { lock.withLock { depthGate.wakeCount } }
    var depthGateSleepCount: Int { lock.withLock { depthGate.sleepCount } }
    var depthGateLastReason: DepthGate.TriggerReason? { lock.withLock { depthGate.lastReason } }

    /// Target interval between Vision foreground-instance probes when idle vs ramped.
    /// Defaults to full-rate `minInterval` (`0.060 s` ~16.7 Hz) to prevent hand/cushion wake lag,
    /// while still supporting lower idle probe rates via `LS_FG_PROBE_IDLE_HZ` / `LSFgProbeHz`.
    func fgProbeInterval(active: Bool, lowPowerMode: Bool) -> Double {
        let fastInterval = lowPowerMode ? 0.14 : Self.minInterval
        guard depthMode == .gated, !active, fgProbeIdleHz < 16.0 else {
            return fastInterval
        }
        return max(fastInterval, 1.0 / fgProbeIdleHz)
    }

    /// Snapshot of structured depth telemetry for replay.json and session-end logs.
    func depthTelemetry() -> DepthTelemetry {
        let modelLoaded = depth.ready
        let loadMs = depth.loadDurationMs
        let computeLabel = depth.computeMode.rawValue
        return lock.withLock {
            var reasons: [String: Int] = [:]
            for (k, v) in depthGate.reasonCounts {
                reasons[k.rawValue] = v
            }
            return DepthTelemetry(
                depthMode: depthMode.rawValue,
                computeMode: computeLabel,
                fgProbeIdleHz: fgProbeIdleHz,
                modelLoaded: modelLoaded,
                loadMs: loadMs,
                framesTotal: framesTotal,
                framesActive: framesActive,
                framesSlept: framesSlept,
                wakeCount: depthGate.wakeCount,
                sleepCount: depthGate.sleepCount,
                firstWakeMs: firstWakeMs,
                triggerReasons: reasons
            )
        }
    }

    /// Reset per-frame active/slept counters right after replay pre-roll finishes
    /// so telemetry reflects the actual clip frames.
    func resetFrameTelemetry() {
        lock.withLock {
            framesTotal = 0
            framesActive = 0
            framesSlept = 0
            lastDepthFrameIndex = -1
            lastDepthFrameSlept = false
        }
    }

    /// Emit one structured JSON summary line to live.log at replay or session end.
    func logTelemetrySummary() {
        let dict = depthTelemetry().jsonDictionary()
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            logLine("near-field depth telemetry: \(json)")
        }
    }

    /// Record an uncertainty signal for `LS_DEPTH_MODE=gated` and hold depth active for its cooldown window.
    @discardableResult
    func noteGateTrigger(_ reason: DepthGate.TriggerReason, at now: Double, frame: Int = 0,
                         expectedGeneration: Int? = nil) -> Bool {
        guard depthMode == .gated else { return false }
        let timestamp = now.isFinite ? now : CACurrentMediaTime()
        let wallNow = CACurrentMediaTime()
        let (woke, wakeNum): (Bool, Int) = lock.withLock {
            if let expectedGeneration, generation != expectedGeneration { return (false, 0) }
            idleEmptyProbes = 0
            let w = depthGate.trigger(reason, at: timestamp)
            if w {
                pendingWakeWallStart = wallNow
                pendingWakeNumber = depthGate.wakeCount
                pendingWakeReason = reason
                pendingWakeFrame = frame
                pendingWakePts = timestamp
            }
            return (w, depthGate.wakeCount)
        }
        if woke {
            logLine(String(format: "near-field depth: wake #%d reason=%@ frame=%d pts=%.3fs",
                           wakeNum, reason.rawValue, frame, timestamp))
        }
        return woke
    }

    /// Pre-load and warm up the near-field depth model (used before clip replay pre-roll).
    /// In `off` and `gated` modes, never eagerly loads the model.
    func warmUp() {
        switch depthMode {
        case .on:
            depth.load(wait: true)
        case .off, .gated:
            depth.logModeOnce()
        }
    }

    /// Begin reloading the near-field depth model asynchronously when capture resumes from idle.
    /// In `off` and `gated` modes, never eagerly loads the model.
    func warmUpAsync() {
        switch depthMode {
        case .on:
            depth.load(wait: false)
        case .off, .gated:
            depth.logModeOnce()
        }
    }

    /// Return unused pooled rescue mask IOSurfaces back to the OS.
    func flushPools() {
        if let pool { CVPixelBufferPoolFlush(pool, .excessBuffers) }
        if let pool256 { CVPixelBufferPoolFlush(pool256, .excessBuffers) }
    }

    /// Release cached rescue masks, pool buffers, and the idle CoreML depth model.
    func releaseIdleMemory() {
        reset()
        flushPools()
        depth.requestUnload()
        depthQueue.async { [weak self] in
            self?.depth.releaseScratchBuffers()
        }
    }

    var depthModelReady: Bool { depth.ready }

    /// Start current-frame near-field depth prediction asynchronously when active.
    func startDepth(camera: CVPixelBuffer, at now: Double = CACurrentMediaTime(),
                    frame: Int = 0, waitForLoad: Bool = false) -> DepthTask? {
        let timestamp = now.isFinite ? now : CACurrentMediaTime()
        switch depthMode {
        case .off:
            depth.logModeOnce()
            lock.withLock {
                framesTotal += 1
                framesSlept += 1
                lastDepthFrameIndex = frame
                lastDepthFrameSlept = true
            }
            return nil
        case .gated:
            depth.logModeOnce()
            let (active, wentToSleep, sleepNum): (Bool, Bool, Int) = lock.withLock {
                let r = depthGate.checkActive(at: timestamp)
                return (r.active, r.wentToSleep, depthGate.sleepCount)
            }
            if wentToSleep {
                logLine(String(format: "near-field depth: sleep #%d frame=%d pts=%.3fs",
                               sleepNum, frame, timestamp))
            }
            guard active else {
                lock.withLock {
                    framesTotal += 1
                    framesSlept += 1
                    lastDepthFrameIndex = frame
                    lastDepthFrameSlept = true
                }
                return nil
            }
            if !depth.ready {
                depth.load(wait: waitForLoad)
                if !depth.ready {
                    lock.withLock {
                        framesTotal += 1
                        framesSlept += 1
                        lastDepthFrameIndex = frame
                        lastDepthFrameSlept = true
                    }
                    return nil
                }
            }
        case .on:
            if !depth.ready {
                depth.load(wait: false)
                lock.withLock {
                    framesTotal += 1
                    framesSlept += 1
                    lastDepthFrameIndex = frame
                    lastDepthFrameSlept = true
                }
                return nil
            }
        }
        lock.withLock {
            framesTotal += 1
            framesActive += 1
            lastDepthFrameIndex = frame
            lastDepthFrameSlept = false
        }
        let task = DepthTask()
        task.group.enter()
        depthQueue.async { [weak self] in
            defer { task.group.leave() }
            guard let self else { return }
            let map = self.depth.predict(camera: camera,
                                         outWidth: Self.depthWorkWidth,
                                         outHeight: Self.depthWorkHeight)
            task.result = map
            if map != nil {
                self.finishPendingWakeLatencyIfNeeded()
            }
        }
        return task
    }

    /// Synchronously wake `LS_DEPTH_MODE=gated` and run near-field depth on the CURRENT frame
    /// so sudden detached hands (`hair_curls`), cushion bleeds (`chair_desk`), or held cups
    /// (`phone_or_cup`) are protected on frame 0 of the event without waiting for the next frame.
    func wakeAndPredictSync(reason: DepthGate.TriggerReason, camera: CVPixelBuffer,
                            at now: Double, frame: Int = 0, waitForLoad: Bool = false) -> [Float]? {
        guard depthMode == .gated else { return nil }
        let timestamp = now.isFinite ? now : CACurrentMediaTime()
        let wallStart = CACurrentMediaTime()
        let (woke, wakeNum): (Bool, Int) = lock.withLock {
            idleEmptyProbes = 0
            let w = depthGate.trigger(reason, at: timestamp)
            if w {
                pendingWakeWallStart = wallStart
                pendingWakeNumber = depthGate.wakeCount
                pendingWakeReason = reason
                pendingWakeFrame = frame
                pendingWakePts = timestamp
            }
            return (w, depthGate.wakeCount)
        }
        if !depth.ready {
            depth.load(wait: waitForLoad)
            guard depth.ready else {
                if woke {
                    logLine(String(format: "near-field depth: wake #%d reason=%@ frame=%d pts=%.3fs (loading async)",
                                   wakeNum, reason.rawValue, frame, timestamp))
                }
                return nil
            }
        }
        var map: [Float]?
        depthQueue.sync {
            map = self.depth.predict(camera: camera,
                                     outWidth: Self.depthWorkWidth,
                                     outHeight: Self.depthWorkHeight)
        }
        guard let map else { return nil }
        lock.withLock {
            if lastDepthFrameIndex == frame && lastDepthFrameSlept && framesSlept > 0 {
                framesSlept -= 1
                framesActive += 1
                lastDepthFrameSlept = false
            }
        }
        let wakeMs = (CACurrentMediaTime() - wallStart) * 1000.0
        let logged: (Int, String, Int, Double, Double)? = lock.withLock {
            guard pendingWakeWallStart != nil else { return nil }
            let ms = (CACurrentMediaTime() - (pendingWakeWallStart ?? wallStart)) * 1000.0
            if firstWakeMs == nil { firstWakeMs = ms }
            let info = (pendingWakeNumber, (pendingWakeReason ?? reason).rawValue, pendingWakeFrame, pendingWakePts, ms)
            pendingWakeWallStart = nil
            pendingWakeReason = nil
            return info
        }
        if let info = logged {
            logLine(String(format: "near-field depth: wake #%d reason=%@ frame=%d pts=%.3fs latency=%.1fms",
                           info.0, info.1, info.2, info.3, info.4))
        } else if woke {
            logLine(String(format: "near-field depth: wake #%d reason=%@ frame=%d pts=%.3fs latency=%.1fms",
                           wakeNum, reason.rawValue, frame, timestamp, wakeMs))
        }
        return map
    }

    private func finishPendingWakeLatencyIfNeeded() {
        let logged: (Int, String, Int, Double, Double)? = lock.withLock {
            guard let start = pendingWakeWallStart else { return nil }
            let ms = (CACurrentMediaTime() - start) * 1000.0
            if firstWakeMs == nil { firstWakeMs = ms }
            let info = (pendingWakeNumber, pendingWakeReason?.rawValue ?? "unknown", pendingWakeFrame, pendingWakePts, ms)
            pendingWakeWallStart = nil
            pendingWakeReason = nil
            return info
        }
        if let info = logged {
            logLine(String(format: "near-field depth: wake #%d ready reason=%@ frame=%d pts=%.3fs latency=%.1fms",
                           info.0, info.1, info.2, info.3, info.4))
        }
    }

    // Reject work still in flight as well as both cached representations.
    private func clearMasksLocked() {
        generation += 1
        idleEmptyProbes = 0
        latestBuffer = nil
        latestTime = -Double.infinity
        lastSubmittedAt = -Double.infinity
        latestFgAlpha256 = nil
        latestSourcePerson256 = nil
        latestFgTime = -Double.infinity
    }

    func reset() {
        lock.withLock {
            clearMasksLocked()
            depthGate.reset()
            framesTotal = 0
            framesActive = 0
            framesSlept = 0
            firstWakeMs = nil
            pendingWakeWallStart = nil
            pendingWakeReason = nil
            lastDepthFrameIndex = -1
            lastDepthFrameSlept = false
        }
    }

    /// Current rescue mask (`512x512` top-down `OneComponent8`), or nil if absent/stale.
    func currentMask(at now: Double) -> CVPixelBuffer? {
        currentMaskState(at: now)?.buffer
    }

    /// Current rescue mask along with its monotonic version and capture timestamp for optical-flow warping.
    func currentMaskState(at now: Double) -> MaskState? {
        lock.withLock {
            guard let buf = latestBuffer, (0...Self.maxAge).contains(now - latestTime) else { return nil }
            return MaskState(buffer: buf, version: latestVersion, submitTime: latestTime)
        }
    }

    /// Schedule an asynchronous Vision foreground-instance pass (off the render loop).
    /// When `hasCurrentDepth` is true, caches `256x256` fgAlpha/labels for zero-lag synchronous
    /// fusion with current-frame depth + personMask; otherwise falls back to legacy Vision-only rescue.
    /// In `LS_DEPTH_MODE=gated` deterministic replay (`waitForGatedReplay: true` while asleep),
    /// runs synchronously when due and returns any newly detected trigger reason for immediate wake.
    @discardableResult
    func submit(camera: CVPixelBuffer, personMask: CVPixelBuffer, faceBox: CGRect?,
                rejectedFaces: [CGRect], background: BackgroundEvidence.Matches? = nil, hasCurrentDepth: Bool = false,
                at now: Double, frame: Int = 0, waitForGatedReplay: Bool = false) -> DepthGate.TriggerReason? {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let submission: (generation: Int, canSkipEmptyLegacy: Bool)? = lock.withLock {
            if background?.hasPresenter == false {
                clearMasksLocked()
                return nil
            }
            if now < lastSubmittedAt { clearMasksLocked() }
            let probeActive = hasCurrentDepth
                || depthGate.isActive(at: now)
                || (latestBuffer != nil && (0...Self.maxAge).contains(now - latestTime))
            if probeActive { idleEmptyProbes = 0 }
            var interval = fgProbeInterval(active: probeActive, lowPowerMode: lowPower)
            if depthMode == .gated, !probeActive, !hasExplicitFgProbeIdleHz, idleEmptyProbes >= 3 {
                interval = max(interval, Self.idleBackoffInterval)
            }
            let due = now - lastSubmittedAt >= interval
            guard !busy, due else { return nil }
            busy = true
            lastSubmittedAt = now
            return (generation, latestBuffer == nil)
        }
        guard let submission else { return nil }
        let expectedGeneration = submission.generation
        if waitForGatedReplay && depthMode == .gated && !hasCurrentDepth {
            return queue.sync { () -> DepthGate.TriggerReason? in
                defer { self.lock.withLock { self.busy = false } }
                guard self.isCurrentSubmission(expectedGeneration) else { return nil }
                let legacy = self.runLegacyVision(camera: camera, personMask: personMask, background: background,
                                                  faceBox: faceBox, rejectedFaces: rejectedFaces, at: now, frame: frame,
                                                  generation: expectedGeneration, canSkipEmpty: submission.canSkipEmptyLegacy,
                                                  noteTrigger: false)
                guard self.publish(legacy, at: now, generation: expectedGeneration) else { return nil }
                return legacy.trigger
            }
        }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.busy = false } }
            guard self.isCurrentSubmission(expectedGeneration) else { return }
            if hasCurrentDepth {
                let fg = self.runForegroundOnly(camera: camera, personMask: personMask,
                                                rejectedFaces: rejectedFaces, generation: expectedGeneration)
                self.publish(.init(foreground: fg), at: now, generation: expectedGeneration)
            } else {
                let legacy = self.runLegacyVision(camera: camera, personMask: personMask, background: background,
                                                  faceBox: faceBox, rejectedFaces: rejectedFaces, at: now, frame: frame,
                                                  generation: expectedGeneration, canSkipEmpty: submission.canSkipEmptyLegacy,
                                                  noteTrigger: true)
                self.publish(legacy, at: now, generation: expectedGeneration)
            }
        }
        return nil
    }

    private func isCurrentSubmission(_ expectedGeneration: Int) -> Bool {
        lock.withLock { generation == expectedGeneration }
    }

    struct ProbeResult {
        var buffer: CVPixelBuffer?
        var trigger: DepthGate.TriggerReason?
        var foreground: (alpha: [UInt8], sourcePerson: [UInt8])?
    }

    // An empty detection supersedes the last positive one, including on a
    // transition between depth and Vision-only frames.
    @discardableResult
    func publish(_ result: ProbeResult, at now: Double, generation expectedGeneration: Int) -> Bool {
        lock.withLock {
            guard generation == expectedGeneration else { return false }
            if result.buffer != nil || result.trigger != nil || result.foreground != nil {
                idleEmptyProbes = 0
            } else {
                idleEmptyProbes = min(idleEmptyProbes + 1, 100)
            }
            latestFgAlpha256 = result.foreground?.alpha
            latestSourcePerson256 = result.foreground?.sourcePerson
            latestFgTime = result.foreground == nil ? -.infinity : now
            latestBuffer = result.buffer
            if result.buffer != nil {
                latestVersion &+= 1
                if latestVersion == 0 { latestVersion = 1 }
                latestTime = now
            } else {
                latestTime = -Double.infinity
            }
            return true
        }
    }

    /// True only when a rescue mask contains a genuine foreground object/deficit cluster
    /// (strong alpha `>= 128` covering at least `gatedSustainedRescueMinPixels`), preventing
    /// 1-pixel edge/feather self-latching in `LS_DEPTH_MODE=gated`.
    static func hasSubstantialRescue(_ rescueBytes: [UInt8], width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, rescueBytes.count == width * height else { return false }
        let scale = max(1, width / 256)
        let threshold = gatedSustainedRescueMinPixels * scale * scale
        var strong = 0
        for v in rescueBytes where v >= 128 {
            strong += 1
            if strong >= threshold { return true }
        }
        return false
    }

    /// Synchronous zero-lag rescue fusion (~0.6 ms CPU at 256x256) using the EXACT current-frame
    /// `personMask` + current-frame `depth` + latest cached async Vision foreground-instance map.
    func composeSync(personMask: CVPixelBuffer, depth depthMap: [Float],
                     background: BackgroundEvidence.Matches? = nil,
                     faceBox: CGRect?, at now: Double, frame: Int = 0) -> MaskState? {
        let w = Self.depthWorkWidth, h = Self.depthWorkHeight
        guard background?.hasPresenter != false, depthMap.count == w * h else { return nil }
        let (fgAlpha, sourcePerson): ([UInt8], [UInt8]?) = lock.withLock {
            if let a = latestFgAlpha256, let source = latestSourcePerson256,
               a.count == w * h, source.count == w * h, (0...Self.maxAge).contains(now - latestFgTime) {
                return (a, source)
            }
            return (Self.zeroMask256, nil)
        }
        let (pb, substantial): (CVPixelBuffer?, Bool) = composeLock.withLock {
            Self.downsamplePersonMask(personMask, width: w, height: h,
                                      xTableCache: &composePersonXCache,
                                      into: &composePerson256)
            Self.composeDepthAnchoredRescueMask(
                fgAlpha: fgAlpha,
                personMask: composePerson256,
                depth: depthMap,
                width: w, height: h,
                faceBox: faceBox,
                background: background, sourcePerson: sourcePerson, scratch: &composeScratch
            )
            guard composeScratch.out.contains(where: { $0 >= 16 }) else { return (nil, false) }
            let isSubstantial = depthMode == .gated
                && Self.hasSubstantialRescue(composeScratch.out, width: w, height: h)
            return (makePixelBuffer(from: composeScratch.out, width: w, height: h, use256: true), isSubstantial)
        }
        guard let pb else { return nil }
        if substantial {
            noteGateTrigger(.fgDeficit, at: now, frame: frame)
        }
        let ver: UInt64 = lock.withLock {
            latestVersion &+= 1
            if latestVersion == 0 { latestVersion = 1 }
            return latestVersion
        }
        return MaskState(buffer: pb, version: ver, submitTime: now)
    }

    private func cacheSourcePerson(slot: Int, personMask: CVPixelBuffer) {
        Self.downsamplePersonMask(personMask, width: Self.depthWorkWidth, height: Self.depthWorkHeight,
                                  xTableCache: &workerScratch.personXCache,
                                  into: &workerScratch.sourcePerson256[slot])
    }

    private func runForegroundOnly(camera: CVPixelBuffer, personMask: CVPixelBuffer,
                                   rejectedFaces: [CGRect], generation: Int) -> (alpha: [UInt8], sourcePerson: [UInt8])? {
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: camera, options: [:])
        guard (try? handler.perform([req])) != nil, isCurrentSubmission(generation),
              let obs = req.results?.first, !obs.allInstances.isEmpty else { return nil }
        let instPB = obs.instanceMask
        let iw = CVPixelBufferGetWidth(instPB), ih = CVPixelBufferGetHeight(instPB)
        guard iw > 0, ih > 0 else { return nil }
        Self.readUInt8Plane(instPB, width: iw, height: ih, into: &workerScratch.labels512)
        let rejectedIDs = Self.rejectedInstanceIDs(labels: workerScratch.labels512, width: iw, height: ih,
                                                   rejectedFaces: rejectedFaces)
        let kept = obs.allInstances.subtracting(IndexSet(rejectedIDs))
        guard !kept.isEmpty, let softPB = try? obs.generateMask(forInstances: kept) else { return nil }
        let w = Self.depthWorkWidth, h = Self.depthWorkHeight
        let slot = workerScratch.alphaSlot
        workerScratch.alphaSlot = 1 - slot
        Self.readAlphaAsUInt8(softPB, width: w, height: h,
                              xTableCache: &workerScratch.alphaXCache,
                              into: &workerScratch.alpha256[slot])
        cacheSourcePerson(slot: slot, personMask: personMask)
        return (workerScratch.alpha256[slot], workerScratch.sourcePerson256[slot])
    }

    private func runLegacyVision(camera: CVPixelBuffer, personMask: CVPixelBuffer,
                                 background: BackgroundEvidence.Matches?,
                                 faceBox: CGRect?, rejectedFaces: [CGRect],
                                 at now: Double, frame: Int,
                                 generation: Int, canSkipEmpty: Bool,
                                 noteTrigger: Bool) -> ProbeResult {
        var result = ProbeResult()
        let iw = Self.maskWidth, ih = Self.maskHeight
        func readPersonMask() {
            Self.downsamplePersonMask(personMask, width: iw, height: ih,
                                      xTableCache: &workerScratch.personXCache,
                                      into: &workerScratch.person512)
        }

        let readMaskEarly = canSkipEmpty && faceBox == nil
        if readMaskEarly {
            readPersonMask()
            guard Self.hasLegacyPersonSupport(workerScratch.person512) else { return ProbeResult() }
            guard isCurrentSubmission(generation) else { return ProbeResult() }
        }
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: camera, options: [:])
        guard (try? handler.perform([req])) != nil, isCurrentSubmission(generation),
              let obs = req.results?.first, !obs.allInstances.isEmpty else { return ProbeResult() }
        let instPB = obs.instanceMask
        guard CVPixelBufferGetWidth(instPB) == iw, CVPixelBufferGetHeight(instPB) == ih else { return ProbeResult() }

        if !readMaskEarly { readPersonMask() }
        Self.readUInt8Plane(instPB, width: iw, height: ih, into: &workerScratch.labels512)
        let selection = Self.selectInstances(labels: workerScratch.labels512, personMask: workerScratch.person512,
                                             width: iw, height: ih,
                                             faceBox: faceBox, rejectedFaces: rejectedFaces)
        guard !selection.allKept.isEmpty else { return ProbeResult() }

        let keptIndexSet = IndexSet(selection.allKept)
        guard let softPB = try? obs.generateMask(forInstances: keptIndexSet) else { return ProbeResult() }
        Self.readAlphaAsUInt8(softPB, width: iw, height: ih,
                              xTableCache: &workerScratch.alphaXCache,
                              into: &workerScratch.fgAlpha512)

        background?.excludeStationary(&workerScratch.fgAlpha512, width: iw, height: ih)
        if depthMode == .gated {
            let w = Self.depthWorkWidth, h = Self.depthWorkHeight
            let slot = workerScratch.alphaSlot
            workerScratch.alphaSlot = 1 - slot
            Self.downsampleUInt8(workerScratch.fgAlpha512, srcW: iw, srcH: ih, dstW: w, dstH: h,
                                 xTableCache: &workerScratch.legacyDownXCache,
                                 into: &workerScratch.alpha256[slot])
            cacheSourcePerson(slot: slot, personMask: personMask)
            result.foreground = (workerScratch.alpha256[slot], workerScratch.sourcePerson256[slot])
        }

        let rescueBytes = Self.composeRescueMask(fgAlpha: workerScratch.fgAlpha512,
                                                 labels: workerScratch.labels512,
                                                 personMask: workerScratch.person512,
                                                 width: iw, height: ih,
                                                 faceBox: faceBox,
                                                 attachedInstances: selection.attachedObjects)
        var trigger: DepthGate.TriggerReason?
        if depthMode == .gated {
            trigger = Self.detectUncertaintyTrigger(fgAlpha: workerScratch.fgAlpha512,
                                                    labels: workerScratch.labels512,
                                                    personMask: workerScratch.person512,
                                                    width: iw, height: ih,
                                                    faceBox: faceBox,
                                                    rejectedFaces: rejectedFaces,
                                                    attachedInstances: selection.attachedObjects,
                                                    rescueBytes: rescueBytes)
            if noteTrigger, let trigger {
                noteGateTrigger(trigger, at: now, frame: frame, expectedGeneration: generation)
            }
        }
        result.trigger = trigger
        if rescueBytes.contains(where: { $0 >= 16 }) {
            result.buffer = makePixelBuffer(from: rescueBytes, width: iw, height: ih, use256: false)
        }
        return result
    }

    /// Detect genuine Vision foreground/person uncertainty for `LS_DEPTH_MODE=gated`
    /// without firing on bare open hands, separated fingers, hair rims (Rule 4),
    /// stationary background room objects, or 1-pixel noise specks.
    static func detectUncertaintyTrigger(fgAlpha: [UInt8], labels: [UInt8], personMask: [UInt8],
                                         width: Int, height: Int, faceBox: CGRect?,
                                         rejectedFaces: [CGRect] = [],
                                         attachedInstances: Set<Int> = [],
                                         rescueBytes: [UInt8]? = nil) -> DepthGate.TriggerReason? {
        let count = width * height
        guard fgAlpha.count == count, labels.count == count, personMask.count == count,
              width > 0, height > 0 else { return nil }
        let scale = max(1, width / 256)
        let rescue = rescueBytes ?? composeRescueMask(fgAlpha: fgAlpha,
                                                      labels: labels,
                                                      personMask: personMask,
                                                      width: width, height: height,
                                                      faceBox: faceBox,
                                                      attachedInstances: attachedInstances)
        var fgDeficitStrong = 0
        var faceHoleStrong = 0
        let fgThreshold = gatedSustainedRescueMinPixels * scale * scale
        let holeThreshold = gatedFaceHoleMinPixels * scale * scale
        for i in 0..<count where rescue[i] >= 128 {
            if fgAlpha[i] >= 170 {
                fgDeficitStrong += 1
                if fgDeficitStrong >= fgThreshold { return .fgDeficit }
            } else {
                faceHoleStrong += 1
                if faceHoleStrong >= holeThreshold { return .faceHole }
            }
        }
        // Detect thick non-person foreground deficits belonging to kept foreground instances
        // (e.g. dark sweater forearm/sleeve dipping translucent in bottom-left, or wide held
        // object outside the core chest band), strictly excluding thin <= 12 px hand/finger/hair
        // rims (Rule 4) and opaque-zero background chairs/wall objects outside the presenter span.
        let rejectedIDs = rejectedInstanceIDs(labels: labels, width: width, height: height,
                                              rejectedFaces: rejectedFaces)
        var rowLeft = [Int](repeating: width, count: height)
        var rowRight = [Int](repeating: -1, count: height)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where personMask[row + x] >= 140 {
                if x < rowLeft[y] { rowLeft[y] = x }
                if x > rowRight[y] { rowRight[y] = x }
            }
        }
        var deficit = [Bool](repeating: false, count: count)
        var anyCandidate = false
        for y in 0..<height {
            let row = y * width
            let rl = rowLeft[y], rr = rowRight[y]
            for x in 0..<width {
                let i = row + x
                guard fgAlpha[i] >= 180, personMask[i] < 160 else { continue }
                let id = Int(labels[i])
                if id > 0 && rejectedIDs.contains(id) { continue }
                let insideSpan = rl <= x && x <= rr
                let translucentBodyOrObject = personMask[i] >= 24
                let compactAttached = id > 0 && attachedInstances.contains(id)
                if insideSpan || translucentBodyOrObject || compactAttached {
                    deficit[i] = true
                    anyCandidate = true
                }
            }
        }
        guard anyCandidate else { return nil }
        let rErode = max(3, 3 * scale)
        let core = filterComponents(erodeBinary(deficit, w: width, h: height, radius: rErode, clampBottom: true),
                                    w: width, h: height, minArea: 120 * scale * scale)
        guard core.contains(true) else { return nil }
        let touchRadius = max(4, 4 * scale)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let i = row + x
                guard core[i] else { continue }
                let touches = (x >= touchRadius && personMask[i - touchRadius] >= 140)
                    || (x + touchRadius < width && personMask[i + touchRadius] >= 140)
                    || (y >= touchRadius && personMask[i - touchRadius * width] >= 140)
                    || (y + touchRadius < height && personMask[i + touchRadius * width] >= 140)
                if touches { return .fgDeficit }
            }
        }
        return nil
    }

    static func nearestXIndices(sourceWidth: Int, outputWidth: Int) -> [Int] {
        guard sourceWidth > 0, outputWidth > 0 else { return [] }
        var table = [Int](repeating: 0, count: outputWidth)
        for x in 0..<outputWidth {
            table[x] = min(sourceWidth - 1, (x * sourceWidth) / outputWidth)
        }
        return table
    }

    /// Compute exact 25th and 75th percentile indices (`sorted[n / 4]` and
    /// `sorted[min(n - 1, (n * 3) / 4)]`) from a counting histogram in O(bins).
    static func histogramQuartiles(histogram: [Int], totalCount n: Int) -> (q25: Int, q75: Int)? {
        guard n > 0 else { return nil }
        let target25 = n / 4
        let target75 = min(n - 1, (n * 3) / 4)
        var cumulative = 0
        var q25 = 0
        var found25 = false
        var q75 = 0
        for bin in 0..<histogram.count {
            let c = histogram[bin]
            if c == 0 { continue }
            cumulative += c
            if !found25 && cumulative > target25 {
                q25 = bin
                found25 = true
            }
            if cumulative > target75 {
                q75 = bin
                break
            }
        }
        return (q25, q75)
    }

    @inline(__always)
    private static func resetBuffer<T>(_ buf: inout [T], count: Int, value: T) {
        if buf.count == count {
            buf.withUnsafeMutableBufferPointer { ptr in
                ptr.update(repeating: value)
            }
        } else {
            buf = [T](repeating: value, count: count)
        }
    }

    @inline(__always)
    private static func ensureCount<T>(_ buf: inout [T], count: Int, defaultValue: T) {
        if buf.count != count {
            buf = [T](repeating: defaultValue, count: count)
        }
    }

    static func downsampleUInt8(_ src: [UInt8], srcW: Int, srcH: Int, dstW: Int, dstH: Int,
                                xTableCache: inout XIndexTableCache, into out: inout [UInt8]) {
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0, src.count == srcW * srcH else {
            resetBuffer(&out, count: max(0, dstW * dstH), value: 0)
            return
        }
        ensureCount(&out, count: dstW * dstH, defaultValue: 0)
        let xTable = xTableCache.table(sourceWidth: srcW, outputWidth: dstW)
        out.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            src.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress else { return }
                xTable.withUnsafeBufferPointer { xBuf in
                    guard let xBase = xBuf.baseAddress else { return }
                    for y in 0..<dstH {
                        let sy = min(srcH - 1, (y * srcH) / dstH)
                        let sRow = srcBase.advanced(by: sy * srcW)
                        let dRow = dstBase.advanced(by: y * dstW)
                        for x in 0..<dstW {
                            dRow[x] = sRow[xBase[x]]
                        }
                    }
                }
            }
        }
    }

    private static func rejectedInstanceIDs(labels: [UInt8], width: Int, height: Int,
                                            rejectedFaces: [CGRect]) -> Set<Int> {
        var ids = Set<Int>()
        for rf in rejectedFaces {
            let cx = min(width - 1, max(0, Int(rf.midX * CGFloat(width))))
            let cy = min(height - 1, max(0, Int((1 - rf.midY) * CGFloat(height))))
            let id = Int(labels[cy * width + cx])
            if id > 0 { ids.insert(id) }
        }
        return ids
    }

    private func makePixelBuffer(from bytes: [UInt8], width: Int, height: Int, use256: Bool = false) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let targetPool = use256 ? pool256 : pool
        if let targetPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, targetPool, &pb)
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, attrs as CFDictionary, &pb)
        }
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let dst = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        bytes.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            for y in 0..<height {
                dst.advanced(by: y * bpr).update(from: base.advanced(by: y * width), count: width)
            }
        }
        return pb
    }

    // MARK: - Pure, unit-testable mask selection & composition

    struct InstanceSelection: Equatable {
        let primary: Set<Int>
        let attachedObjects: Set<Int>
        var allKept: Set<Int> { primary.union(attachedObjects) }
    }

    private static let instancePersonAlpha: UInt8 = 128

    // With no face box, the selector needs solid person coverage for either
    // overlap or contact. Both use the same threshold as this early check.
    static func hasLegacyPersonSupport(_ personMask: [UInt8]) -> Bool {
        personMask.contains { $0 >= instancePersonAlpha }
    }

    /// Select foreground instances belonging to the presenter or compact objects/accessories
    /// physically touching the presenter, rejecting distant background objects, chair
    /// backrests, and other people's faces.
    static func selectInstances(labels: [UInt8], personMask: [UInt8],
                                width: Int, height: Int,
                                faceBox: CGRect?, rejectedFaces: [CGRect]) -> InstanceSelection {
        let count = width * height
        guard labels.count == count, personMask.count == count, width > 0, height > 0 else {
            return InstanceSelection(primary: [], attachedObjects: [])
        }
        var maxID = 0
        for v in labels { if Int(v) > maxID { maxID = Int(v) } }
        guard maxID > 0 else { return InstanceSelection(primary: [], attachedObjects: []) }

        var area = [Int](repeating: 0, count: maxID + 1)
        var personOverlap = [Int](repeating: 0, count: maxID + 1)
        var faceOverlap = [Int](repeating: 0, count: maxID + 1)
        var touchingPerson = [Int](repeating: 0, count: maxID + 1)
        var belowChinOutside = [Int](repeating: 0, count: maxID + 1)
        var minY = [Int](repeating: height, count: maxID + 1)
        var maxY = [Int](repeating: -1, count: maxID + 1)
        var minX = [Int](repeating: width, count: maxID + 1)
        var maxX = [Int](repeating: -1, count: maxID + 1)

        // Vision faceBox is normalized bottom-up; buffers are top-down.
        let fx0: Int, fx1: Int, fy0: Int, fy1: Int, chinLimit: Int, faceArea: Int
        if let f = faceBox, f.width > 0, f.height > 0 {
            fx0 = max(0, Int(floor(f.minX * CGFloat(width))))
            fx1 = min(width - 1, Int(ceil(f.maxX * CGFloat(width))))
            fy0 = max(0, Int(floor((1 - f.maxY) * CGFloat(height))))
            fy1 = min(height - 1, Int(ceil((1 - f.minY) * CGFloat(height))))
            chinLimit = min(height - 1, fy1 + Int(0.15 * f.height * CGFloat(height)))
            faceArea = max(1, (fx1 - fx0 + 1) * (fy1 - fy0 + 1))
        } else {
            fx0 = 0; fx1 = -1; fy0 = 0; fy1 = -1; chinLimit = height / 2; faceArea = 1
        }

        // Reject any instance containing a rejected background person's face center.
        var rejectedIDs = Set<Int>()
        for rf in rejectedFaces {
            let cx = min(width - 1, max(0, Int(rf.midX * CGFloat(width))))
            let cy = min(height - 1, max(0, Int((1 - rf.midY) * CGFloat(height))))
            let id = Int(labels[cy * width + cx])
            if id > 0 { rejectedIDs.insert(id) }
        }

        // Stride-2 scan is 4x faster and ample for instance statistics.
        for y in stride(from: 0, to: height, by: 2) {
            let row = y * width
            let inFaceY = y >= fy0 && y <= fy1
            for x in stride(from: 0, to: width, by: 2) {
                let idx = row + x
                let id = Int(labels[idx])
                guard id > 0 else { continue }
                area[id] += 4
                if x < minX[id] { minX[id] = x }
                if x > maxX[id] { maxX[id] = x }
                if y < minY[id] { minY[id] = y }
                if y > maxY[id] { maxY[id] = y }
                let p = personMask[idx]
                if p >= instancePersonAlpha {
                    personOverlap[id] += 4
                } else {
                    if y > chinLimit && p < 32 { belowChinOutside[id] += 4 }
                    // Check 4-neighborhood at +-4 px for contact with the person silhouette.
                    let touch = (x >= 4 && personMask[idx - 4] >= instancePersonAlpha)
                        || (x + 4 < width && personMask[idx + 4] >= instancePersonAlpha)
                        || (y >= 4 && personMask[idx - 4 * width] >= instancePersonAlpha)
                        || (y + 4 < height && personMask[idx + 4 * width] >= instancePersonAlpha)
                    if touch { touchingPerson[id] += 1 }
                }
                if inFaceY && x >= fx0 && x <= fx1 { faceOverlap[id] += 4 }
            }
        }

        var primary = Set<Int>()
        var attached = Set<Int>()
        let totalPixels = Double(count)
        let hasFace = faceBox != nil && fx1 >= fx0 && fy1 >= fy0
        let fw = max(1, fx1 - fx0)
        let fh = max(1, fy1 - fy0)
        for id in 1...maxID where !rejectedIDs.contains(id) && area[id] >= 32 {
            let overlapFrac = Double(personOverlap[id]) / Double(area[id])
            let faceFrac = hasFace ? Double(faceOverlap[id]) / Double(faceArea) : 0
            if faceFrac >= 0.20 || overlapFrac >= 0.30 {
                primary.insert(id)
                continue
            }
            // Compact held object or accessory touching the presenter (phone, mug, headphones).
            let areaFrac = Double(area[id]) / totalPixels
            let belowOutsideFrac = Double(belowChinOutside[id]) / Double(area[id])
            let boxW = max(0, maxX[id] - minX[id])
            let boxH = max(0, maxY[id] - minY[id])
            let touchesLowerEdge = maxY[id] >= height - max(10, height / 12)
            let looksLikeChairBack = belowOutsideFrac > 0.62 && touchesLowerEdge && areaFrac > 0.022
            let looksLikeWideChair = hasFace && minX[id] < fx0 - fw / 3 && maxX[id] > fx1 + fw / 3 && maxY[id] > fy0 + fh / 2
            let looksLikeTallChairWing = hasFace && belowOutsideFrac > 0.70 && boxH > Int(1.35 * Double(fh))
            let looksLikeHeadrest = hasFace && boxW > Int(1.25 * Double(fw)) && boxH > Int(0.45 * Double(fh))
                && maxY[id] > fy0 + fh / 2 && minY[id] < fy1 + fh / 2
            let looksLikeChair = looksLikeChairBack || looksLikeWideChair || looksLikeTallChairWing || looksLikeHeadrest
            let compactRelativeToFace = !hasFace || (boxW <= Int(1.25 * Double(fw)) && boxH <= Int(1.50 * Double(fh)))
            let minTouch = max(4, 2 * max(1, width / 256))
            if touchingPerson[id] >= minTouch && areaFrac <= 0.045 && !touchesLowerEdge && compactRelativeToFace && !looksLikeChair {
                attached.insert(id)
            }
        }
        return InstanceSelection(primary: primary, attachedObjects: attached)
    }

    // Four distant opaque samples can also surround a single weak pixel
    // on a moving chin or finger. Require a real interior before feathering.
    private static func openFaceHoles(_ holes: [Bool], width: Int, height: Int, scale: Int) -> [Bool] {
        let core = erodeBinary(holes, w: width, h: height, radius: scale)
        return dilateBinary(core, w: width, h: height, radius: scale - 1)
    }

    /// Build the additive rescue mask (`0` where personMask is already sufficient, soft
    /// `fgAlpha` ONLY for thick missing blobs like over-ear headphones or translucent held
    /// phones/mugs). Thin 1-5 px silhouette rims, moving hand lag, finger gaps, chair
    /// backrests, and distant background stay strictly at `0` so 2016x1512 Apple accurate
    /// hand/hair edges remain untouched.
    static func composeRescueMask(fgAlpha: [UInt8], labels: [UInt8], personMask: [UInt8],
                                  width: Int, height: Int,
                                  faceBox: CGRect?, attachedInstances: Set<Int>) -> [UInt8] {
        let count = width * height
        var out = [UInt8](repeating: 0, count: count)
        guard fgAlpha.count == count, labels.count == count, personMask.count == count,
              width > 0, height > 0 else { return out }

        // 1. Per-row horizontal solid-person span (detects interior torso/chest held objects).
        var rowLeft = [Int](repeating: width, count: height)
        var rowRight = [Int](repeating: -1, count: height)
        let gw = 64, gh = 64
        var solidCell = [Bool](repeating: false, count: gw * gh)
        var headCell = [Bool](repeating: false, count: gw * gh)

        let hasFace = faceBox != nil && faceBox!.width > 0 && faceBox!.height > 0
        let fx0 = hasFace ? max(0, Int(floor(faceBox!.minX * CGFloat(width)))) : 0
        let fx1 = hasFace ? min(width - 1, Int(ceil(faceBox!.maxX * CGFloat(width)))) : -1
        let fy0 = hasFace ? max(0, Int(floor((1 - faceBox!.maxY) * CGFloat(height)))) : 0
        let fy1 = hasFace ? min(height - 1, Int(ceil((1 - faceBox!.minY) * CGFloat(height)))) : -1
        let fw = max(1, fx1 - fx0)
        let fh = max(1, fy1 - fy0)

        // Tight Head Accessory Halo: covers over-ear headphone cups & headband over crown,
        // staying strictly above the neck/shoulder/chair-backrest zone.
        let haloX0 = hasFace ? max(0, fx0 - Int(0.48 * Double(fw))) : 0
        let haloX1 = hasFace ? min(width - 1, fx1 + Int(0.48 * Double(fw))) : -1
        let haloY0 = hasFace ? max(0, fy0 - Int(0.50 * Double(fh))) : 0
        let haloY1 = hasFace ? min(height - 1, fy1 - Int(0.05 * Double(fh))) : -1

        // Core chest/torso horizontal band for interior held-object promotion so chair
        // backrests visible through wide armpit/elbow gaps are never filled.
        let torsoX0 = hasFace ? max(0, fx0 - Int(0.60 * Double(fw))) : 0
        let torsoX1 = hasFace ? min(width - 1, fx1 + Int(0.60 * Double(fw))) : (width - 1)

        for y in 0..<height {
            let row = y * width
            let gy = y * gh / height
            let inHeadY = hasFace && y >= haloY0 && y <= haloY1
            for x in 0..<width {
                if personMask[row + x] >= 140 {
                    if x < rowLeft[y] { rowLeft[y] = x }
                    if x > rowRight[y] { rowRight[y] = x }
                    let gx = x * gw / width
                    solidCell[gy * gw + gx] = true
                    if inHeadY && x >= haloX0 && x <= haloX1 {
                        headCell[gy * gw + gx] = true
                    }
                }
            }
        }

        let headRadiusCells = hasFace ? max(3, min(12, Int(ceil(0.55 * Double(fw) / 8.0)))) : 5
        let objectRadiusCells = hasFace ? max(3, min(10, Int(ceil(0.45 * Double(fw) / 8.0)))) : 5
        let nearHead = dilateGrid(headCell, gw: gw, gh: gh, radius: headRadiusCells)
        let nearBody = dilateGrid(solidCell, gw: gw, gh: gh, radius: objectRadiusCells)

        // 1b. Chair-backrest connectivity veto: if a non-attached foreground mass sticks out
        //     outside the shoulders/torso below the chin and continues upward behind the neck
        //     and head, it is a high-back chair backrest/headrest, never headphones.
        var chairConnected = [Bool](repeating: false, count: count)
        if hasFace {
            let chairSeedY = min(height - 1, fy1 + max(6, fh / 3))
            var stack = [Int]()
            for y in chairSeedY..<height {
                let row = y * width
                let rl = rowLeft[y], rr = rowRight[y]
                for x in 0..<width {
                    let i = row + x
                    guard fgAlpha[i] >= 170, personMask[i] < 40 else { continue }
                    guard x < rl || x > rr else { continue }
                    let id = Int(labels[i])
                    guard id == 0 || !attachedInstances.contains(id) else { continue }
                    chairConnected[i] = true
                    stack.append(i)
                }
            }
            while let idx = stack.popLast() {
                let x = idx % width, y = idx / width
                if x > 0 {
                    let n = idx - 1
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
                if x + 1 < width {
                    let n = idx + 1
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
                if y > 0 {
                    let n = idx - width
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
                if y + 1 < height {
                    let n = idx + width
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
            }
        }

        // 2. Collect raw deficit candidates in two separate binary planes:
        //    - headDeficit (headphones/headband, eroded by 3 px to kill hair/head rims)
        //    - bodyDeficit (held phone/mug, eroded by 5 px to kill hand/finger rims & finger gaps)
        var headDeficit = [Bool](repeating: false, count: count)
        var bodyDeficit = [Bool](repeating: false, count: count)
        var anyHead = false, anyBody = false

        for y in 0..<height {
            let row = y * width
            let gy = y * gh / height
            let rl = rowLeft[y], rr = rowRight[y]
            let inHeadY = hasFace && y >= haloY0 && y <= haloY1
            for x in 0..<width {
                let i = row + x
                let fg = fgAlpha[i]
                let p = personMask[i]
                // Require genuine large deficit (foreground solid, personMask missing/translucent).
                guard fg >= 170, p < 175 else { continue }
                let cell = gy * gw + (x * gw / width)

                if inHeadY && x >= haloX0 && x <= haloX1 && nearHead[cell] && !chairConnected[i] {
                    headDeficit[i] = true
                    anyHead = true
                    continue
                }

                // Interior translucent object (phone/mug in front of core chest) OR compact attached object.
                let isInterior = rl <= x && x <= rr
                    && x >= torsoX0 && x <= torsoX1
                    && (!hasFace || y > fy1)
                    && !chairConnected[i]
                let id = Int(labels[i])
                let isAttached = id > 0 && attachedInstances.contains(id) && nearBody[cell]
                if (isInterior || isAttached) && fg >= 180 {
                    bodyDeficit[i] = true
                    anyBody = true
                }
            }
        }

        // 2b. Strictly enclosed small interior holes inside the upper body/face (e.g. eye/bridge
        //     dip when both hands cover the face and face detection drops out): requires
        //     partial personMask >= 50 and solid personMask >= 230 on all 4 cardinal sides
        //     within a tight span so outer silhouettes and open finger gaps are never touched.
        let scale = max(1, width / 256) // 2 at 512x512, 1 at 256x256
        var faceHoleRescued = [Bool](repeating: false, count: count)
        var anyFaceHole = false
        let holeY0 = hasFace ? max(1, fy0) : max(1, height / 10)
        let holeY1 = hasFace ? min(height - 2, fy1) : min(height - 2, Int(0.60 * Double(height)))
        let maxSpan = hasFace ? max(8 * scale, fw / 3) : (9 * scale)
        if holeY0 <= holeY1 {
            for y in holeY0...holeY1 {
                let row = y * width
                let rl = rowLeft[y], rr = rowRight[y]
                let x0 = hasFace ? max(1, fx0) : max(1, rl + 2)
                let x1 = hasFace ? min(width - 2, fx1) : min(width - 2, rr - 2)
                guard x0 <= x1 else { continue }
                for x in x0...x1 {
                    let i = row + x
                    guard personMask[i] >= 50, personMask[i] < 200, !chairConnected[i] else { continue }
                    var hasL = false, hasR = false, hasU = false, hasD = false
                    for d in 1...maxSpan {
                        if !hasL && x - d >= 0 && personMask[row + x - d] >= 230 { hasL = true }
                        if !hasR && x + d < width && personMask[row + x + d] >= 230 { hasR = true }
                        if !hasU && y - d >= 0 && personMask[(y - d) * width + x] >= 230 { hasU = true }
                        if !hasD && y + d < height && personMask[(y + d) * width + x] >= 230 { hasD = true }
                        if hasL && hasR && hasU && hasD { break }
                    }
                    if hasL && hasR && hasU && hasD {
                        faceHoleRescued[i] = true
                        anyFaceHole = true
                    }
                }
            }
        }

        if anyFaceHole {
            faceHoleRescued = openFaceHoles(faceHoleRescued, width: width, height: height, scale: scale)
            anyFaceHole = faceHoleRescued.contains(true)
        }
        guard anyHead || anyBody || anyFaceHole else { return out }

        // 3. Morphological opening (erode thin boundary rims -> reject small specks ->
        //    recessed dilate 1 px shyer than raw fgAlpha so blocky 512x512 borders never
        //    poke into the background wall).
        var rescued = faceHoleRescued
        var anyRescued = anyFaceHole

        if anyHead {
            let rErode = max(2, 2 * scale)     // 4 px at 512x512 (kills <= 8 px rims)
            let rDilate = max(1, rErode - 1)   // recessed 1 px inside fgAlpha boundary
            let maxHeadCompArea = hasFace ? Int(0.55 * Double(fw * fh)) : Int.max
            let core = filterComponents(erodeBinary(headDeficit, w: width, h: height, radius: rErode),
                                        w: width, h: height, minArea: 28 * scale * scale, maxArea: maxHeadCompArea)
            let grown = dilateBinary(core, w: width, h: height, radius: rDilate)
            for i in 0..<count where grown[i] && headDeficit[i] {
                rescued[i] = true
                anyRescued = true
            }
        }

        if anyBody {
            let rErode = max(3, 3 * scale)     // 6 px at 512x512 (kills <= 12 px finger rims/gaps)
            let rDilate = max(2, rErode - 1)   // recessed 1 px inside fgAlpha boundary
            let core = filterComponents(erodeBinary(bodyDeficit, w: width, h: height, radius: rErode),
                                        w: width, h: height, minArea: 45 * scale * scale)
            let grown = dilateBinary(core, w: width, h: height, radius: rDilate)
            for i in 0..<count where grown[i] && bodyDeficit[i] {
                rescued[i] = true
                anyRescued = true
            }
        }

        guard anyRescued else { return out }

        // 4. Write rescued pixels weighted by fgAlpha (or solid 255 for enclosed interior face
        //    holes) and apply a gentle 3x3 feather so transitions stay smooth.
        var rawOut = [UInt8](repeating: 0, count: count)
        for i in 0..<count where rescued[i] {
            rawOut[i] = faceHoleRescued[i] ? 255 : fgAlpha[i]
        }
        for y in 1..<(height - 1) {
            let row = y * width
            for x in 1..<(width - 1) {
                let i = row + x
                if rawOut[i] == 0 && rawOut[i - 1] == 0 && rawOut[i + 1] == 0 && rawOut[i - width] == 0 && rawOut[i + width] == 0 {
                    continue
                }
                let sum = Int(rawOut[i - width - 1]) + Int(rawOut[i - width]) + Int(rawOut[i - width + 1])
                    + Int(rawOut[i - 1]) + 2 * Int(rawOut[i]) + Int(rawOut[i + 1])
                    + Int(rawOut[i + width - 1]) + Int(rawOut[i + width]) + Int(rawOut[i + width + 1])
                let feathered = UInt8(min(255, sum / 10))
                out[i] = faceHoleRescued[i] ? feathered : min(feathered, fgAlpha[i])
            }
        }
        return out
    }

    /// Dual-signal near-field depth + Vision foreground-instance rescue mask.
    /// Rescues held objects of any size/colour (phones, mugs, newspapers, books, clear bottles)
    /// anchored in depth to the presenter, while rejecting chairs, pillows, desks, bookshelves,
    /// and concrete walls, and leaving open hands, spread fingers, and hair strictly untouched.
    static func composeDepthAnchoredRescueMask(
        fgAlpha: [UInt8], labels: [UInt8], personMask: [UInt8], depth: [Float],
        width: Int, height: Int, faceBox: CGRect?, attachedInstances: Set<Int> = []
    ) -> [UInt8] {
        var scratch = ComposeScratch()
        composeDepthAnchoredRescueMask(
            fgAlpha: fgAlpha, labels: labels, personMask: personMask, depth: depth,
            width: width, height: height, faceBox: faceBox, attachedInstances: attachedInstances,
            scratch: &scratch
        )
        return scratch.out
    }

    static func composeDepthAnchoredRescueMask(
        fgAlpha: [UInt8], labels: [UInt8]? = nil, personMask: [UInt8], depth: [Float],
        width: Int, height: Int, faceBox: CGRect?, attachedInstances: Set<Int> = [],
        background: BackgroundEvidence.Matches? = nil, sourcePerson: [UInt8]? = nil,
        scratch: inout ComposeScratch
    ) {
        let count = max(0, width * height)
        Self.resetBuffer(&scratch.out, count: count, value: 0)
        guard width > 0, height > 0,
              fgAlpha.count == count, labels == nil || labels?.count == count,
              personMask.count == count, depth.count == count else { return }

        let hasFace = faceBox != nil && faceBox!.width > 0 && faceBox!.height > 0
        let fx0 = hasFace ? max(0, Int(floor(faceBox!.minX * CGFloat(width)))) : 0
        let fx1 = hasFace ? min(width - 1, Int(ceil(faceBox!.maxX * CGFloat(width)))) : -1
        let fy0 = hasFace ? max(0, Int(floor((1 - faceBox!.maxY) * CGFloat(height)))) : 0
        let fy1 = hasFace ? min(height - 1, Int(ceil((1 - faceBox!.minY) * CGFloat(height)))) : -1
        let fw = max(1, fx1 - fx0)
        let fh = max(1, fy1 - fy0)

        // 1. Measure presenter vs background disparity statistics (higher disparity = closer).
        scratch.personD.removeAll(keepingCapacity: true)
        if scratch.personD.capacity < count / 8 { scratch.personD.reserveCapacity(count / 8) }
        Self.resetBuffer(&scratch.personXHist, count: width, value: 0)
        scratch.faceD.removeAll(keepingCapacity: true)
        if scratch.faceD.capacity < 1024 { scratch.faceD.reserveCapacity(1024) }
        scratch.bgD.removeAll(keepingCapacity: true)
        if scratch.bgD.capacity < count / 16 { scratch.bgD.reserveCapacity(count / 16) }
        scratch.allD.removeAll(keepingCapacity: true)
        if scratch.allD.capacity < count / 16 { scratch.allD.reserveCapacity(count / 16) }

        for y in stride(from: 0, to: height, by: 2) {
            let row = y * width
            let inFaceY = hasFace && y >= fy0 && y <= fy1
            for x in stride(from: 0, to: width, by: 2) {
                let i = row + x
                let p = personMask[i]
                let d = depth[i]
                if p >= 220 {
                    scratch.personD.append(d)
                    scratch.personXHist[x] += 1
                    if inFaceY && x >= fx0 && x <= fx1 { scratch.faceD.append(d) }
                } else if p <= 10 && fgAlpha[i] <= 20 && (x & 3) == 0 && (y & 3) == 0 {
                    scratch.bgD.append(d)
                }
                if (x & 3) == 0 && (y & 3) == 0 { scratch.allD.append(d) }
            }
        }
        let personCount = scratch.personD.count
        guard personCount >= 32,
              let quartiles = Self.histogramQuartiles(histogram: scratch.personXHist, totalCount: personCount) else {
            return
        }
        scratch.personD.sort()
        let pX25 = quartiles.q25
        let pX75 = quartiles.q75
        let pXSpan = max(1, pX75 - pX25)
        let chestLeft = max(0, pX25 - (pXSpan * 3) / 8)
        let chestRight = min(width - 1, pX75 + (pXSpan * 3) / 8)
        let dP25 = scratch.personD[personCount / 4]
        let dP50 = scratch.personD[personCount / 2]
        let dP85 = scratch.personD[min(personCount - 1, (personCount * 85) / 100)]

        let dFace: Float
        if scratch.faceD.count >= 16 {
            scratch.faceD.sort()
            dFace = scratch.faceD[scratch.faceD.count / 2]
        } else {
            dFace = dP50
        }
        if !scratch.allD.isEmpty { scratch.allD.sort() }
        let dBg: Float
        if scratch.bgD.count >= 16 {
            scratch.bgD.sort()
            dBg = scratch.bgD[scratch.bgD.count / 2]
        } else if !scratch.allD.isEmpty {
            dBg = scratch.allD[scratch.allD.count / 10]
        } else {
            dBg = 0
        }
        let dMax: Float = !scratch.allD.isEmpty
            ? scratch.allD[min(scratch.allD.count - 1, (scratch.allD.count * 99) / 100)]
            : dP85

        let span = max(Float(0.06), max(dFace, dP50) - dBg)
        let dNearFloor = max(min(dFace, dP25) - 0.04 * span, dBg + 0.42 * span)
        let dStrongFront = max(min(dP85, dFace + 0.30 * span) + 0.04 * span, dFace + 0.18 * span)
        let dFurnitureCeil = max(max(dFace, dP50) + 0.25 * span, 0.52 * (dFace + dMax))
        let maxDrop = max(Float(0.06), 0.16 * span)
        let scale = max(1, width / 256)

        func isBackground(_ i: Int) -> Bool {
            background?.contains(x: i % width, y: i / width, width: width, height: height) == true
        }

        // 2. Dual-signal near-field candidate map (strictly no fgAlpha==0 flooding into shelves/armpits):
        //    - Path A: Vision foreground instance solid AND at/in front of presenter depth floor.
        //    - Path B1: Strictly closer than presenter's torso/face plane (catches objects with 0-lag
        //      even when Vision foreground-instance drops out or lags by 1-2 frames).
        Self.ensureCount(&scratch.nearCand, count: count, defaultValue: false)
        for i in 0..<count {
            let d = depth[i]
            scratch.nearCand[i] = ((fgAlpha[i] >= 145 && d >= dNearFloor) || d >= dStrongFront) && !isBackground(i)
        }

        // 3. Geodesic depth connectivity from solid presenter seeds (`personMask >= 240`).
        //    Allows stepping onto closer held objects (positive depth jump) and smooth
        //    surfaces, while blocking sharp drops deeper into background chairs/pillows/walls.
        // Exhaust paths above the bottom 1/32 before expanding through that band.
        // A tabletop can join a distant chair to an elbow, even before erosion.
        let bottomStart = (height - max(1, height / 32)) * width
        Self.resetBuffer(&scratch.geoNear, count: count, value: false)
        Self.resetBuffer(&scratch.viaBottom, count: count, value: false)
        scratch.upper.removeAll(keepingCapacity: true)
        scratch.lower.removeAll(keepingCapacity: true)

        @inline(__always)
        func tryEnqueueGeo(_ n: Int, d0: Float, throughBottom: Bool) {
            if !scratch.geoNear[n] && scratch.nearCand[n] && personMask[n] < 246 {
                if depth[n] >= d0 - maxDrop {
                    scratch.geoNear[n] = true
                    if throughBottom || n >= bottomStart {
                        scratch.viaBottom[n] = true
                        scratch.lower.append(n)
                    } else {
                        scratch.upper.append(n)
                    }
                }
            }
        }

        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let i = row + x
                guard personMask[i] >= 240 else { continue }
                let d0 = depth[i]
                if x > 0 { tryEnqueueGeo(i - 1, d0: d0, throughBottom: false) }
                if x + 1 < width { tryEnqueueGeo(i + 1, d0: d0, throughBottom: false) }
                if y > 0 { tryEnqueueGeo(i - width, d0: d0, throughBottom: false) }
                if y + 1 < height { tryEnqueueGeo(i + width, d0: d0, throughBottom: false) }
            }
        }

        let anyBody = !scratch.upper.isEmpty || !scratch.lower.isEmpty
        while let idx = scratch.upper.popLast() ?? scratch.lower.popLast() {
            let x = idx % width, y = idx / width
            let d0 = depth[idx]
            let isViaBottom = scratch.viaBottom[idx]
            if x > 0 { tryEnqueueGeo(idx - 1, d0: d0, throughBottom: isViaBottom) }
            if x + 1 < width { tryEnqueueGeo(idx + 1, d0: d0, throughBottom: isViaBottom) }
            if y > 0 { tryEnqueueGeo(idx - width, d0: d0, throughBottom: isViaBottom) }
            if y + 1 < height { tryEnqueueGeo(idx + width, d0: d0, throughBottom: isViaBottom) }
        }

        // 4. Head accessory halo (over-ear headphones) gated by depth + enclosed face holes.
        Self.resetBuffer(&scratch.rowLeft, count: height, value: width)
        Self.resetBuffer(&scratch.rowRight, count: height, value: -1)
        let gw = 64, gh = 64
        Self.resetBuffer(&scratch.headCell, count: gw * gh, value: false)
        let haloX0 = hasFace ? max(0, fx0 - Int(0.48 * Double(fw))) : 0
        let haloX1 = hasFace ? min(width - 1, fx1 + Int(0.48 * Double(fw))) : -1
        let haloY0 = hasFace ? max(0, fy0 - Int(0.50 * Double(fh))) : 0
        let haloY1 = hasFace ? min(height - 1, fy1 - Int(0.05 * Double(fh))) : -1

        for y in 0..<height {
            let row = y * width
            let gy = y * gh / height
            let inHeadY = hasFace && y >= haloY0 && y <= haloY1
            for x in 0..<width {
                if personMask[row + x] >= 140 {
                    if x < scratch.rowLeft[y] { scratch.rowLeft[y] = x }
                    if x > scratch.rowRight[y] { scratch.rowRight[y] = x }
                    if inHeadY && x >= haloX0 && x <= haloX1 {
                        scratch.headCell[gy * gw + (x * gw / width)] = true
                    }
                }
            }
        }
        let headRadiusCells = hasFace ? max(3, min(12, Int(ceil(0.55 * Double(fw) / 8.0)))) : 5
        Self.dilateGrid(scratch.headCell, gw: gw, gh: gh, radius: headRadiusCells,
                        tmp: &scratch.gridTmp, out: &scratch.nearHead)

        Self.resetBuffer(&scratch.headDeficit, count: count, value: false)
        var anyHead = false
        let headDepthFloor = dFace - 0.12 * span
        if hasFace {
            for y in haloY0...haloY1 {
                let row = y * width
                let gy = y * gh / height
                for x in haloX0...haloX1 {
                    let i = row + x
                    guard fgAlpha[i] >= 170, personMask[i] < 175, depth[i] >= headDepthFloor, !isBackground(i) else { continue }
                    if scratch.nearHead[gy * gw + (x * gw / width)] {
                        scratch.headDeficit[i] = true
                        anyHead = true
                    }
                }
            }
        }

        Self.resetBuffer(&scratch.faceHoleRescued, count: count, value: false)
        var anyFaceHole = false
        let holeY0 = hasFace ? max(1, fy0) : max(1, height / 10)
        let holeY1 = hasFace ? min(height - 2, fy1) : min(height - 2, Int(0.60 * Double(height)))
        let maxSpan = hasFace ? max(8 * scale, fw / 3) : (9 * scale)
        if holeY0 <= holeY1 {
            for y in holeY0...holeY1 {
                let row = y * width
                let rl = scratch.rowLeft[y], rr = scratch.rowRight[y]
                let x0 = hasFace ? max(1, fx0) : max(1, rl + 2)
                let x1 = hasFace ? min(width - 2, fx1) : min(width - 2, rr - 2)
                guard x0 <= x1 else { continue }
                for x in x0...x1 {
                    let i = row + x
                    guard personMask[i] >= 50, personMask[i] < 200 else { continue }
                    var hasL = false, hasR = false, hasU = false, hasD = false
                    for d in 1...maxSpan {
                        if !hasL && x - d >= 0 && personMask[row + x - d] >= 230 { hasL = true }
                        if !hasR && x + d < width && personMask[row + x + d] >= 230 { hasR = true }
                        if !hasU && y - d >= 0 && personMask[(y - d) * width + x] >= 230 { hasU = true }
                        if !hasD && y + d < height && personMask[(y + d) * width + x] >= 230 { hasD = true }
                        if hasL && hasR && hasU && hasD { break }
                    }
                    if hasL && hasR && hasU && hasD {
                        scratch.faceHoleRescued[i] = true
                        anyFaceHole = true
                    }
                }
            }
        }

        if anyFaceHole {
            scratch.faceHoleRescued = openFaceHoles(scratch.faceHoleRescued, width: width, height: height, scale: scale)
            anyFaceHole = scratch.faceHoleRescued.contains(true)
        }
        let dExtremeFront = max(max(dFace, dP50) + 1.25 * span, max(dFace, dP50) + 0.22)
        guard anyHead || anyBody || anyFaceHole || dMax >= dExtremeFront else { return }

        // 5. Rule 4 thick-core morphological opening + bounded geodesic reconstruction.
        //    Any 1-5 px hand/hair/finger rim or spread-finger gap vanishes under rErode=6
        //    leaving 0 seeds and strictly 0 rescue pixels. Real held objects keep a solid core
        //    and reconstruct cleanly to their corners, handles, and bottom-edge extent.
        Self.resetBuffer(&scratch.bodyRescued, count: count, value: false)
        Self.resetBuffer(&scratch.headRescued, count: count, value: false)
        var anyBodyRescued = false
        var anyHeadRescued = false

        if anyHead {
            let rErode = max(2, 2 * scale)
            let rDilate = max(1, rErode - 1)
            let maxHeadCompArea = hasFace ? Int(0.55 * Double(fw * fh)) : Int.max
            Self.erodeBinary(scratch.headDeficit, w: width, h: height, radius: rErode,
                             tmp: &scratch.morphTmp, out: &scratch.morphOut)
            Self.filterComponents(scratch.morphOut, w: width, h: height,
                                  minArea: 28 * scale * scale, maxArea: maxHeadCompArea,
                                  visited: &scratch.filterVisited, out: &scratch.filterOut,
                                  stack: &scratch.filterStack, comp: &scratch.filterComp)
            Self.dilateBinary(scratch.filterOut, w: width, h: height, radius: rDilate,
                              tmp: &scratch.morphTmp, out: &scratch.morphOut2)
            for i in 0..<count where scratch.morphOut2[i] && scratch.headDeficit[i] {
                scratch.headRescued[i] = true
                anyHeadRescued = true
            }
        }

        if anyBody {
            // rErode = 2*scale (4 px at 512x512, 2 px at 256x256): kills <= 8 px finger/hair rims
            // (0 px changed on spread fingers & hair) while preserving thin clear bottles & lowered phones.
            let rErode = max(2, 2 * scale)
            // A nearly opaque palm is not a missing object. Only a substantial
            // deficit can seed reconstruction, even when disparity is very high.
            for i in 0..<count {
                scratch.nearCand[i] = scratch.geoNear[i] && personMask[i] < 210
            }
            Self.erodeBinary(scratch.nearCand, w: width, h: height, radius: rErode, clampBottom: true,
                             tmp: &scratch.morphTmp, out: &scratch.morphOut)
            Self.filterComponents(scratch.morphOut, w: width, h: height, minArea: 22 * scale * scale,
                                  visited: &scratch.filterVisited, out: &scratch.filterOut,
                                  stack: &scratch.filterStack, comp: &scratch.filterComp)

            // Bounded geodesic reconstruction per depth-connected component + Side-Border Furniture Veto:
            // Split across depth cliffs (|dn - d0| > maxDrop) so a couch arm/chair wing/bookshelf
            // touching the left or right frame border is cleanly rejected, while an unfolded
            // newspaper/book/mug/phone/bottle reconstructs cleanly (including thin clear-bottle rims
            // and 1-frame moving tips along constant depth).
            Self.resetBuffer(&scratch.visitedCore, count: count, value: false)
            let maxReconSteps = 48 * scale
            let motionTipSteps = 8 * scale
            let rimDepthFloor = dBg + 0.45 * span
            Self.resetBuffer(&scratch.rDist, count: count, value: -1)
            Self.resetBuffer(&scratch.rTip, count: count, value: 0)
            // Reconstructions overlap. A shorter one can reach part of the
            // chair without reaching the border, so resolve vetoes last.
            // 0 = none, 1 = rescue, 2 = veto
            Self.resetBuffer(&scratch.decision, count: count, value: 0)

            @inline(__always)
            func tryVisitCore(_ n: Int, d0: Float) {
                if scratch.filterOut[n] && !scratch.visitedCore[n] && abs(depth[n] - d0) <= maxDrop {
                    scratch.visitedCore[n] = true
                    scratch.cStack.append(n)
                }
            }

            @inline(__always)
            func tryReconStep(_ n: Int, dist: Int, tip: Int, d0: Float) {
                if scratch.rDist[n] >= 0 || personMask[n] >= 246 || isBackground(n) { return }
                let dn = depth[n]
                let nx = n % width
                let awayFromSide = nx > 2 * scale && nx < width - 1 - 2 * scale
                let isSolidFgRim = fgAlpha[n] >= 160 && dn >= rimDepthFloor && awayFromSide
                let isClearTip = fgAlpha[n] >= 140 && tip < 6 * scale && awayFromSide
                    && dn >= dBg + 0.12 * span
                let stepTol: Float = isClearTip ? max(maxDrop * 2.5, 0.35)
                    : (isSolidFgRim ? max(maxDrop * 1.9, 0.22) : maxDrop)
                if abs(dn - d0) > stepTol { return }
                if scratch.geoNear[n] {
                    scratch.rDist[n] = Int16(dist + 1)
                    scratch.rTip[n] = 0
                    scratch.rQueue.append(n)
                    scratch.grown.append(n)
                } else if (fgAlpha[n] >= 120 && dn >= rimDepthFloor) || isClearTip {
                    // Clear-plastic bottle rim/neck or slightly recessed edge of a verified core
                    let maxRimSteps = isSolidFgRim ? motionTipSteps * 2 : motionTipSteps
                    scratch.rDist[n] = Int16(dist + 1)
                    scratch.rTip[n] = Int16(tip + 1)
                    if tip + 1 <= maxRimSteps {
                        scratch.rQueue.append(n)
                        scratch.grown.append(n)
                    }
                } else if tip < motionTipSteps && dn >= dNearFloor && abs(dn - d0) <= 0.042 {
                    // Short constant-depth bridge for 1-frame moving object tip (e.g. raised bottle)
                    scratch.rDist[n] = Int16(dist + 1)
                    scratch.rTip[n] = Int16(tip + 1)
                    scratch.rQueue.append(n)
                    scratch.grown.append(n)
                }
            }

            for start in 0..<count where scratch.filterOut[start] && !scratch.visitedCore[start] {
                // Collect one depth-smooth core component.
                scratch.cStack.removeAll(keepingCapacity: true)
                scratch.compPixels.removeAll(keepingCapacity: true)
                scratch.visitedCore[start] = true
                scratch.cStack.append(start)
                while let idx = scratch.cStack.popLast() {
                    scratch.compPixels.append(idx)
                    let x = idx % width, y = idx / width
                    let d0 = depth[idx]
                    if x > 0 { tryVisitCore(idx - 1, d0: d0) }
                    if x + 1 < width { tryVisitCore(idx + 1, d0: d0) }
                    if y > 0 { tryVisitCore(idx - width, d0: d0) }
                    if y + 1 < height { tryVisitCore(idx + width, d0: d0) }
                }
                guard scratch.compPixels.count >= 22 * scale * scale else { continue }

                // Reconstruct this single component inside depth-smooth geoNear + clear-object rims +
                // short constant-depth motion tips (never jumping a depth cliff!).
                scratch.rQueue.removeAll(keepingCapacity: true)
                if scratch.rQueue.capacity < scratch.compPixels.count * 4 {
                    scratch.rQueue.reserveCapacity(scratch.compPixels.count * 4)
                }
                scratch.grown.removeAll(keepingCapacity: true)
                if scratch.grown.capacity < scratch.compPixels.count * 4 {
                    scratch.grown.reserveCapacity(scratch.compPixels.count * 4)
                }
                var fgSolidCount = 0
                var compMinX = width
                var compMaxX = -1
                scratch.depthSample.removeAll(keepingCapacity: true)
                if !Self.deferFurnitureDepth, scratch.depthSample.capacity < scratch.compPixels.count {
                    scratch.depthSample.reserveCapacity(scratch.compPixels.count)
                }
                for idx in scratch.compPixels {
                    scratch.rDist[idx] = 0
                    scratch.rTip[idx] = 0
                    scratch.rQueue.append(idx)
                    scratch.grown.append(idx)
                    if fgAlpha[idx] >= 120 { fgSolidCount += 1 }
                    if !Self.deferFurnitureDepth { scratch.depthSample.append(depth[idx]) }
                    let cx = idx % width
                    if cx < compMinX { compMinX = cx }
                    if cx > compMaxX { compMaxX = cx }
                }
                var rHead = 0
                var touchesSideBorder = false

                while rHead < scratch.rQueue.count {
                    let idx = scratch.rQueue[rHead]; rHead += 1
                    let dist = Int(scratch.rDist[idx])
                    let tip = Int(scratch.rTip[idx])
                    let x = idx % width, y = idx / width
                    if x < compMinX { compMinX = x }
                    if x > compMaxX { compMaxX = x }
                    if x <= scale || x >= width - 1 - scale { touchesSideBorder = true }
                    if dist >= maxReconSteps { continue }
                    let d0 = depth[idx]
                    if x > 0 { tryReconStep(idx - 1, dist: dist, tip: tip, d0: d0) }
                    if x + 1 < width { tryReconStep(idx + 1, dist: dist, tip: tip, d0: d0) }
                    if y > 0 { tryReconStep(idx - width, dist: dist, tip: tip, d0: d0) }
                    if y + 1 < height { tryReconStep(idx + width, dist: dist, tip: tip, d0: d0) }
                }

                // Side-Border Furniture Veto: stationary couches/bookshelves/chair arms enter from
                // the left/right frame border either behind dFurnitureCeil OR completely outside
                // the presenter's torso column (computed from personMask so it works even when
                // head tilt hides face detection), whereas a wide held newspaper spans into the
                // presenter's chest/hands column.
                let fgFrac = Float(fgSolidCount) / Float(max(1, scratch.compPixels.count))
                let outsideChestColumn = compMinX > chestRight || compMaxX < chestLeft
                var isSideFurniture = touchesSideBorder && outsideChestColumn
                if !Self.deferFurnitureDepth || (touchesSideBorder && !outsideChestColumn) {
                    if Self.deferFurnitureDepth {
                        scratch.depthSample.reserveCapacity(scratch.compPixels.count)
                        for idx in scratch.compPixels { scratch.depthSample.append(depth[idx]) }
                    }
                    scratch.depthSample.sort()
                    let compD75 = scratch.depthSample[min(scratch.depthSample.count - 1, (scratch.depthSample.count * 75) / 100)]
                    isSideFurniture = touchesSideBorder
                        && (compD75 < dFurnitureCeil || outsideChestColumn || (fgFrac < 0.35 && compD75 < max(dStrongFront, dFurnitureCeil + 0.12 * span)))
                }
                if !isSideFurniture {
                    // Measure the exterior core alone. Neither the tabletop nor a
                    // supported object over the chest can lend it instance support.
                    var exteriorCount = 0
                    var supportedCount = 0
                    if touchesSideBorder {
                        for idx in scratch.grown where scratch.filterOut[idx] && idx < bottomStart && scratch.viaBottom[idx] {
                            let x = idx % width
                            guard x < chestLeft || x > chestRight else { continue }
                            exteriorCount += 1
                            if fgAlpha[idx] >= 120 { supportedCount += 1 }
                        }
                    }
                    let rejectBridge = exteriorCount >= 22 * scale * scale
                        && supportedCount * 100 < 35 * exteriorCount
                    for idx in scratch.grown where scratch.decision[idx] != 2 {
                        let independentLink = scratch.geoNear[idx] && !scratch.viaBottom[idx]
                        scratch.decision[idx] = rejectBridge && !independentLink ? 2 : 1
                    }
                }
                for idx in scratch.grown {
                    scratch.rDist[idx] = -1
                    scratch.rTip[idx] = 0
                }
            }
            for idx in 0..<count where scratch.decision[idx] == 1 {
                scratch.bodyRescued[idx] = true
                anyBodyRescued = true
            }
        }

        // 5b. Ultra-near-field protruding thin objects (e.g. metallic bombilla straw sticking
        //     above a mate gourd) & translucent near-camera held objects where Vision fgAlpha == 0
        //     and Apple personMask drops or turns ghostly, while near-field depth sits far in front
        //     of the presenter's face/torso plane. Strictly anchored to existing personMask >= 120
        //     and reconstructed only from >= 4*scale excursions back down the neck so 1-5 px hand,
        //     finger, and hair rims remain strictly untouched (Rule 4: 0 changed pixels).
        if dMax >= dExtremeFront {
            Self.resetBuffer(&scratch.extVisited, count: count, value: false)
            Self.resetBuffer(&scratch.extAnchored, count: count, value: false)
            scratch.extStack.removeAll(keepingCapacity: true)
            scratch.extComp.removeAll(keepingCapacity: true)

            @inline(__always)
            func tryVisitExtreme(_ n: Int) {
                if !scratch.extVisited[n] && depth[n] >= dExtremeFront && !isBackground(n) {
                    scratch.extVisited[n] = true
                    scratch.extStack.append(n)
                }
            }

            for start in 0..<count where !scratch.extVisited[start] && depth[start] >= dExtremeFront && !isBackground(start) {
                scratch.extStack.removeAll(keepingCapacity: true)
                scratch.extComp.removeAll(keepingCapacity: true)
                scratch.extVisited[start] = true
                scratch.extStack.append(start)
                var personAnchorCount = 0
                while let idx = scratch.extStack.popLast() {
                    scratch.extComp.append(idx)
                    if personMask[idx] >= 120 { personAnchorCount += 1 }
                    let x = idx % width, y = idx / width
                    if x > 0 { tryVisitExtreme(idx - 1) }
                    if x + 1 < width { tryVisitExtreme(idx + 1) }
                    if y > 0 { tryVisitExtreme(idx - width) }
                    if y + 1 < height { tryVisitExtreme(idx + width) }
                }
                if personAnchorCount >= 25 * scale * scale {
                    for idx in scratch.extComp { scratch.extAnchored[idx] = true }
                }
            }

            Self.resetBuffer(&scratch.distFromSolid, count: count, value: -1)
            scratch.dQueue.removeAll(keepingCapacity: true)
            for i in 0..<count where scratch.extAnchored[i] && personMask[i] >= 180 {
                scratch.distFromSolid[i] = 0
                scratch.dQueue.append(i)
            }
            var dHead = 0

            @inline(__always)
            func tryStepSolidDist(_ n: Int, nextD: Int16) {
                if scratch.extAnchored[n] && scratch.distFromSolid[n] < 0 {
                    scratch.distFromSolid[n] = nextD
                    scratch.dQueue.append(n)
                }
            }

            while dHead < scratch.dQueue.count {
                let idx = scratch.dQueue[dHead]; dHead += 1
                let nextD = scratch.distFromSolid[idx] + 1
                if nextD > Int16(48 * scale) { continue }
                let x = idx % width, y = idx / width
                if x > 0 { tryStepSolidDist(idx - 1, nextD: nextD) }
                if x + 1 < width { tryStepSolidDist(idx + 1, nextD: nextD) }
                if y > 0 { tryStepSolidDist(idx - width, nextD: nextD) }
                if y + 1 < height { tryStepSolidDist(idx + width, nextD: nextD) }
            }

            // (a) Translucent ultra-near held-object interiors (Apple personMask 80..229).
            Self.resetBuffer(&scratch.outVisited, count: count, value: false)

            @inline(__always)
            func tryVisitOut(_ n: Int) {
                if scratch.extAnchored[n] && !scratch.outVisited[n] && personMask[n] < 230 && !scratch.bodyRescued[n] {
                    scratch.outVisited[n] = true
                    scratch.extStack.append(n)
                }
            }

            @inline(__always)
            func tryKeepBack(_ n: Int, curD: Int16) {
                if scratch.extAnchored[n] && !scratch.keepExt[n] && personMask[n] < 230 {
                    let nd = scratch.distFromSolid[n]
                    if curD < 0 || (nd >= 1 && nd < curD) {
                        scratch.keepExt[n] = true
                        scratch.bQueue.append(n)
                    }
                }
            }

            for start in 0..<count where scratch.extAnchored[start] && !scratch.outVisited[start]
                && personMask[start] < 230 && !scratch.bodyRescued[start] {
                scratch.extStack.removeAll(keepingCapacity: true)
                scratch.extComp.removeAll(keepingCapacity: true)
                scratch.outVisited[start] = true
                scratch.extStack.append(start)
                var interiorSeeds = 0
                var translucentCount = 0
                var touchesSide = false
                scratch.farSeeds.removeAll(keepingCapacity: true)
                while let idx = scratch.extStack.popLast() {
                    scratch.extComp.append(idx)
                    let x = idx % width, y = idx / width
                    if x <= scale || x >= width - 1 - scale { touchesSide = true }
                    if personMask[idx] >= 80 { translucentCount += 1 }
                    let ds = Int(scratch.distFromSolid[idx])
                    if ds >= 4 * scale || ds < 0 {
                        // An isolated one-sample line along the silhouette has
                        // no interior, even if its disparity is extreme.
                        if x > 0 && x + 1 < width && y > 0 && y + 1 < height,
                           scratch.extAnchored[idx - 1], scratch.extAnchored[idx + 1],
                           scratch.extAnchored[idx - width], scratch.extAnchored[idx + width] {
                            interiorSeeds += 1
                        }
                        scratch.farSeeds.append(idx)
                    }
                    if x > 0 { tryVisitOut(idx - 1) }
                    if x + 1 < width { tryVisitOut(idx + 1) }
                    if y > 0 { tryVisitOut(idx - width) }
                    if y + 1 < height { tryVisitOut(idx + width) }
                }
                guard scratch.extComp.count >= 20 * scale * scale else { continue }
                if translucentCount * 3 >= scratch.extComp.count && scratch.extComp.count >= 60 * scale * scale {
                    for idx in scratch.extComp {
                        scratch.bodyRescued[idx] = true
                        anyBodyRescued = true
                    }
                } else if !touchesSide && interiorSeeds >= 12 * scale * scale {
                    // (b) Reconstruct thin protrusion strictly from farSeeds back down the neck
                    //     along decreasing distFromSolid (never wrapping around hand/finger rims).
                    Self.resetBuffer(&scratch.keepExt, count: count, value: false)
                    scratch.bQueue.removeAll(keepingCapacity: true)
                    if scratch.bQueue.capacity < scratch.farSeeds.count * 2 {
                        scratch.bQueue.reserveCapacity(scratch.farSeeds.count * 2)
                    }
                    for idx in scratch.farSeeds {
                        scratch.keepExt[idx] = true
                        scratch.bQueue.append(idx)
                    }
                    var bHead = 0
                    while bHead < scratch.bQueue.count {
                        let idx = scratch.bQueue[bHead]; bHead += 1
                        let curD = scratch.distFromSolid[idx]
                        guard curD > 1 || curD < 0 else { continue }
                        let x = idx % width, y = idx / width
                        if x > 0 { tryKeepBack(idx - 1, curD: curD) }
                        if x + 1 < width { tryKeepBack(idx + 1, curD: curD) }
                        if y > 0 { tryKeepBack(idx - width, curD: curD) }
                        if y + 1 < height { tryKeepBack(idx + width, curD: curD) }
                    }
                    for idx in scratch.bQueue {
                        scratch.bodyRescued[idx] = true
                        anyBodyRescued = true
                    }
                }
            }
        }

        guard anyBodyRescued || anyHeadRescued || anyFaceHole else { return }

        // Remove a stale silhouette before growing seams. Use the measured
        // head corridor when available. Without face lock, require a substantial
        // displaced area in the upper half of both silhouettes, not a moving rim.
        if let sourcePerson, sourcePerson.count == count {
            let endRow: Int
            if hasFace {
                endRow = max(0, fy1 + 1)
            } else {
                func upperHalf(_ mask: [UInt8]) -> Int {
                    guard let first = mask.firstIndex(where: { $0 >= 175 }),
                          let last = mask.lastIndex(where: { $0 >= 175 }) else { return 0 }
                    return (first / width + last / width) / 2 + 1
                }
                endRow = min(upperHalf(sourcePerson), upperHalf(personMask))
            }
            scratch.cStack.removeAll(keepingCapacity: true)
            for i in 0..<(endRow * width) where scratch.bodyRescued[i] || scratch.headRescued[i] {
                guard sourcePerson[i] >= 175, personMask[i] < 175 else { continue }
                if hasFace && (i % width < haloX0 || i % width > haloX1) { continue }
                scratch.cStack.append(i)
            }
            if hasFace || scratch.cStack.count >= gatedSustainedRescueMinPixels * scale * scale {
                for i in scratch.cStack {
                    scratch.bodyRescued[i] = false
                    scratch.headRescued[i] = false
                }
            }
        }

        // 6. Zero-moat seam overlap: dilate rescued body pixels by 2 px strictly INSIDE
        //    personMask >= 60 (never into background) so hand/object junctions stay opaque 1.0.
        Self.resetBuffer(&scratch.seamOverlap, count: count, value: false)
        if anyBodyRescued {
            Self.dilateBinary(scratch.bodyRescued, w: width, h: height, radius: max(1, scale),
                              tmp: &scratch.morphTmp, out: &scratch.morphOut)
            for i in 0..<count where scratch.morphOut[i] && !scratch.bodyRescued[i] && personMask[i] >= 60 {
                scratch.seamOverlap[i] = true
            }
        }

        Self.ensureCount(&scratch.rawOut, count: count, defaultValue: 0)
        for i in 0..<count {
            if scratch.faceHoleRescued[i] || scratch.seamOverlap[i] {
                scratch.rawOut[i] = 255
            } else if scratch.bodyRescued[i] {
                scratch.rawOut[i] = fgAlpha[i] >= 145 ? max(fgAlpha[i], 235) : 255
            } else if scratch.headRescued[i] {
                scratch.rawOut[i] = fgAlpha[i]
            } else {
                scratch.rawOut[i] = 0
            }
        }

        // 7. Gentle 3x3 feather on outer silhouette edges only; keep interior & person seams solid.
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let i = row + x
                let v = scratch.rawOut[i]
                if y == 0 || y == height - 1 || x == 0 || x == width - 1 {
                    scratch.out[i] = v
                    continue
                }
                if v == 0 && scratch.rawOut[i - 1] == 0 && scratch.rawOut[i + 1] == 0
                    && scratch.rawOut[i - width] == 0 && scratch.rawOut[i + width] == 0 {
                    continue
                }
                let solidNeighbor = scratch.rawOut[i - 1] >= 220 && scratch.rawOut[i + 1] >= 220
                    && scratch.rawOut[i - width] >= 220 && scratch.rawOut[i + width] >= 220
                if scratch.seamOverlap[i] || scratch.faceHoleRescued[i]
                    || (v >= 220 && (solidNeighbor || personMask[i] >= 60)) {
                    scratch.out[i] = v
                    continue
                }
                let sum = Int(scratch.rawOut[i - width - 1]) + Int(scratch.rawOut[i - width]) + Int(scratch.rawOut[i - width + 1])
                    + Int(scratch.rawOut[i - 1]) + 2 * Int(v) + Int(scratch.rawOut[i + 1])
                    + Int(scratch.rawOut[i + width - 1]) + Int(scratch.rawOut[i + width]) + Int(scratch.rawOut[i + width + 1])
                scratch.out[i] = UInt8(min(255, sum / 10))
            }
        }
    }

    private static func erodeBinary(_ src: [Bool], w: Int, h: Int, radius: Int, clampBottom: Bool = false) -> [Bool] {
        var tmp: [Bool] = []
        var out: [Bool] = []
        erodeBinary(src, w: w, h: h, radius: radius, clampBottom: clampBottom, tmp: &tmp, out: &out)
        return out
    }

    private static func erodeBinary(_ src: [Bool], w: Int, h: Int, radius: Int, clampBottom: Bool = false,
                                    tmp: inout [Bool], out: inout [Bool]) {
        guard radius > 0 else {
            out = src
            return
        }
        let count = w * h
        resetBuffer(&tmp, count: count, value: false)
        for y in 0..<h {
            let row = y * w
            var run = 0
            for x in 0..<w {
                if src[row + x] { run += 1 } else { run = 0 }
                if run >= 2 * radius + 1 { tmp[row + x - radius] = true }
            }
        }
        resetBuffer(&out, count: count, value: false)
        for x in 0..<w {
            var run = 0
            for y in 0..<h {
                if tmp[y * w + x] { run += 1 } else { run = 0 }
                if run >= 2 * radius + 1 { out[(y - radius) * w + x] = true }
            }
            if clampBottom && tmp[(h - 1) * w + x] {
                for extra in 1...radius {
                    run += 1
                    if run >= 2 * radius + 1 {
                        let ty = h - 1 + extra - radius
                        if ty >= 0 && ty < h { out[ty * w + x] = true }
                    }
                }
            }
        }
    }

    static func dilateBinary(_ src: [Bool], w: Int, h: Int, radius: Int) -> [Bool] {
        var tmp: [Bool] = []
        var out: [Bool] = []
        dilateBinary(src, w: w, h: h, radius: radius, tmp: &tmp, out: &out)
        return out
    }

    private static func dilateBinary(_ src: [Bool], w: Int, h: Int, radius: Int,
                                     tmp: inout [Bool], out: inout [Bool]) {
        guard radius > 0 else {
            out = src
            return
        }
        let count = w * h
        resetBuffer(&tmp, count: count, value: false)
        for y in 0..<h {
            let row = y * w
            var last = -radius - 1
            for x in 0..<w {
                if src[row + x] { last = x }
                if x - last <= radius { tmp[row + x] = true }
            }
            last = w + radius
            for x in stride(from: w - 1, through: 0, by: -1) {
                if src[row + x] { last = x }
                if last - x <= radius { tmp[row + x] = true }
            }
        }
        resetBuffer(&out, count: count, value: false)
        for x in 0..<w {
            var last = -radius - 1
            for y in 0..<h {
                if tmp[y * w + x] { last = y }
                if y - last <= radius { out[y * w + x] = true }
            }
            last = h + radius
            for y in stride(from: h - 1, through: 0, by: -1) {
                if tmp[y * w + x] { last = y }
                if last - y <= radius { out[y * w + x] = true }
            }
        }
    }

    private static func filterComponents(_ src: [Bool], w: Int, h: Int, minArea: Int, maxArea: Int = Int.max) -> [Bool] {
        var visited: [Bool] = []
        var out: [Bool] = []
        var stack: [Int] = []
        var comp: [Int] = []
        filterComponents(src, w: w, h: h, minArea: minArea, maxArea: maxArea,
                         visited: &visited, out: &out, stack: &stack, comp: &comp)
        return out
    }

    private static func filterComponents(_ src: [Bool], w: Int, h: Int, minArea: Int, maxArea: Int = Int.max,
                                         visited: inout [Bool], out: inout [Bool],
                                         stack: inout [Int], comp: inout [Int]) {
        let count = w * h
        resetBuffer(&visited, count: count, value: false)
        resetBuffer(&out, count: count, value: false)
        stack.removeAll(keepingCapacity: true)
        comp.removeAll(keepingCapacity: true)
        for start in 0..<count where src[start] && !visited[start] {
            stack.removeAll(keepingCapacity: true)
            comp.removeAll(keepingCapacity: true)
            visited[start] = true
            stack.append(start)
            while let idx = stack.popLast() {
                comp.append(idx)
                let x = idx % w, y = idx / w
                if x > 0 { let n = idx - 1; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
                if x + 1 < w { let n = idx + 1; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
                if y > 0 { let n = idx - w; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
                if y + 1 < h { let n = idx + w; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
            }
            if comp.count >= minArea && comp.count <= maxArea {
                for idx in comp { out[idx] = true }
            }
        }
    }

    private static func dilateGrid(_ grid: [Bool], gw: Int, gh: Int, radius: Int) -> [Bool] {
        var tmp: [Bool] = []
        var out: [Bool] = []
        dilateGrid(grid, gw: gw, gh: gh, radius: radius, tmp: &tmp, out: &out)
        return out
    }

    private static func dilateGrid(_ grid: [Bool], gw: Int, gh: Int, radius: Int,
                                   tmp: inout [Bool], out: inout [Bool]) {
        guard radius > 0 else {
            out = grid
            return
        }
        let count = gw * gh
        resetBuffer(&tmp, count: count, value: false)
        for y in 0..<gh {
            let row = y * gw
            for x in 0..<gw where grid[row + x] {
                for u in max(0, x - radius)...min(gw - 1, x + radius) { tmp[row + u] = true }
            }
        }
        resetBuffer(&out, count: count, value: false)
        for y in 0..<gh {
            let row = y * gw
            for x in 0..<gw where tmp[row + x] {
                for v in max(0, y - radius)...min(gh - 1, y + radius) { out[v * gw + x] = true }
            }
        }
    }

    static func downsamplePersonMask(_ pb: CVPixelBuffer, width: Int, height: Int,
                                     xTableCache: inout XIndexTableCache, into out: inout [UInt8]) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
            resetBuffer(&out, count: max(0, width * height), value: 0)
            return
        }
        let sw = CVPixelBufferGetWidth(pb), sh = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard sw > 0, sh > 0 else {
            resetBuffer(&out, count: width * height, value: 0)
            return
        }
        ensureCount(&out, count: width * height, defaultValue: 0)
        let xTable = xTableCache.table(sourceWidth: sw, outputWidth: width)
        out.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            xTable.withUnsafeBufferPointer { xBuf in
                guard let xBase = xBuf.baseAddress else { return }
                for y in 0..<height {
                    let sy = min(sh - 1, (y * sh) / height)
                    let srcRow = base.advanced(by: sy * bpr)
                    let dstRow = dstBase.advanced(by: y * width)
                    for x in 0..<width {
                        dstRow[x] = srcRow[xBase[x]]
                    }
                }
            }
        }
    }

    private static func readUInt8Plane(_ pb: CVPixelBuffer, width: Int, height: Int, into out: inout [UInt8]) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
            resetBuffer(&out, count: max(0, width * height), value: 0)
            return
        }
        ensureCount(&out, count: width * height, defaultValue: 0)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        out.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            for y in 0..<height {
                dstBase.advanced(by: y * width).update(from: base.advanced(by: y * bpr), count: width)
            }
        }
    }

    static func readAlphaAsUInt8(_ pb: CVPixelBuffer, width: Int, height: Int,
                                 xTableCache: inout XIndexTableCache, into out: inout [UInt8]) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard width > 0, height > 0,
              let raw = CVPixelBufferGetBaseAddress(pb) else {
            resetBuffer(&out, count: max(0, width * height), value: 0)
            return
        }
        let sw = CVPixelBufferGetWidth(pb), sh = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard sw > 0, sh > 0 else {
            resetBuffer(&out, count: width * height, value: 0)
            return
        }
        let xTable = xTableCache.table(sourceWidth: sw, outputWidth: width)
        if fmt == kCVPixelFormatType_OneComponent32Float {
            ensureCount(&out, count: width * height, defaultValue: 0)
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                xTable.withUnsafeBufferPointer { xBuf in
                    guard let xBase = xBuf.baseAddress else { return }
                    for y in 0..<height {
                        let sy = min(sh - 1, (y * sh) / height)
                        let srcRow = raw.advanced(by: sy * bpr).assumingMemoryBound(to: Float.self)
                        let dstRow = dstBase.advanced(by: y * width)
                        for x in 0..<width {
                            let v = srcRow[xBase[x]]
                            dstRow[x] = v <= 0 ? 0 : (v >= 1 ? 255 : UInt8(v * 255.0 + 0.5))
                        }
                    }
                }
            }
        } else if fmt == kCVPixelFormatType_OneComponent8 {
            ensureCount(&out, count: width * height, defaultValue: 0)
            let bytes = raw.assumingMemoryBound(to: UInt8.self)
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                xTable.withUnsafeBufferPointer { xBuf in
                    guard let xBase = xBuf.baseAddress else { return }
                    for y in 0..<height {
                        let sy = min(sh - 1, (y * sh) / height)
                        let srcRow = bytes.advanced(by: sy * bpr)
                        let dstRow = dstBase.advanced(by: y * width)
                        for x in 0..<width {
                            dstRow[x] = srcRow[xBase[x]]
                        }
                    }
                }
            }
        } else {
            resetBuffer(&out, count: width * height, value: 0)
        }
    }
}
