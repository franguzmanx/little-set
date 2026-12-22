import Foundation

/// Admit camera-derived room measurements only after exposure and the person
/// mask agree over a continuous interval of capture time.
struct CameraToneOpening {
    private(set) var settled = false
    private(set) var validFrame = false
    private(set) var steadyPair = false
    private(set) var admitsBackgroundGrain = false
    var admitsStartupPair: Bool {
        steadyPair && (reason == "stable" || reason == "mask" || reason == "motion")
    }
    // A moving hand changes the silhouette even when the background, gain
    // and white balance are steady. Cheeks have their own matte and stability checks.
    var admitsCheeks: Bool {
        validFrame || (settled && !resuming && steadyPair && reason == "mask")
    }
    private(set) var gain: Double?
    private(set) var cameraCCT: Double?
    private(set) var hasHardwareCCT = false
    private(set) var awbGainRatio: SIMD3<Double>?
    private(set) var reason = "opening"
    private var lastTime: Double?
    private var since = 0.0
    private var count = 0
    private var aeExcursionCount = 0
    private var mask: [UInt8] = []
    private var levels: [Double] = []
    private var backgroundGrainLevels: [Double]?
    private var metered = false
    private var previous: CaptureLuma.Sample?
    private(set) var brightBackground = false
    private(set) var lateralOpening = false
    private var resuming = false

    // This only corroborates a repeated rim vote. The location of a bright
    // patch can be measured before white balance settles, unlike its colour.
    func brightOpening(onRight: Bool) -> Bool {
        guard reason != "AE", reason != "motion", reason != "person" else { return false }
        return previous?.brightOpening(onRight: onRight) == true
    }

    /// The app stopped the camera itself (its window went out of view). What was
    /// settled stays in use; new measurements wait until the camera is steady again.
    mutating func suspend() {
        let hadCCT = hasHardwareCCT
        guard settled else { self = Self(); return }
        self = Self()
        settled = true; resuming = true; hasHardwareCCT = hadCCT; reason = "resuming"
    }

    mutating func observe(_ sample: CaptureLuma.Sample?, metadata: [String: Double], at time: Double) {
        guard time.isFinite else { self = Self(); return }
        if let lastTime {
            let dt = time - lastTime
            if dt <= 0 || dt > (settled ? 2.5 : 0.75) {
                let held = resuming, hadCCT = hasHardwareCCT
                self = Self()
                if held { settled = true; resuming = true; hasHardwareCCT = hadCCT }
            } else if settled && dt > 0.75 {
                // Brief capture hiccup (0.75–2.5 s) pauses admission without wiping
                // room orientation, grain, or exposure.
                count = 0
                since = time
                backgroundGrainLevels = nil
            }
        }
        lastTime = time
        let ratio: Double?
        if let mean = metadata["AEAverage"], let target = metadata["AETarget"], target > 0 {
            ratio = mean / target
        } else { ratio = nil }
        // A hardware restart can occur between frames without a session callback.
        // Distinguish a true dark/2-stop hardware restart from a brief 1-stop lamp
        // switch by requiring either severe AE collapse (< 0.25x or > 4x) or 4
        // consecutive out-of-range frames before resetting a settled session.
        if settled, !resuming, let ratio, ratio < 0.5 || ratio > 2 {
            aeExcursionCount += 1
            if ratio < 0.25 || ratio > 4 || aeExcursionCount >= 4 {
                self = Self(); lastTime = time
            }
        } else {
            aeExcursionCount = 0
        }
        validFrame = false
        steadyPair = false
        admitsBackgroundGrain = false
        let precedingBackgroundLevels = backgroundGrainLevels
        backgroundGrainLevels = nil
        let preceding = previous
        previous = sample
        brightBackground = false
        lateralOpening = false
        gain = (metadata["AGC"] ?? metadata["iso"]).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let awbStable = metadata["AWBStable"].map { $0 != 0 } ?? true
        cameraCCT = awbStable ? metadata["CCT"].flatMap { (1800...20000).contains($0) ? $0 : nil } : nil
        if cameraCCT != nil { hasHardwareCCT = true }
        if awbStable,
           let r = metadata["AWBRGain"], let g = metadata["AWBGGain"], let b = metadata["AWBBGain"],
           let cr = metadata["AWBComputedRGain"], let cg = metadata["AWBComputedGGain"], let cb = metadata["AWBComputedBGain"],
           r > 0, g > 0, b > 0, cr > 0, cg > 0, cb > 0 {
            awbGainRatio = SIMD3((r / g) / (cr / cg), 1, (b / g) / (cb / cg))
        } else {
            awbGainRatio = nil
        }
        guard awbStable else { count = 0; reason = "AWB"; return }
        guard let sample, sample.codes.count == sample.matte.count else { count = 0; reason = "person"; return }
        guard ratio.map({ $0 > 0 && abs(log2($0)) <= 0.25 }) ?? true else { count = 0; reason = "AE"; return }
        // Background quantiles also catch an unlabelled exposure ramp. Require
        // resolved signal; a stream of identical black frames cannot qualify.
        let background = sample.codes.indices.compactMap { sample.matte[$0] <= 5 ? sample.codes[$0] : nil }.sorted()
        guard background.count >= 32, background[3 * background.count / 4] > 5 else { count = 0; reason = "dark-or-covered"; return }
        // The room is observable before somebody sits down. A bright opening
        // must extend into a well-lit area, even when the lid is in shadow.
        if sample.knownTransfer && background[3 * background.count / 4] >= 160 {
            lateralOpening = sample.brightOpening(onRight: false) != sample.brightOpening(onRight: true)
        }
        var current = [Double(background[background.count / 2]), Double(background[3 * background.count / 4])]
        if let gain { current.append(gain) }
        func sameLevels(as reference: [Double]) -> Bool {
            current.count == reference.count && zip(current, reference).allSatisfy {
                abs(log2(max(1e-6, $0.0) / max(1e-6, $0.1))) <= 1.0 / 8
            }
        }
        // Percentiles alone cannot distinguish a stationary wall from a pan
        // across a wall of the same brightness. Compare corresponding clear rays.
        func backgroundMoved() -> Bool {
            var changed = 0, clear = 0
            if let preceding, preceding.codes.count == sample.codes.count {
                for i in sample.codes.indices where max(sample.matte[i], preceding.matte[i]) <= 5 {
                    let old = Int(preceding.codes[i])
                    if abs(Int(sample.codes[i]) - old) > max(4, old / 16) { changed += 1 }
                    clear += 1
                }
            }
            return clear < 32 || changed * 3 > clear
        }
        guard sample.matte.filter({ $0 >= 250 }).count >= 24 else {
            // An empty scene can supply grain without admitting exposure or colour fits.
            if let precedingBackgroundLevels, sameLevels(as: precedingBackgroundLevels), !backgroundMoved() {
                admitsBackgroundGrain = true
                backgroundGrainLevels = precedingBackgroundLevels
            } else {
                backgroundGrainLevels = current
            }
            count = 0
            reason = "person"
            return
        }
        let steadyLevels = sameLevels(as: levels)
        let steadyMask = Self.sameSilhouette(mask, sample.matte)
        let motion = backgroundMoved()
        steadyPair = steadyLevels && !motion
        // The first frame has no predecessor. Let a broad bright background
        // corroborate the ambient sensor before the initial room is chosen.
        let firstSample = preceding == nil && !settled
        brightBackground = (firstSample || steadyPair) && sample.knownTransfer
            && background[background.count / 2] >= 160
        if !firstSample && !steadyPair { lateralOpening = false }
        if count == 0 || metered != (ratio != nil) || !steadyLevels || !steadyMask || motion {
            reason = motion ? "motion" : !steadyMask ? "mask" : "exposure"
            count = 0
            since = time
            levels = current
            mask = sample.matte
            metered = ratio != nil
        }
        count += 1
        validFrame = count >= 8 && time - since >= 1
        if validFrame { settled = true; resuming = false; reason = "stable" }
    }

    // The meter has only 32 columns. A one-cell silhouette edge can change
    // label when a person moves a few pixels even though segmentation is stable.
    private static func sameSilhouette(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        func adjacent(_ mask: [UInt8], _ i: Int) -> Bool {
            (i % 32 > 0 && mask[i-1] >= 128) || (i % 32 < 31 && i+1 < mask.count && mask[i+1] >= 128)
                || (i >= 32 && mask[i-32] >= 128) || (i+32 < mask.count && mask[i+32] >= 128)
        }
        var first = 0, second = 0, unsupported = 0
        for i in a.indices {
            let x = a[i] >= 128, y = b[i] >= 128
            if x { first += 1 }
            if y { second += 1 }
            if x && !y && !adjacent(b,i) || y && !x && !adjacent(a,i) { unsupported += 1 }
        }
        return first > 0 && abs(first-second)*6 <= max(first,second) && unsupported*10 <= first+second
    }
}
