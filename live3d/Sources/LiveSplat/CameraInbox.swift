// AVCapture's delegate must return before the next exposure. Vision may take longer.
import AVFoundation
import CoreMedia
import Foundation

/// Pre-inference PTS pacing gate. Keeps monotonic fractional-phase spacing so
/// lower target frame rates (24, 20, 15 fps) drop excess frames before Vision or depth run.
struct FrameCadencePacer {
    static let fullFPS = 30.0

    private(set) var targetFPS: Double = 0
    private var nextDuePTS: Double?
    private var lastAcceptedPTS: Double?
    private var lastStep: Double = 0

    var isActive: Bool { targetFPS > 0 && targetFPS < Self.fullFPS }

    mutating func setTargetFPS(_ fps: Double) {
        let normalized: Double
        if !fps.isFinite || fps <= 0 || fps >= Self.fullFPS {
            normalized = 0
        } else {
            normalized = max(1, fps)
        }
        guard abs(normalized - targetFPS) > 1e-6 else { return }
        targetFPS = normalized
        if !isActive {
            nextDuePTS = nil
            lastStep = 0
            return
        }
        let step = 1.0 / targetFPS
        if abs(step - lastStep) > 1e-9 {
            if let last = lastAcceptedPTS {
                nextDuePTS = last + step
            }
            lastStep = step
        }
    }

    mutating func reset() {
        nextDuePTS = nil
        lastAcceptedPTS = nil
        lastStep = 0
    }

    mutating func shouldAccept(pts: Double, targetFPS fps: Double) -> Bool {
        setTargetFPS(fps)
        return shouldAccept(pts: pts)
    }

    mutating func shouldAccept(pts: Double) -> Bool {
        guard isActive else {
            if pts.isFinite { lastAcceptedPTS = pts }
            return true
        }
        guard pts.isFinite else { return true }
        let step = 1.0 / targetFPS
        let tolerance = min(0.003, step * 0.1)
        if let last = lastAcceptedPTS, pts < last - 0.001 {
            lastAcceptedPTS = pts
            nextDuePTS = pts + step
            lastStep = step
            return true
        }
        guard let due = nextDuePTS else {
            lastAcceptedPTS = pts
            nextDuePTS = pts + step
            lastStep = step
            return true
        }
        if pts - due > 1.0 {
            lastAcceptedPTS = pts
            nextDuePTS = pts + step
            lastStep = step
            return true
        }
        let elapsed = pts + tolerance - due
        guard elapsed >= 0 else { return false }
        let steps = floor(elapsed / step) + 1
        nextDuePTS = due + steps * step
        lastAcceptedPTS = pts
        lastStep = step
        return true
    }
}

/// Computes the effective pre-inference target FPS from explicit switches
/// (`LS_TARGET_FPS` / `LSTargetFPS`) and thermal / Low Power Mode state
/// (`LS_THERMAL_PACING` / `LSThermalPacing`) with upward hysteresis.
final class ThermalCadenceController {
    static let fullFPS = FrameCadencePacer.fullFPS
    static let targetFPSEnvKey = "LS_TARGET_FPS"
    static let targetFPSDefaultsKey = "LSTargetFPS"
    static let thermalPacingEnvKey = "LS_THERMAL_PACING"
    static let thermalPacingDefaultsKey = "LSThermalPacing"

    enum Tier: Int, Comparable {
        case nominal = 0
        case fair = 1
        case serious = 2

        static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Config: Equatable {
        /// `nil` when unset; `30.0` when explicitly set to `0` or `>= 30`; `1..<30` for an explicit cap.
        let explicitTargetFPS: Double?
        /// Defaults to `true` (`"1"`) on this branch.
        let thermalPacing: Bool

        static func parseTargetFPS(env: [String: String], defaults: UserDefaults?) -> Double? {
            if let raw = env[ThermalCadenceController.targetFPSEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return normalizeTargetFPS(Double(raw))
            }
            if let value = defaults?.object(forKey: ThermalCadenceController.targetFPSDefaultsKey) {
                if let str = value as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : normalizeTargetFPS(Double(trimmed))
                }
                if let num = value as? NSNumber {
                    return normalizeTargetFPS(num.doubleValue)
                }
            }
            return nil
        }

        private static func normalizeTargetFPS(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value >= 0 else { return nil }
            if value == 0 || value >= fullFPS { return fullFPS }
            return max(1, value)
        }

        private static func parseBool(_ raw: String) -> Bool? {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "on": return true
            case "0", "false", "no", "off": return false
            default: return nil
            }
        }

        static func parseThermalPacing(env: [String: String], defaults: UserDefaults?) -> Bool {
            if let raw = env[ThermalCadenceController.thermalPacingEnvKey],
               let parsed = parseBool(raw) {
                return parsed
            }
            if let value = defaults?.object(forKey: ThermalCadenceController.thermalPacingDefaultsKey) {
                if let boolValue = value as? Bool { return boolValue }
                if let str = value as? String, let parsed = parseBool(str) { return parsed }
                if let num = value as? NSNumber { return num.intValue != 0 }
            }
            return true
        }

        static func load(env: [String: String] = ProcessInfo.processInfo.environment,
                         defaults: UserDefaults? = .standard) -> Config {
            Config(explicitTargetFPS: parseTargetFPS(env: env, defaults: defaults),
                   thermalPacing: parseThermalPacing(env: env, defaults: defaults))
        }
    }

    struct Evaluation: Equatable {
        let fps: Double
        let tier: Tier
        let changed: Bool
    }

    private let lock = NSLock()
    private let recoveryHold: Double
    private var config: Config
    private var liveCapture: Bool
    private var previewVisible: Bool
    private var initialized = false
    private var effectiveTier: Tier = .nominal
    private var recoveryStart: Double?
    private var publishedFPS: Double = fullFPS

    init(config: Config = .load(), recoveryHold: Double = 30.0,
         liveCapture: Bool = false, previewVisible: Bool = true) {
        self.config = config
        self.recoveryHold = max(0, recoveryHold)
        self.liveCapture = liveCapture
        self.previewVisible = previewVisible
    }

    var currentConfig: Config { lock.withLock { config } }
    var currentFPS: Double { lock.withLock { publishedFPS } }
    var currentTier: Tier { lock.withLock { effectiveTier } }

    func configure(env: [String: String], defaults: UserDefaults? = .standard) {
        lock.withLock {
            config = Config.load(env: env, defaults: defaults)
        }
    }

    func setLiveCapture(_ live: Bool) {
        lock.withLock {
            liveCapture = live
        }
    }

    func setPreviewVisible(_ visible: Bool) {
        lock.withLock {
            previewVisible = visible
        }
    }

    static func rawTier(thermalState: ProcessInfo.ThermalState, lowPowerMode: Bool) -> Tier {
        switch thermalState {
        case .serious, .critical:
            return .serious
        case .fair:
            return .fair
        case .nominal:
            return lowPowerMode ? .fair : .nominal
        @unknown default:
            return .serious
        }
    }

    func evaluate(thermalState: ProcessInfo.ThermalState, lowPowerMode: Bool, at now: Double) -> Evaluation {
        lock.withLock {
            // Deterministic offline replay stays unaffected when LS_TARGET_FPS is unset.
            guard liveCapture else {
                let fps = config.explicitTargetFPS ?? Self.fullFPS
                let changed = abs(fps - publishedFPS) > 1e-6
                publishedFPS = fps
                return Evaluation(fps: fps, tier: .nominal, changed: changed)
            }
            guard config.thermalPacing else {
                let fps = config.explicitTargetFPS ?? Self.fullFPS
                let changed = abs(fps - publishedFPS) > 1e-6
                publishedFPS = fps
                return Evaluation(fps: fps, tier: .nominal, changed: changed)
            }
            let raw = Self.rawTier(thermalState: thermalState, lowPowerMode: lowPowerMode)
            if !initialized {
                initialized = true
                effectiveTier = raw
                recoveryStart = nil
            } else if raw > effectiveTier {
                effectiveTier = raw
                recoveryStart = nil
            } else if raw < effectiveTier {
                if let start = recoveryStart {
                    if now - start >= recoveryHold {
                        effectiveTier = Tier(rawValue: effectiveTier.rawValue - 1) ?? .nominal
                        recoveryStart = raw < effectiveTier ? now : nil
                    }
                } else {
                    recoveryStart = now
                }
            } else {
                recoveryStart = nil
            }
            let thermalFPS: Double
            switch effectiveTier {
            case .nominal: thermalFPS = Self.fullFPS
            case .fair: thermalFPS = previewVisible ? 24.0 : 20.0
            case .serious: thermalFPS = 15.0
            }
            let fps = config.explicitTargetFPS.map { min($0, thermalFPS) } ?? thermalFPS
            let changed = abs(fps - publishedFPS) > 1e-6
            publishedFPS = fps
            return Evaluation(fps: fps, tier: effectiveTier, changed: changed)
        }
    }

    func evaluateProcessInfo(at now: Double) -> Evaluation {
        let info = ProcessInfo.processInfo
        return evaluate(thermalState: info.thermalState, lowPowerMode: info.isLowPowerModeEnabled, at: now)
    }

    static func supportedMinFrameDuration(
        for targetFPS: Double,
        in ranges: [(minFPS: Double, maxFPS: Double, minDuration: CMTime, maxDuration: CMTime)]
    ) -> CMTime? {
        guard targetFPS.isFinite, targetFPS > 0, targetFPS < fullFPS else { return nil }
        let rounded = targetFPS.rounded()
        let desired: CMTime
        if abs(targetFPS - rounded) < 1e-4, rounded >= 1 {
            desired = CMTime(value: 1, timescale: CMTimeScale(rounded))
        } else {
            desired = CMTime(seconds: 1.0 / targetFPS, preferredTimescale: 600)
        }
        for range in ranges {
            if targetFPS + 0.01 >= range.minFPS && targetFPS <= range.maxFPS + 0.01 {
                if CMTimeCompare(desired, range.minDuration) < 0 { return range.minDuration }
                if CMTimeCompare(desired, range.maxDuration) > 0 { return range.maxDuration }
                return desired
            }
        }
        return nil
    }

    @discardableResult
    static func applyDeviceMinFrameDuration(to device: AVCaptureDevice, targetFPS: Double) -> Bool {
        guard device.isConnected, !device.isSuspended else { return false }
        let duration: CMTime
        let appliedNative: Bool
        if !targetFPS.isFinite || targetFPS <= 0 || targetFPS >= fullFPS {
            duration = .invalid
            appliedNative = true
        } else {
            let ranges = device.activeFormat.videoSupportedFrameRateRanges.map {
                (minFPS: $0.minFrameRate, maxFPS: $0.maxFrameRate,
                 minDuration: $0.minFrameDuration, maxDuration: $0.maxFrameDuration)
            }
            if let supported = supportedMinFrameDuration(for: targetFPS, in: ranges) {
                duration = supported
                appliedNative = true
            } else {
                duration = .invalid
                appliedNative = false
            }
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeVideoMinFrameDuration = duration
            return appliedNative
        } catch {
            return false
        }
    }
}

final class CameraInbox {
    struct Frame {
        let sample: CMSampleBuffer
        let arrival: Double
        fileprivate let ticket: UInt64
        let generation: UInt64
    }

    enum OfferResult: Equatable {
        case accepted(displaced: CMTime?)
        case paced
        case inactive
    }

    private let lock = NSLock()
    private let worker = DispatchQueue(label: "camera matte", qos: .userInitiated)
    private let waitForSpace: () -> Void
    private let consume: (Frame) -> Void
    private var pacer = FrameCadencePacer()
    private var waiting: Frame?
    private var active = false
    private var running = false
    private var generation: UInt64 = 0
    private var ticket: UInt64 = 0
    private var completed: UInt64 = 0
    private var fences = [(ticket: UInt64, done: () -> Void)]()

    init(waitForSpace: @escaping () -> Void, consume: @escaping (Frame) -> Void) {
        self.waitForSpace = waitForSpace
        self.consume = consume
    }

    var targetFPS: Double { lock.withLock { pacer.targetFPS } }

    func setTargetFPS(_ fps: Double) {
        lock.withLock { pacer.setTargetFPS(fps) }
    }

    func setActive(_ active: Bool) {
        lock.withLock {
            generation &+= 1
            self.active = active
            waiting = nil
            pacer.reset()
        }
    }

    func isCurrent(_ value: UInt64) -> Bool {
        lock.withLock { active && value == generation }
    }

    // Only the waiting frame can be replaced. Neither the in-flight camera frame
    // nor its Vision mask can be detached from the other.
    @discardableResult
    func offer(_ sample: CMSampleBuffer, at arrival: Double) -> CMTime? {
        if case .accepted(let displaced) = offerPaced(sample, at: arrival) {
            return displaced
        }
        return nil
    }

    func offerPaced(_ sample: CMSampleBuffer, at arrival: Double) -> OfferResult {
        lock.lock()
        guard active else { lock.unlock(); return .inactive }
        if !pacer.shouldAccept(pts: sample.presentationTimeStamp.seconds) {
            lock.unlock()
            return .paced
        }
        let displaced = waiting?.sample.presentationTimeStamp
        ticket &+= 1
        waiting = Frame(sample: sample, arrival: arrival, ticket: ticket, generation: generation)
        let wake = !running
        running = true
        lock.unlock()
        if wake { worker.async { self.drain() } }
        return .accepted(displaced: displaced)
    }

    // A recorder stops at the last offer it observed. Later camera frames may
    // keep arriving, so a dispatch barrier behind the drain loop could starve.
    func afterPending(_ done: @escaping () -> Void) {
        let immediate = lock.withLock {
            if completed >= ticket { return true }
            fences.append((ticket, done))
            return false
        }
        if immediate { done() }
    }

    func flush() {
        let sealed = DispatchSemaphore(value: 0)
        afterPending { sealed.signal() }
        sealed.wait()
    }

    /// Run cleanup on the matte worker queue once drained and only while capture stays inactive.
    func performWhenInactive(_ work: @escaping () -> Void) {
        worker.async {
            let inactive = self.lock.withLock { !self.active && self.waiting == nil }
            if inactive { work() }
        }
    }

    private func complete(through id: UInt64) {
        let ready: [() -> Void] = lock.withLock {
            completed = max(completed, id)
            guard let first = fences.first, first.ticket <= completed else { return [] }
            let count = fences.prefix { $0.ticket <= completed }.count
            let actions = fences.prefix(count).map(\.done)
            fences.removeFirst(count)
            return actions
        }
        for action in ready { action() }
    }

    private func drain() {
        while true {
            let idleTicket: UInt64? = lock.withLock {
                guard waiting == nil else { return nil }
                running = false
                return ticket
            }
            if let idleTicket { complete(through: idleTicket); return }
            // Keep the slot replaceable until both Vision and composition have room.
            waitForSpace()
            autoreleasepool {
                let frame = lock.withLock {
                    defer { waiting = nil }
                    return waiting
                }
                if let frame { consume(frame); complete(through: frame.ticket) }
            }
        }
    }
}
