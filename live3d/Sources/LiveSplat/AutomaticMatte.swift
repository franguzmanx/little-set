// Times are monotonic seconds. State belongs to the serial Vision worker.
struct AutomaticMatte {
    enum Preference: String {
        case auto, accurate, balanced
        init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .auto }
    }

    struct Evidence {
        let median, span: Double
        let count: Int
    }
    private(set) var wantsBalanced = false
    private(set) var evidence: Evidence?
    private var window: [(time: Double, ratio: Double)] = []
    private var windowStart: Double?
    private var slowWindows = 0
    private var evidenceStart = 0.0
    private var services: [Double] = []
    private var probeAt = Double.infinity
    private var probeInterval = 30.0
    private var lastPowerMode: Bool?

    private static func median(_ values: [Double]) -> Double {
        let ordered = values.sorted()
        return (ordered[(ordered.count - 1) / 2] + ordered[ordered.count / 2]) / 2
    }
    mutating func record(service: Double, period: Double, now: Double) {
        guard service.isFinite, service > 0, period.isFinite, period > 0 else { return }
        window.append((service, service / period))
        guard let start = windowStart else { windowStart = now; return }
        guard now - start >= 1 else { return }
        windowStart = now
        defer { window.removeAll(keepingCapacity: true) }
        let continuous = now - start < 2 && window.count >= 3
        let ratio = Self.median(window.map(\.ratio))
        if wantsBalanced {
            if !continuous || ratio >= 0.9 {
                probeAt = max(probeAt, now + 2)
                services.removeAll(keepingCapacity: true)
            }
            return
        }
        guard continuous && ratio > 1.24 else {
            slowWindows = 0
            services.removeAll(keepingCapacity: true)
            return
        }
        if slowWindows == 0 { evidenceStart = start }
        slowWindows += 1
        services.append(contentsOf: window.map(\.time))
        if slowWindows == 3 {
            evidence = Evidence(median: Self.median(services), span: now - evidenceStart, count: services.count)
            wantsBalanced = true
            services.removeAll(keepingCapacity: true)
            probeInterval = 30
            probeAt = now + probeInterval
        }
    }

    mutating func powerMode(_ lowPower: Bool, now: Double) {
        if let previous = lastPowerMode, previous != lowPower, wantsBalanced {
            probeAt = now + 2
            services.removeAll(keepingCapacity: true)
            probeInterval = 30
        }
        lastPowerMode = lowPower
    }

    func probeDue(at now: Double) -> Bool { wantsBalanced && now >= probeAt }

    // Never publish a probe mask. Recover after three accurate calls within budget over four seconds.
    mutating func probed(service: Double?, period: Double, now: Double, cold: Bool) -> Bool {
        if cold, let service, service > period * 1.12 {
            probeAt = now + 2  // Confirm a slow first result after model initialization.
            return true
        }
        if let service, service.isFinite, service > 0, period > 0, service <= period * 1.12 {
            if services.isEmpty { evidenceStart = now }
            services.append(service)
            if services.count == 3 {
                let result = Evidence(median: Self.median(services), span: now - evidenceStart, count: services.count)
                self = AutomaticMatte()
                evidence = result
                return false
            }
            probeAt = now + 2
            return true
        }
        services.removeAll(keepingCapacity: true)
        probeAt = now + probeInterval
        probeInterval = min(120, probeInterval * 2)
        return false
    }
}
