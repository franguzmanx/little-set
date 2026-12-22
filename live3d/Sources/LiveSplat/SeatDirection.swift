import Foundation
import simd

/// A positive x points towards the set camera's right. A sun stores a direction;
/// a panel or practical stores a position relative to the seat.
struct SeatSource {
    let direction: CGPoint
    var x: Double { direction.x }
    let kind: String

    static func read(_ entry: Any?, head: SIMD3<Double>?) -> Self? {
        let lights = entry as? [[String: Any]] ?? (entry as? [String: Any]).map { [$0] } ?? []
        guard let kind = lights.first?["type"] as? String else { return nil }
        var direction = SIMD3<Double>.zero
        for light in lights {
            guard light["type"] as? String == kind, let p = light["pos"] as? [Double], p.count == 3 else { return nil }
            var v = SIMD3(p[0], p[1], p[2])
            if kind != "sun" {
                guard let head else { return nil }
                v -= head
            }
            guard simd_length(v) > 0 else { return nil }
            direction += simd_normalize(v)
        }
        return Self(direction: CGPoint(x: direction.x / Double(lights.count), y: direction.y / Double(lights.count)), kind: kind)
    }
}

/// Only time between usable cheek observations counts. Before the first key,
/// a brief head turn pauses evidence for that side. Once established, changing
/// sides requires ten uninterrupted seconds. A missing face cannot move the key.
struct FaceDirection {
    private(set) var accepted: Double?
    private var lastValid: Double?
    private var continuous = false
    private var observedSeconds = 0.0
    private var zone = 0

    mutating func reflect() {
        accepted = accepted.map { -$0 }
        zone = -zone
    }

    private func zone(of value: Double) -> Int {
        abs(value) <= StateRule.softSide ? 0 : (value > 0 ? 1 : -1)
    }

    mutating func observe(_ sample: Double?, at time: Double, maximumGap: Double = 1,
                          stableOpening: Bool = false) {
        guard let sample, sample.isFinite else {
            continuous = false
            if accepted != nil { observedSeconds = 0 }
            return
        }
        let side = min(1, max(-1, sample)), next = zone(of: side)
        let gap = time - (lastValid ?? -.infinity)
        if next != zone || gap < 0 || gap > (accepted == nil ? StateRule.holdSeconds : maximumGap) {
            observedSeconds = 0
        } else if continuous && gap <= maximumGap {
            observedSeconds += gap
        }
        lastValid = time
        continuous = true
        zone = next
        let dropToSoft = next == 0 && (accepted == nil || zone(of: accepted!) == 0 || observedSeconds >= 2.0)
        // Five agreeing cheek pairs already establish the initial key. A later
        // change of side still needs the full uninterrupted hold.
        let firstKey = accepted == nil && stableOpening && abs(side) >= StateRule.hardSide
        if firstKey || dropToSoft || accepted.map({ zone(of: $0) == next }) == true || observedSeconds >= StateRule.holdSeconds {
            if let accepted, zone(of: accepted) == next {
                // Express the deadband in stops of cheek contrast. A change
                // in camera pose below metering precision keeps the room fixed.
                func stops(_ x: Double) -> Double { log2(max(1e-6,1+x)/max(1e-6,1-x)) }
                if abs(stops(accepted) - stops(side)) < 1.0/6 { return }
            }
            accepted = side
        }
    }
}

extension StateMix {
    /// Shift equal amounts of rendered seat luminance between passes. Prefer the
    /// widest angular separation and stop at the authored range of each source.
    func fitDirection(_ recipe: Recipe, side: Double, altitude: Double, blend: Double = 1,
                      lux: Double? = nil, daylight: Double = 1, mean: [CGFloat], col: [[CGFloat]]) -> Recipe {
        let camera = PersonLight.gain(mired: recipe.cam)
        var unit = [Double](repeating: 0, count: mean.count)
        var power = unit, ceiling = unit, x = unit
        var panels = [Int](), practicals = [Int](), suns = [Int](), sources = [Int]()
        let strength = min(1, abs(side))
        let direction = side > 0 ? "hard sun right" : "hard sun left"
        let dimMode = daylight < 0.5 || (altitude <= 0 && states.keys.contains { StateRule.dimRecipes.contains($0) })
        let authored = altitude > 0 && !dimMode ? states[direction] : nil
        // Fade lateral diffuse redistribution in smoothly between 1.5:1 and 2:1.
        // Sunbeam suppression runs unconditionally so flat light never blasts a hard sun.
        let lateralBlend = blend * StateRule.ramp(abs(side), StateRule.softSide, StateRule.hardSide)
        var result = recipe
        func seatUnit(_ fixture: Fixture, mired: Double) -> Double {
            let i = fixture.at, tint = fixture.plateGain(mired: mired)
            let rgb = (0..<3).map { Double(mean[i] * col[i][$0] * tint[$0] / camera[$0]) }
            return simd_dot(SIMD3(rgb[0], rgb[1], rgb[2]), SIMD3(0.2126, 0.7152, 0.0722))
        }
        func isDaylightOnlyInDim(_ fixture: Fixture) -> Bool {
            guard dimMode, fixture.source?.kind != "point" else { return false }
            let dimMax = states.filter { StateRule.dimRecipes.contains($0.key) }
                .map { $0.value.level[fixture.at] }.max() ?? 0
            let dayMax = states.filter { !StateRule.dimRecipes.contains($0.key) }
                .map { $0.value.level[fixture.at] }.max() ?? 0
            return recipe.level[fixture.at] <= 0.001 || (dayMax > 0.1 && dimMax < 0.25 * dayMax)
        }
        for fixture in fixtures {
            let i = fixture.at
            unit[i] = seatUnit(fixture, mired: recipe.mired[i])
            power[i] = unit[i] * Double(recipe.level[i])
            guard unit[i] > 0, let source = fixture.source,
                  !(lampOff && (fixture.name == "lamp" || source.kind == "point")) else { continue }
            if let authored, lateralBlend > 0, authored.level[i] > 0 {
                result.mired[i] += lateralBlend * strength * (authored.mired[i] - recipe.mired[i])
                unit[i] = seatUnit(fixture, mired: result.mired[i])
            }
            x[i] = source.x
            sources.append(i)
            if source.kind == "sun" || fixture.sun {
                suns.append(i)
            } else {
                if source.kind == "point" { practicals.append(i) } else { panels.append(i) }
                if isDaylightOnlyInDim(fixture) {
                    // Never turn daylight window/sky passes on during night or evening.
                    ceiling[i] = power[i]
                } else {
                    // An EXR is a measured unit pass even if every recipe switches it off.
                    let maxLevel = max(1, fixture.level, states.values.map { $0.level[i] }.max() ?? 0)
                    ceiling[i] = Double(maxLevel) * unit[i]
                }
            }
        }
        // In dim/night recipes allow practical lamps to steer the seat; in daylight
        // prefer diffuse panels and only fall back to a practical on an uncovered side.
        let activePanels = panels.filter { ceiling[$0] > power[$0] + 1e-9 || power[$0] > 0 }
        let receivers = dimMode
            ? (practicals + activePanels.filter { ceiling[$0] > power[$0] + 1e-9 })
            : (panels + practicals.filter { i in !panels.contains { x[$0] * x[i] > 0 } })
        let fillCandidates = receivers.filter { recipe.level[$0] > 0.001 }
        let fillPool = fillCandidates.isEmpty ? receivers : fillCandidates
        guard let fill = fillPool.min(by: { abs(x[$0]) < abs(x[$1]) }),
              sources.contains(where: { x[$0] != x[fill] }) else { return recipe }

        // A hard shadow needs both a raised sun and a matching cheek contrast (or
        // direct-sun ambient lux). Shift rejected sun power into active diffuse panels
        // up to each panel's authored ceiling, spilling any remainder into fill.
        let directFromLux = lux.map { StateRule.ramp($0, StateRule.sunLux, StateRule.sunLuxFull) } ?? 0
        for i in suns where power[i] > 0 {
            let aligned = side * (x[i] < 0 ? -1 : 1)
            let keep = altitude > 0 && !dimMode
                ? max(directFromLux, StateRule.ramp(aligned, StateRule.softSide, StateRule.hardSideFull))
                : 0
            var rejected = power[i] * (1 - keep)
            power[i] *= keep
            if rejected > 0 {
                let diffuseTargets = panels.filter { recipe.level[$0] > 0.001 && ceiling[$0] > power[$0] }
                    .sorted { abs(x[$0]) > abs(x[$1]) }
                let totalHeadroom = diffuseTargets.reduce(0.0) { $0 + max(0, ceiling[$1] - power[$1]) }
                if totalHeadroom > 0 {
                    let take = min(rejected, totalHeadroom)
                    for j in diffuseTargets {
                        let room = max(0, ceiling[j] - power[j])
                        power[j] += take * (room / totalHeadroom)
                    }
                    rejected -= take
                }
                if rejected > 0 { power[fill] += rejected }
            }
        }
        let sunAdjusted = power
        guard lateralBlend > 0 else {
            for i in sources { result.level[i] = CGFloat(sunAdjusted[i] / unit[i]) }
            return result
        }
        // Balance the seat first. A cheek asymmetry of s then calls for |s|
        // of the available key over this balanced fill. Even a poorly coupled
        // side plate stays inside its authored range instead of being amplified.
        func shift(_ power: inout [Double], sign: Double, moment: Double) {
            var remaining = moment
            let donors = sources.sorted { sign * x[$0] < sign * x[$1] }
            for to in receivers.sorted(by: { sign * x[$0] > sign * x[$1] }) {
                for from in donors {
                    let span = sign * (x[to] - x[from])
                    guard span > 0, power[from] > 0, power[to] < ceiling[to], remaining > 0 else { continue }
                    let moved = min(power[from], ceiling[to] - power[to], remaining / span)
                    power[from] -= moved
                    power[to] += moved
                    remaining -= moved * span
                }
            }
        }
        let moment = sources.reduce(0.0) { $0 + power[$1] * x[$1] }
        shift(&power, sign: moment > 0 ? -1 : 1, moment: abs(moment))
        var key = power
        // A directional portrait recipe encodes which fixtures make a credible key.
        // Transfer the available seat power to those passes in their authored proportions.
        // Fill the remainder from the balanced base. Never amplify a weak pass above
        // the level the lighting author used to create this look.
        if let authored {
            var desired = power
            for i in sources { desired[i] = Double(authored.level[i]) * unit[i] }
            // Keep the sun share monotonic with facial contrast even inside a directional portrait recipe.
            for i in suns where desired[i] > 0 {
                let aligned = side * (x[i] < 0 ? -1 : 1)
                let keep = max(directFromLux, StateRule.ramp(aligned, StateRule.softSide, StateRule.hardSideFull))
                desired[i] *= keep
            }
            let total = sources.reduce(0) { $0 + power[$1] }
            let keyPower = sources.reduce(0) { $0 + desired[$1] }
            if keyPower > 0 {
                let scale = min(1, total / keyPower)
                let remainder = max(0, total - keyPower * scale)
                for i in sources { key[i] = desired[i] * scale }
                key[fill] += remainder
            }
        } else {
            shift(&key, sign: side > 0 ? 1 : -1, moment: .infinity)
            // A daylight recipe may encode the key as a sun plate, even without a
            // named directional state. Borrow from fill only when its direction agrees.
            if altitude > 0 && !dimMode,
               let sun = suns.filter({ x[$0] * side > 0 }).max(by: { abs(x[$0]) < abs(x[$1]) }) {
                let maxLevel = states.values.map { $0.level[sun] }.max() ?? 0
                let share = max(directFromLux, StateRule.ramp(abs(side), StateRule.softSide, StateRule.hardSideFull))
                var needed = max(0, Double(maxLevel) * unit[sun] * share - key[sun])
                for donor in panels.sorted(by: { abs(x[$0]) < abs(x[$1]) }) where needed > 0 {
                    let moved = min(needed, key[donor])
                    key[donor] -= moved
                    key[sun] += moved
                    needed -= moved
                }
            }
        }
        for i in sources {
            let mixed = power[i] + strength * (key[i] - power[i])
            result.level[i] = CGFloat((sunAdjusted[i] + lateralBlend * (mixed - sunAdjusted[i])) / unit[i])
        }
        return result
    }
}
