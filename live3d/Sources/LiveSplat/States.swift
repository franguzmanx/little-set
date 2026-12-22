// Light states (set.json "fixtures" and "states"). A set with fixtures is a list of passes, each with a live level and a live colour
// temperature. A state is one level and one kelvin per pass, and the white balance of the set's camera. The app holds a current mix and
// eases it towards a target mix. The clock and ambient sensor choose the period. Sustained cheek contrast steers the available passes.
//
// Switches (pattern of CAM_*, PERSON_LIGHT, DAY_KELVIN). Sets without "fixtures" never reach this file.
//   SET_STATES=0     the set is loaded the old way (four lights, suns, clock schedule): the picture as it was          (launch only)
//   STATE=<name>     hold one state (bench). Spaces, - and _ are the same: STATE=golden_hour
//   STATE_PERSON=0   the measures on the person are not used: the sun's height alone chooses (day, blue hour, night)
//   STATE_BLEND=0    no blend between two neighbouring states: the nearest one alone
//   STATE_SEAT=1     (off by default) the set is exposed until its seat is as bright as in the day state, in every state.
//                    Default: every state at the exposure of its recipe, as on the approved sheet (places/view/it8/proof-states.jpg).
//   Bench numbers (SYNTH_STEPS): STATE_N=3 the third state by name (0 = choose again) · STATE_LUX, STATE_K, STATE_SIDE,
//   STATE_ALT stand in for the measure of that name.
//
// Colour: one function for every kelvin in the app, PersonLight.gain(mired:) (black body, brightness 1, 1 at 6504 K). In a set with
// fixtures the measured white of the picture (DAY_KELVIN) is NOT laid over the passes as well: each pass already has its kelvin.
// blender/light_states.py uses the CIE daylight curve above 4000 K; the black body differs from it by 3.8 % in one channel at most
// (computed for every kelvin the recipes use, 2026-11-23).
import CoreImage
import QuartzCore
import simd

/// What is measured, and the clock. nil = this Mac cannot measure it now (no light sensor, SENSORS=0, STATE_PERSON=0).
struct LightSeen {
    var lux: Double?            // the Mac's light sensor: how bright the real room is
    var roomK: Double?          // the same sensor: the colour of the room's light BEFORE the camera's white balance
    var side: Double            // lit side against shadow side of the person, (R - L) / (R + L), + = from the set's right
    
    var sunAlt: Double          // degrees over the horizon, from date, clock and the time zone's place
    var observedDaylight = false
    var daylight: Double { observedDaylight ? 1 : RoomRealism.daylight(sunAlt) }
}

/// The rule, as one table. Every threshold has a name and a source. `ramp` goes from 0 at the first number to 1 at the second.
enum StateRule {
    // ---- one-sidedness. Lit side : shadow side = (1 + s) / (1 - s).
    /// A 1.5 : 1 cheek ratio. At or below this contrast the fixtures keep their authored mix.
    static let softSide = Double(Float(0.20)) // Match the precision of a measured cheek contrast.
    /// 2 : 1 and 4 : 1. Portrait practice: 2 : 1 is still even light, 3 : 1 is the usual modelled portrait, from 4 : 1 one side is in shadow.
    static let hardSide = 0.33, hardSideFull = 0.60

    // ---- colour of the room's light (light sensor)
    /// Sun and sky together are about 5000 K with the sun 30 degrees up and 4300 K at 20 (the table in blender/light_states.py).
    static let warmK = 5000.0, warmKFull = 4300.0
    /// Household warm white is 2700 to 3000 K. Daylight is never under 4000 K unless the sun is low, and that case is taken first.
    static let bulbK = 4000.0
    // ---- level (light sensor)
    /// main.swift (luxDay) already treats 300 lux as daylight: the owner's face stood in 600 lux while the old clock said dusk (2026-11-22).
    static let dimLux = 100.0, dayLux = 300.0
    /// Direct sun on the Mac. The owner's room in soft daylight with windows behind him: 1140 lux (measured). Sun through glass is 20 000 and
    /// more. Not verified at a camera. It misses sun that comes from the side or from behind the Mac: the sensor looks at the person.
    static let sunLux = 3000.0, sunLuxFull = 10000.0
    // ---- the sun's height (date, clock, place of the time zone): what is OUTSIDE the window. The person cannot show it.
    /// Golden hour: the sun under 6 degrees, gone by 12 (3500 K at 10 degrees in the same table).
    static let lowSun = 6.0, lowSunGone = 12.0
    /// A high sun for "clear midday".
    static let highSun = 20.0, highSunFull = 35.0
    /// Sunrise and sunset: the blend runs over two degrees (about ten minutes). Night begins at the end of civil twilight, -6 degrees.
    static let horizon = (-1.0, 1.0), nightFall = (-7.0, -5.0)
    /// The time-zone city can miss local solar time by one hour. In one hour the hour angle
    /// moves 360° / 24; altitude can change by at most that angle, at any latitude.
    static let clockMargin = 360.0 / 24.0
    // ---- hysteresis
    /// A blend moves only when a share changed by more than this; a new state must persist for ten seconds; the sun changes owner only when the other state holds 0.6.
    static let deadBand = 0.30, holdSeconds = 10.0, sunTakeover = 0.6, leastShare = 0.10

    static func ramp(_ v: Double, _ a: Double, _ b: Double) -> Double { min(max((v - a) / (b - a), 0), 1) }
    static func mired(_ k: Double) -> Double { 1e6 / k }

    // Indoor illumination can dominate in daylight too. Leave the exterior
    // fixtures on their authored schedule while adapting the light at the seat.
    static let dimRecipes = ["evening", "night", "blue hour"]

    static func interiorShare(_ state: String, kelvin: Double?) -> Double {
        if dimRecipes.contains(state) { return 1 }
        return kelvin.map { ramp(mired($0),mired(warmK),mired(bulbK)) } ?? 0
    }

    // The lid can be shaded even when the camera sees a sunlit window.
    // Require a matching rim and opening, or corroborate bright, diffuse
    // ambient light with a broad, bright background in the camera itself.
    static func observedDaylight(_ seen: LightSeen, window: Bool, brightRoom: Bool,
                                 lateralOpening: Bool = false) -> Bool {
        guard let kelvin = seen.roomK, (bulbK...7200).contains(kelvin) else { return false }
        if window { return true }
        // With an opening on one side a shaded lid is a poor illuminance
        // reference. Require wider camera support for cool monitor-like light.
        if lateralOpening, (seen.lux ?? 0) > 0, kelvin >= warmKFull, kelvin <= 6200 || brightRoom {
            return true
        }
        return brightRoom && (seen.lux ?? 0) >= dayLux && kelvin >= warmKFull
    }

    /// Preserve the authored lighting period when a set provides fewer recipes than the clock distinguishes.
    static func recipe(for state: String, available: [String]) -> String {
        if available.contains(state) { return state }
        if dimRecipes.contains(state),
           let dim = dimRecipes.first(where: available.contains) { return dim }
        return ["day", "overcast"].first(where: available.contains)
            ?? available.first { !dimRecipes.contains($0) } ?? available[0]
    }

    static func shares(_ s: LightSeen, available: [String]) -> [String: Double] {
        let twilight = ramp(s.sunAlt, nightFall.0, nightFall.1)
        var up = ramp(s.sunAlt, horizon.0, horizon.1)
        var daylight = 1.0, golden = 0.0, clear = 0.0
        if let lux = s.lux {
            let lit = ramp(lux, dimLux, dayLux)
            let highSunWeight = s.observedDaylight ? 1 : ramp(s.sunAlt, highSun, highSunFull)
            clear = ramp(lux, sunLux, sunLuxFull) * highSunWeight
            if let kelvin = s.roomK {
                let white = mired(kelvin)
                let warm = ramp(white, mired(warmK), mired(warmKFull))
                if abs(s.sunAlt) < clockMargin {
                    // Below the horizon, a cool computer monitor alone should not
                    // fabricate daylight; require daylight-band CCT (<= 6200 K) or bright lux.
                    let plausibleDaylight = s.sunAlt >= horizon.0 || kelvin <= 6200 || lux >= 1000
                    up = max(up, plausibleDaylight ? (1 - warm) : 0)
                }
                // High sun with warm tungsten/LED room light (< 5000 K) is indoor
                // lighting, not direct sun; roll daylight down toward overcast.
                let indoorWarm = s.observedDaylight || s.sunAlt >= lowSunGone ? warm : 0
                daylight = lit * ramp(white, mired(6500), mired(5500)) * (1 - indoorWarm)
                golden = available.contains("golden hour") ? (1 - ramp(s.sunAlt, lowSun, lowSunGone)) * warm * lit : 0
            } else {
                daylight = lit
            }
            // Dim indoor light can't locate sunset. Crossfade over the low-sun
            // interval instead of switching the entire room at a fixed altitude.
            let dimDay = ramp(s.sunAlt, 0, lowSun)
            up = lit * up + (1 - lit) * dimDay
        }

        if s.observedDaylight {
            up = 1
            golden = 0
        }
        var result: [String: Double] = [:]
        func add(_ name: String, _ share: Double) {
            guard share > 0 else { return }
            result[recipe(for: name, available: available), default: 0] += share
        }
        add("night", (1 - up) * (1 - twilight))
        add("blue hour", (1 - up) * twilight)
        add("golden hour", up * golden)
        let day = up * (1 - golden)
        add("clear midday", day * clear)
        add("day", day * (1 - clear) * daylight)
        add("overcast", day * (1 - clear) * (1 - daylight))
        return result
    }
}

// Two cascaded low-pass filters integrated over the actual capture interval.
// The first frame starts gently and the second stage keeps its momentum when
// a new light reading arrives. A stalled camera cannot skip the whole fade.
struct LightFade {
    let decay: Double
    let travel: Double

    init(seconds: Double, windowLight: Bool = false) {
        // A confirmed window already has a side and a visible source. Settle
        // that change in about one second, keeping the same two-stage easing.
        let t = min(0.1, max(0, seconds)) / (windowLight ? 0.24 : 0.65)
        decay = exp(-t)
        travel = t * decay
    }

    func advance<T: BinaryFloatingPoint>(_ current: T, toward target: T, midpoint: inout T) -> T {
        let start = min(max(current, target), max(min(current, target), midpoint))
        midpoint = target + (start - target) * T(decay)
        return target + (current - target) * T(decay) + (start - target) * T(travel)
    }
}

final class StateMix {
    var recipeFileWatch: DispatchSourceFileSystemObject?
    var recipeDirectoryWatch: DispatchSourceFileSystemObject?
    private static func env(_ n: String) -> String? { ProcessInfo.processInfo.environment[n] }
    private static let replayCeilingLamp = ProcessInfo.processInfo.arguments.contains("--headless")
        && env("LS_TEST_SERIE23_CEILING_LAMP") == "1"
    struct Fixture {
        let name: String, at: Int, level: CGFloat, mired: Double, baked: Double?, sun: Bool, lit: Bool
        var source: SeatSource? = nil

        /// The EXR already carries the baked source colour. Apply only the change to the requested source.
        func plateGain(mired: Double) -> [CGFloat] {
            let target = PersonLight.gain(mired: mired)
            guard let baked else { return target }
            let source = PersonLight.gain(mired: 1e6 / baked)
            return zip(target, source).map { $0 / $1 }
        }
        func tints(mired: Double, cameraGain: [CGFloat]) -> (person: [CGFloat], room: [CGFloat]) {
            let person = plateGain(mired: mired)
            return (person, (0..<3).map { person[$0] / cameraGain[$0] })
        }
    }
    struct Recipe { var level: [CGFloat], mired: [Double], cam: Double }
    // Old photo packs can lose all detail behind glass at night.
    private(set) var recoverNightView = false
    private(set) var photoRoom = false
    private var legacyOvercastLamp: Int?
    private(set) var windowShade = 0.0
    private var shadeTarget = 0.0

    // The clock predicts a daylight exterior, not the strength of the key
    // at the desk. Require a measured, evenly lit face and a dim room.
    func diffuseWindowShade(_ seen: LightSeen) -> Double {
        // A hand crossing the opening can invalidate its instantaneous vote.
        // Follow the committed mix and sustained cheek direction instead.
        guard photoRoom, personOn, forced == nil,
              let side = direction.accepted, let lux = seen.lux, lux > 0,
              let overcast = applied["overcast"] else { return 0 }
        let lateral = StateRule.ramp(abs(side), StateRule.softSide, StateRule.hardSide)
        let bright = StateRule.ramp(lux, StateRule.dimLux, StateRule.dayLux)
        return overcast * (1 - lateral) * (1 - bright)
    }

    func stepWindowShade(seconds: Double) {
        guard windowShade != shadeTarget else { return }
        windowShade += (shadeTarget - windowShade) * -expm1(-min(0.1, max(0, seconds)) / 0.4)
        if abs(shadeTarget - windowShade) < 0.005 { windowShade = shadeTarget }
    }

    // The practical and its reflection are baked into the same photo plate.
    // In diffuse neutral light, ease off that plate by at most 1/6 stop and
    // keep half the warm offset relative to the room's camera white.
    func diffuseLamp(level: CGFloat, mired: Double, camera: Double, kelvin: Double) -> (CGFloat, Double) {
        let neutral = StateRule.ramp(kelvin, StateRule.warmKFull, StateRule.warmK)
        let amount = shadeTarget * neutral
        let balanced = mired - 0.5 * amount * max(0, mired - camera)
        let correction = Self.replayCeilingLamp ? amount * max(0, balanced - 1e6 / 5100) : 0
        return (level * (1 - 0.11 * amount), balanced - correction)
    }
    var segmentation: CIImage?
    var glassBoost: Double = 1
    var subjectBilateral: Double = 0

    func observeBilateral(_ level: Double, seconds: Double) {
        let clamped = min(1, max(0, level.isFinite ? level : 0))
        let blend = -expm1(-max(0, seconds) / 0.6)
        subjectBilateral += (clamped - subjectBilateral) * blend
        if abs(clamped - subjectBilateral) < 0.005 { subjectBilateral = clamped }
    }
    var fixtures: [Fixture] = [], states: [String: Recipe] = [:], names: [String] = []
    /// on: the set has fixtures (every pass has a colour). driven: it also has states (they choose the levels, not the clock).
    var on: Bool { !fixtures.isEmpty }
    var driven: Bool { on && !states.isEmpty }
    var personOn = StateMix.env("STATE_PERSON") != "0", blendOn = StateMix.env("STATE_BLEND") != "0", seatOn = StateMix.env("STATE_SEAT") == "1"
    var forced: String? = StateMix.env("STATE").map(StateMix.plain)
    static func plain(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
    // passes that only fixtures name: no stand-in plate, where they come from, their foreground, the sun without leaf shadows
    var noPerson: Set<String> = [], moreDirs: [CGPoint] = [], fg: [Int: CIImage] = [:], free: [Int: CIImage] = [:]
    // the mix now and wanted: a colour per pass (mired) and the camera's white balance. The levels are Stage.w and Stage.target.
    var mNow: [Double] = [], mWant: [Double] = [], camNow = PersonLight.neutralM, camWant = PersonLight.neutralM
    var levelMid = [CGFloat]()
    var colorMid = [Double]()
    var cameraMid = PersonLight.neutralM
    /// What each pass is multiplied by now, per channel: in the room (its colour through the set camera's white balance) and on the person.
    var room: [[CGFloat]] = [], person: [[CGFloat]] = []
    var applied: [String: Double] = [:], pending: Set<String> = [], pendingSince: Double?, sunOwner = "", started = false, dirty = true
    var lampOff = false { didSet { if oldValue != lampOff { targetRecipe = nil } } }
    // measures
    var lux: Double?, roomK: Double?
    var direction = FaceDirection()
    var confirmedSide: Double { direction.accepted ?? 0 }
    private var luxReadings = [Double]()
    var pendingDirection = ""
    var receivedLocalLight = false
    var lastDecision: Double?
    var lastProposal = [String: Double]()
    var proposalVariance = 0.0
    private var previousMeasures: LightSeen?
    private var signalVariance = SIMD3<Double>.zero

    /// Express independent sensor fluctuations in the same unit as the vote
    /// (a recipe share). Lux, mireds and facial asymmetry have different units.
    func updateSignalNoise(_ seen: LightSeen, weight: Double) -> Double {
        defer { previousMeasures = seen }
        guard let previousMeasures else { return 0 }
        let shares = StateRule.shares(seen, available: names)
        var previousLux = seen, previousWhite = seen
        previousLux.lux = previousMeasures.lux
        previousWhite.roomK = previousMeasures.roomK
        for (index, alternative) in [previousLux, previousWhite].enumerated() {
            let other = StateRule.shares(alternative, available: names)
            let excursion = Set(shares.keys).union(other.keys)
                .map { abs(shares[$0, default: 0] - other[$0, default: 0]) }.max() ?? 0
            signalVariance[index] += weight * (excursion * excursion / 2 - signalVariance[index])
        }
        return sqrt(max(0, signalVariance.sum()))
    }

    var interior = [String:Recipe]()
    var windowLight: Recipe?
    var targetRecipe: Recipe?
    var openedDirection = false
    private var filteredSide: Double?
    static let benchMeasures = ["STATE_LUX", "STATE_K", "STATE_SIDE", "STATE_ALT"]
    var nextClock = -Double.infinity
    var test: [String: Double] = [:]
    var still: Bool {
        // Hold the last applied tint through sensor jitter (0.5 mired is about
        // 12 K at 5000 K). Slow drift accumulates against that same sample.
        let tolerance = 0.5
        guard abs(camNow - camWant) < tolerance, mNow.count == mWant.count else { return false }
        return mNow.indices.allSatisfy { abs(mNow[$0] - mWant[$0]) < tolerance }
    }
    var key: String { on ? String(format: "c%.1f,s%.3f,", camNow, windowShade) + fixtures.map { String(format: "%.1f", mNow[$0.at]) }.joined(separator: " ") : "" }
    // Optical profiling needs the settled light, not all intermediate tints
    // of a fade. The visible plate still uses the full-precision key above.
    var sharpnessKey: [Double] {
        guard on else { return [] }
        return [(windowShade * 2).rounded(), (camNow / 10).rounded()]
            + fixtures.map { (mNow[$0.at] / 10).rounded() }
    }
    var text: String { applied.isEmpty ? "" : " · estado " + applied.sorted { $0.value > $1.value }.map { $0.value > 0.995 ? $0.key : String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: " + ") + (forced != nil ? " (fijo)" : "") }

    func keepCameraLight(from previous: StateMix, reflected: Bool) {
        lux = previous.lux
        luxReadings = previous.luxReadings
        roomK = previous.roomK
        direction = previous.direction
        openedDirection = previous.openedDirection
        filteredSide = previous.filteredSide
        subjectBilateral = previous.subjectBilateral
        if reflected { reflectDirection() }
    }

    func reflectDirection() {
        direction.reflect()
        filteredSide = filteredSide.map { -$0 }
        targetRecipe = nil
    }

    func clearTimers() {
        nextClock = -.infinity
        lastDecision = nil
        pendingSince = nil
    }

    func clearDirectionCache() {
        filteredSide = nil
        targetRecipe = nil
    }

    func resetCamera() {
        lux = nil
        luxReadings.removeAll()
        roomK = nil
        direction = FaceDirection()
        windowShade = 0
        shadeTarget = 0
        openedDirection = false
        interior.removeAll()
        windowLight = nil
        subjectBilateral = 0
        receivedLocalLight = false
        lastDecision = nil
        lastProposal.removeAll(); proposalVariance = 0
        previousMeasures = nil; signalVariance = .zero
        nextClock = -.infinity
        targetRecipe = nil
        filteredSide = nil
        applied.removeAll()
        pending.removeAll()
        pendingSince = nil
        sunOwner = ""
        started = false
        dirty = true
    }

    func seen(at time: Double, solarAltitude: @autoclosure () -> Double) -> LightSeen {
        if let bench = test["STATE_SIDE"] { direction.observe(bench, at: time) }
        return LightSeen(lux: personOn ? test["STATE_LUX"] ?? lux : nil,
                         roomK: personOn ? test["STATE_K"] ?? roomK : nil,
                         side: personOn ? confirmedSide : 0,
                         sunAlt: test["STATE_ALT"] ?? solarAltitude())
    }

    /// Mix the selected recipes first. A pass colour is weighted by the light it
    /// contributes. The direction fit then conserves the seat under this exact WB.
    func blendedRecipe(count: Int, shares overrideShares: [String: Double]? = nil) -> Recipe {
        let activeShares = overrideShares ?? applied
        var recipe = Recipe(level: .init(repeating: 0, count: count), mired: .init(repeating: 0, count: count), cam: 0)
        for (name, share) in activeShares {
            guard let state = interior[name] ?? states[name] else { continue }
            recipe.cam += share * state.cam
            for f in fixtures where !f.sun || name == sunOwner {
                let i = f.at, level = share * state.level[f.at]
                recipe.level[i] += level
                recipe.mired[i] += level * state.mired[i]
            }
        }
        for f in fixtures {
            let i = f.at
            // Preserve the authored renderer's precision before applying any directional correction.
            recipe.mired[i] = recipe.level[i] > 0 ? (recipe.mired[i] / recipe.level[i] * 10).rounded() / 10 : f.mired
            recipe.level[i] = (recipe.level[i] * 1000).rounded() / 1000
            if lampOff, f.name == "lamp" || f.source?.kind == "point" { recipe.level[i] = 0 }
        }
        recipe.cam = (recipe.cam * 10).rounded() / 10
        return recipe
    }

    var daylightShare: Double {
        applied.reduce(0) { $0 + (StateRule.dimRecipes.contains($1.key) ? 0 : $1.value) }
    }

    // The broad window pass can be nearly centered even with a side window.
    // Only use the sky to resolve orientation, never to increase the sun level.
    func orientationKey(mean: [CGFloat]) -> Double? {
        let key = authoredDayKey(mean: mean)
        guard photoRoom, let key, abs(key) <= StateRule.softSide,
              let window = fixtures.first(where: { $0.name == "window" })?.source?.x,
              let sky = fixtures.first(where: { $0.name == "sky" })?.source?.x,
              abs(sky) > StateRule.softSide, key * sky > 0, window * sky > 0 else { return key }
        return sky
    }

    /// The daylight photo already includes the view through the window and
    /// its cast shadows. Never add it on top of the evening lamp and sky.
    func windowExposure(rim: Int?, key: Double, kelvin: Double?, visible: (Bool) -> Bool) -> Recipe? {
        guard forced == nil, personOn,
              let recipe = states["window light"] ?? (recoverNightView ? states["day"] : nil),
              let rim, key * Double(rim) > StateRule.softSide,
              (kelvin ?? StateRule.warmK) >= StateRule.bulbK,
              visible(rim > 0) else { return nil }
        return recipe
    }

    /// Dominant horizontal side (+right / -left) of the authored daytime sun or key window.
    func authoredDayKey(mean: [CGFloat]) -> Double? {
        guard let day = states["day"] else { return nil }
        var sunMoment = 0.0, allMoment = 0.0, sunPower = 0.0, allPower = 0.0
        for f in fixtures {
            guard let x = f.source?.x else { continue }
            let p = Double(day.level[f.at] * mean[f.at])
            guard p > 0 else { continue }
            allMoment += p * x
            allPower += p
            if f.sun || f.source?.kind == "sun" {
                sunMoment += p * x
                sunPower += p
            }
        }
        if abs(sunMoment) > 1e-6 { return sunMoment / sunPower }
        return allPower > 0 ? allMoment / allPower : nil
    }

    func updateDirection(seen: LightSeen, elapsed: Double, mean: [CGFloat], col: [[CGFloat]],
                         backgroundUpperMid: Float? = nil) {
        shadeTarget = diffuseWindowShade(seen)
        if !started { windowShade = shadeTarget }
        let authored = blendedRecipe(count: mean.count)
        targetRecipe = authored
        guard forced == nil, personOn, let side = direction.accepted else {
            filteredSide = nil
            return
        }
        let weight = -expm1(-min(1, max(0, elapsed)) / StateRule.holdSeconds)
        // FaceDirection already requires sustained evidence; the fixture levels
        // ease a real change. Do not start a second confidence ramp per room.
        let previous = filteredSide ?? side
        let filtered = previous + weight * (side - previous)
        filteredSide = filtered

        // A photo pass is an entire exposure, including the skyline and
        // bounce. Moving its power into another fixture can erase the window.
        // The orientation already puts the window on the illuminated side.
        if photoRoom {
            guard states["day"] != nil, let key = orientationKey(mean: mean),
                  key * filtered > StateRule.softSide, let kelvin = seen.roomK else { return }
            let cool = StateRule.ramp(kelvin, StateRule.warmKFull, StateRule.warmK)
            let strong = StateRule.ramp(abs(filtered), StateRule.hardSide, StateRule.hardSideFull)
            guard cool * strong > 0 else { return }
            // A shaded lid can read tens of lux beside a bright window.
            // Near sunset require broad light outside the matte as well.
            // Blend whole exposures so white balance follows the new mix.
            var shares = applied
            for name in ["overcast", "blue hour"] {
                guard let fraction = applied[name] else { continue }
                var shift = fraction * cool * strong
                if name == "blue hour" {
                    guard let backgroundUpperMid else { continue }
                    shift *= StateRule.ramp(Double(backgroundUpperMid), 0.58, 0.8)
                    shift *= StateRule.ramp(seen.sunAlt, StateRule.nightFall.1, -3)
                }
                shares[name] = fraction - shift
                shares["day", default: 0] += shift
            }
            if shares != applied { targetRecipe = blendedRecipe(count: mean.count, shares: shares) }
            return
        }

        // Soft, evenly lit faces should not sit in front of harsh direct sunbeams.
        // When an authored "overcast" recipe exists, smoothly shift the "day" share
        // toward "overcast" as matching facial contrast drops below hard-sun levels,
        // unless direct sunlight is independently proven by high ambient lux.
        var base = authored
        if daylightShare > 0, let dayShare = applied["day"], dayShare > 0,
           states["overcast"] != nil {
            let directFromLux = seen.lux.map { StateRule.ramp($0, StateRule.sunLux, StateRule.sunLuxFull) } ?? 0
            let aligned = (authoredDayKey(mean: mean) ?? 0) < 0 ? -filtered : filtered
            let sunShare = max(directFromLux, StateRule.ramp(aligned, StateRule.softSide, StateRule.hardSideFull))
            if sunShare < 1 {
                var softened = applied
                let shifted = dayShare * (1 - sunShare)
                softened["day"] = dayShare - shifted
                softened["overcast", default: 0] += shifted
                base = blendedRecipe(count: mean.count, shares: softened)
            }
        }
        targetRecipe = fitDirection(base, side: filtered, altitude: seen.sunAlt,
                                    lux: seen.lux, daylight: daylightShare, mean: mean, col: col)
    }

    /// Sampled with the active camera's light input.
    func feed(lux l: Double?, kelvin k: Double?) {
        // Preserve the state selector's three-sample rejection of a single obstructed lid reading.
        if let l, l.isFinite, l >= 0 {
            if luxReadings.isEmpty { luxReadings = [l, l] }
            luxReadings.append(l)
            if luxReadings.count > 3 { luxReadings.removeFirst() }
            let median = luxReadings.sorted()[1]
            lux = lux.map { $0 + (median - $0) * 0.08 } ?? median
        } else {
            luxReadings.removeAll()
            lux = nil
        }
        if let k, k > 1000, k < 25000 { roomK = roomK.map { 1e6 / (1e6 / $0 + (1e6 / k - 1e6 / $0) * 0.08) } ?? k } else { roomK = nil }
    }
    /// The neutral stand-in sees the same fixture mix as a person at the seat.
    /// Its chromaticity is available at load and on recipe edits.
    func seatLight(_ recipe: Recipe, mean: [CGFloat], col: [[CGFloat]]) -> (Double, Double?) {
        var rgb = SIMD3<Double>.zero
        for fixture in fixtures {
            let i = fixture.at
            let level = Double(recipe.level[i] * mean[i])
            let tint = fixture.plateGain(mired: recipe.mired[i])
            for channel in 0..<3 {
                rgb[channel] += level * Double(tint[channel] * col[i][channel])
            }
        }
        let power = simd_dot(rgb, SIMD3(0.2126, 0.7152, 0.0722))
        guard power > 1e-6, let chroma = PersonLight.xy(rgb / power) else { return (power, nil) }
        let kelvin = PersonLight.kelvin(chroma)
        return (power, (1500...20000).contains(kelvin) ? kelvin : nil)
    }

    private func automaticCameraMired(_ recipe: Recipe, mean: [CGFloat], col: [[CGFloat]]) -> Double {
        guard let kelvin = seatLight(recipe, mean: mean, col: col).1 else { return PersonLight.neutralM }
        let shift = 1e6 / kelvin - PersonLight.neutralM
        return PersonLight.neutralM + min(25, max(-25, shift))
    }

    func decodeRecipes(_ json: [String: Any]?, mean: [CGFloat], col: [[CGFloat]]) -> [String: StateMix.Recipe]? {
        guard let states = json?["states"] as? [String: [String: [String: Double]]], !states.isEmpty else { return nil }
        var defaults = [Double](repeating: PersonLight.neutralM, count: mean.count)
        for f in fixtures { defaults[f.at] = f.mired }
        var recipes: [String: StateMix.Recipe] = [:]
        let glass = (json?["seg_map"] as? [String: Any])?["fractions"] as? [String: Double]
        let names = Set(fixtures.map(\.name))
        let splitNight = names == ["window", "lamp", "sky"]
            && states["blue hour"]?["window"]?["level"] == 0.04
            && states["blue hour"]?["sky"]?["level"] == 1
        let legacyPair = names == ["window", "lamp"]
            && states["blue hour"]?["window"]?["level"] == 0.1
        let photo = (splitNight || legacyPair) && (json?["hdr_glass"] != nil || json?["seg_map"] != nil)
            && states["night"]?["window"] == nil && states["night"]?["lamp"]?["level"] == 1
            && states["day"]?["window"]?["level"] == 1
        let recover = photo && glass?["glass"] != 0
            && (legacyPair || states["night"]?["sky"]?["level"] == 0.25)
        for (name, passes) in states {
            var recipe = StateMix.Recipe(level: .init(repeating: 0, count: mean.count), mired: defaults, cam: PersonLight.neutralM)
            for (name, values) in passes {
                let kelvin = values["kelvin"]
                if let k = kelvin, !k.isFinite || k <= 500 { return nil }
                if name == "camera" {
                    guard let k = kelvin else { return nil }
                    recipe.cam = 1e6 / k
                } else {
                    guard let f = fixtures.first(where: { $0.name == name }),
                          let level = values["level"], level.isFinite, level >= 0 else { return nil }
                    recipe.level[f.at] = CGFloat(level)
                    if let k = kelvin { recipe.mired[f.at] = 1e6 / k }
                }
            }
            // A recipe with an explicit camera white point is already balanced.
            // Otherwise give the simulated camera bounded adaptation, as the webcam has.
            if passes["camera"] == nil {
                recipe.cam = automaticCameraMired(recipe, mean: mean, col: col)
            }
            recipes[name] = recipe
        }
        recoverNightView = recover
        photoRoom = photo
        glassBoost = max(1, json?["hdr_glass"] as? Double ?? 1)
        // The photo-room template borrowed the entire night interior as overcast fill.
        // Match that recipe so a room's authored daytime fixtures keep their levels.
        if photo, states["day"]?["lamp"] == nil, let nightKelvin = states["night"]?["lamp"]?["kelvin"],
           states["overcast"] == ["window": ["level": 0.7, "kelvin": 7200],
                                  "lamp": ["level": 0.7, "kelvin": nightKelvin]] {
            legacyOvercastLamp = fixtures.first { $0.name == "lamp" }?.at
        } else {
            legacyOvercastLamp = nil
        }
        return recipes
    }

    func photoOvercast(seen: LightSeen, mean: [CGFloat], col: [[CGFloat]]) -> Recipe? {
        guard let lamp = legacyOvercastLamp, var recipe = states["overcast"],
              let lux = seen.lux, let kelvin = seen.roomK else { return nil }
        let bright = StateRule.ramp(lux, StateRule.dimLux, StateRule.dayLux)
        let daylightColor = StateRule.ramp(kelvin, StateRule.bulbK, StateRule.warmKFull)
        let daylight = seen.daylight * bright * daylightColor
        guard daylight > 0 else { return nil }
        recipe.level[lamp] *= 1 - daylight
        recipe.cam = automaticCameraMired(recipe, mean: mean, col: col)
        return recipe
    }

    // The sensor sees the desk, not the sky. Limit its influence to a small
    // fraction of a stop and quantize it so a steady room can stay cached.
    func photoInterior(_ recipe: Recipe, seen: LightSeen, diffuse: Double = 0, opening: Recipe? = nil) -> Recipe {
        guard photoRoom, let lamp = fixtures.first(where: { $0.name == "lamp" }) else { return recipe }
        var result = recipe
        // In a photo room the window pass also contains the sky and cast shadows.
        // At dusk a visible opening can add the remaining daylight while keeping
        // the authored sky, practical lights and white balance.
        if let opening, let window = fixtures.first(where: { $0.name == "window" }) {
            let i = window.at
            let available = seen.daylight
            result.level[i] += available * max(0, opening.level[i] - result.level[i])
        }
        if let lux = seen.lux {
            let gain = 1 + 0.25 * StateRule.ramp(lux, 20, 200)
            result.level[lamp.at] *= (gain * 20).rounded() / 20
        } else {
            result.level[lamp.at] *= 1 + 0.5 * diffuse
        }
        if let k = seen.roomK, (1800...10000).contains(k) {
            // The photo already contains the lamp colour. Bound the total
            // displacement from it, including the recipe's warm shift.
            let original = lamp.baked.map { 1e6 / $0 } ?? recipe.mired[lamp.at]
            let correction = min(35, max(-35, 1e6 / k - original))
            result.mired[lamp.at] = original + (correction / 5).rounded() * 5
        } else if let baked = lamp.baked, diffuse > 0 {
            // The plate already contains the practical's warmth. Fade out
            // the extra amber grade under broad neutral camera light.
            let i = lamp.at
            result.mired[i] += diffuse * (1e6 / baked - result.mired[i])
        }
        return result
    }

    func roomColors(for recipe: Recipe) -> [[CGFloat]] {
        let camera = PersonLight.gain(mired: recipe.cam)
        var colors = Array(repeating: [CGFloat](repeating: 1, count: 3), count: recipe.level.count)
        for f in fixtures {
            colors[f.at] = f.tints(mired: recipe.mired[f.at], cameraGain: camera).room
        }
        return colors
    }

    func refresh() {
        let cam = PersonLight.gain(mired: camNow)
        for f in fixtures {
            (person[f.at], room[f.at]) = f.tints(mired: mNow[f.at], cameraGain: cam)
        }
    }
}

// base + three passes, each times its own colour. Passes at level 0 are not in the sum at all.
let acc3Kernel = CIColorKernel(source: "kernel vec4 acc3(__sample s, __sample a, __sample b, __sample c, vec3 wa, vec3 wb, vec3 wc) { return vec4(s.rgb + a.rgb * wa + b.rgb * wb + c.rgb * wc, s.a); }")
// the same for what stands in front of the person (premultiplied; the cover is the same in every light)
let fgAcc3Kernel = CIColorKernel(source: "kernel vec4 fgacc3(__sample s, __sample a, __sample b, __sample c, vec3 wa, vec3 wb, vec3 wc) { return vec4(s.rgb + a.rgb * wa + b.rgb * wb + c.rgb * wc, max(max(s.a, a.a), max(b.a, c.a))); }")

extension Stage {
    func scaled(_ im: CIImage, _ g: [CGFloat]) -> CIImage {
        im.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: g[0], y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g[1], z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: g[2], w: 0)])
    }
    /// The suns that are up now, and each one again without the plant's shadow (old sets: lights 4 to x0).
    func sunsUp() -> [Int] { (sx.on ? sx.fixtures.filter { $0.sun }.map { $0.at } : Array(4..<x0)).filter { w[$0] > 0.001 } }
    func leafless(_ i: Int) -> CIImage? { sx.on ? sx.free[i] : (i - 4 < sunFree.count ? sunFree[i - 4] : nil) }

    /// set.json "states": name -> pass -> {level, kelvin}; "camera" -> {kelvin}. A pass a state does not name is off in it.
    func readStates(_ json: [String: Any]?) {
        let n = w.count, s = sx
        s.mNow = [Double](repeating: PersonLight.neutralM, count: n); for f in s.fixtures { s.mNow[f.at] = f.mired }
        s.mWant = s.mNow; s.room = Array(repeating: [1, 1, 1], count: n); s.person = s.room
        guard s.on else { return }                    // an old set, or SET_STATES=0: no states, the clock drives it as before
        if let recipes = s.decodeRecipes(json, mean: mean, col: col) { replaceRecipes(recipes) }
        if s.recoverNightView, let map = json?["seg_map"] as? [String: Any] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("roomgen/seg_classes.png")
            let classes = map["classes"] as? [[String: Any]]
            let glassID = classes?.first { $0["name"] as? String == "glass" }?["id"] as? Int
            if let mask = RoomRealism.glassMask(url: url, glassID: glassID) {
                s.segmentation = mask.transformed(by: CGAffineTransform(
                    scaleX: plateExtent.width / mask.extent.width, y: plateExtent.height / mask.extent.height))
            }
        }
        s.refresh()
        guard s.on else { return }
        logLine("fixtures: " + s.fixtures.map { String(format: "%@ %.2f at %.0f K%@", $0.name, $0.level, 1e6 / $0.mired, $0.lit ? "" : " (off)") }.joined(separator: " · "))
        for name in s.names {
            let r=s.states[name]!
            let (m,k)=sx.seatLight(r, mean: mean, col: col)
            logLine(String(format: "state %@: seat %.2f x day, light at the seat %@, camera %.0f K · ", name, m / Double(max(mean0, 1e-5)), k.map { String(format: "%.0f K", $0) } ?? "none", 1e6 / r.cam)
                    + s.fixtures.filter { r.level[$0.at] > 0 }.map { String(format: "%@ %.2f@%.0f", $0.name, r.level[$0.at], 1e6 / r.mired[$0.at]) }.joined(separator: " "))
        }
    }

    private func replaceRecipes(_ recipes: [String: StateMix.Recipe]) {
        sx.targetRecipe = nil
        invalidateRoomMeter()
        sx.states = recipes
        sx.names = recipes.keys.sorted()
        if let f = sx.forced { sx.forced = sx.names.first { StateMix.plain($0) == StateMix.plain(f) } }
        sx.dirty = true
        sx.started = false
        sx.pendingSince = nil
    }

    /// Editors can replace the file or write in place. Only publish a complete recipe for the installed fixtures.
    func watchRecipes(in dir: String, queue: DispatchQueue) {
        guard sx.on else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("set.json")
        var last = try? Data(contentsOf: url)
        let read = { [weak self] in
            guard let self, let data = try? Data(contentsOf: url), data != last else { return }
            last = data
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let recipes = self.sx.decodeRecipes(json, mean: self.mean, col: self.col) else { logLine("set.json: invalid states; keeping the current lights"); return }
            self.replaceRecipes(recipes)
            self.stateStep()
            let levels = self.sx.fixtures.filter { self.w[$0.at] > 0 }.map { f in
                String(format: "%@ %.2f@%.0f", f.name, self.w[f.at], 1e6 / self.sx.mNow[f.at])
            }
            logLine("set.json: reloaded states" + self.sx.text + " · " + levels.joined(separator: " "))
        }
        func watch(_ path: String, events: DispatchSource.FileSystemEvent, _ action: @escaping () -> Void) -> DispatchSourceFileSystemObject? {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: queue)
            source.setEventHandler(handler: action)
            source.setCancelHandler { close(fd) }
            source.resume()
            return source
        }
        let bind = { [weak self] in
            guard let self else { return }
            self.sx.recipeFileWatch?.cancel()
            self.sx.recipeFileWatch = watch(url.path, events: [.write, .extend], read)
            read()
        }
        sx.recipeDirectoryWatch?.cancel()
        sx.recipeDirectoryWatch = watch(dir, events: [.write], bind) // atomic saves replace the inode
        bind()
    }

    /// Every frame, in place of the clock schedule: choose (twice a second), set the target mix, keep one sun, ease the colours.
    func stateStep() {
        let s = sx
        let time = lastCaptureTime ?? 0
        if !s.receivedLocalLight, s.lux != nil, s.roomK != nil {
            s.receivedLocalLight = true
            s.dirty = true
        }
        // Once a frame is visible, even the first sensor or cheek reading
        // must ease in. Only initialize immediately for a new room.
        let openingKey = !s.openedDirection && s.direction.accepted != nil
        if openingKey { invalidateRoomMeter() }
        let starting = !s.started
        if time >= s.nextClock {
            clockNow()
            s.nextClock = time + 20
        }
        if s.driven, auto {
            let decisionDue = s.lastDecision.map { time < $0 || floor(time*2) > floor($0*2) } ?? true
            if s.dirty || decisionDue || s.targetRecipe == nil || openingKey {
                let elapsed = s.lastDecision.map { time - $0 } ?? 0
                let seen = decide(at: time)
                s.updateDirection(seen: seen, elapsed: elapsed, mean: mean, col: col,
                                  backgroundUpperMid: backgroundUpperMid)
            }
            if let recipe = s.targetRecipe {
                for f in s.fixtures {
                    target[f.at] = recipe.level[f.at]
                    if recipe.level[f.at] > 0 { s.mWant[f.at] = recipe.mired[f.at] }
                }
                if !s.lampOff, exteriorDaylight > 0, let k = s.test["STATE_K"] ?? s.roomK, (1800...10000).contains(k),
                   let lux = s.test["STATE_LUX"] ?? s.lux,
                   let lamp = s.fixtures.first(where: { $0.name == "lamp" }) {
                    let indoor = exteriorDaylight * min(1, max(0, (180 - lux) / 150))
                    let i = lamp.at
                    target[i] = max(target[i], 0.32 * indoor * (s.states["night"]?.level[i] ?? 0))
                    s.mWant[i] += indoor * (1e6 / k - s.mWant[i])
                    (target[i], s.mWant[i]) = s.diffuseLamp(level: target[i], mired: s.mWant[i],
                                                           camera: recipe.cam, kelvin: k)
                }
                s.camWant = recipe.cam
            }
            // one sun, one patch: the old patch goes out first, then the new one comes up (as CAM_SUN does for the clock)
            let suns = s.fixtures.filter { $0.sun }
            for f in suns where !starting && target[f.at] > 0 && suns.contains(where: { $0.at != f.at && w[$0.at] > 0.02 }) { target[f.at] = min(w[f.at], target[f.at]) }
            if openingKey { s.openedDirection = true }
            if starting { s.started = true; for f in s.fixtures { w[f.at] = target[f.at] }; s.mNow = s.mWant; s.camNow = s.camWant }      // the app opens in its state
        }
        if starting || s.colorMid.count != s.mNow.count {
            s.colorMid = s.mNow
            s.cameraMid = s.camNow
            s.levelMid = w
        }
        s.stepWindowShade(seconds: captureInterval)
        guard starting || !s.still else { return }
        let fade = LightFade(seconds: captureInterval, windowLight: s.windowLight != nil)
        // Colours ease with levels. A dark pass can take its new colour immediately.
        for f in s.fixtures {
            let i = f.at
            if w[i] <= 0.003 || abs(s.mWant[i] - s.mNow[i]) < 0.1 {
                s.mNow[i] = s.mWant[i]
                s.colorMid[i] = s.mWant[i]
            } else {
                s.mNow[i] = fade.advance(s.mNow[i], toward: s.mWant[i], midpoint: &s.colorMid[i])
            }
        }
        if abs(s.camWant - s.camNow) < 0.1 {
            s.camNow = s.camWant
            s.cameraMid = s.camWant
        } else {
            s.camNow = fade.advance(s.camNow, toward: s.camWant, midpoint: &s.cameraMid)
        }
        s.refresh()
    }

    /// The sky sets the exterior. Measure the light at the seat separately.
    /// Blend the authored front fixture between the lamp and diffuse references.
    /// Keep the authored lamp and window geometry and surface reflectances.
    private func interiorRecipe(named name:String, seen:LightSeen) -> StateMix.Recipe? {
        if let sidelight = sx.windowLight,
           name == "day" || (name == "overcast" && sx.states["window light"] != nil) {
            return sidelight
        }
        if name == "day", sx.photoRoom, sx.subjectBilateral > 0.30,
           var recipe = sx.states[name],
           let window = sx.fixtures.first(where: { $0.name == "window" }),
           let lamp = sx.fixtures.first(where: { $0.name == "lamp" }) {
            // When harsh light strikes BOTH sides of the presenter's head, activate
            // an opposite-side practical lamp (e.g. City's left floor lamp) at neutral
            // daylight balance so both sides of the room carry visible illumination.
            let winX = window.source?.x ?? 0
            let lampX = lamp.source?.x ?? 0
            let hasSky = sx.fixtures.contains { $0.name == "sky" }
            if !hasSky && winX * lampX <= 0.05 {
                let lift = CGFloat(0.60 * StateRule.ramp(sx.subjectBilateral, 0.30, 0.85))
                if lift > recipe.level[lamp.at] {
                    recipe.level[lamp.at] = lift
                    let neutralDayMired = 1e6 / 4500.0
                    recipe.mired[lamp.at] = min(recipe.mired[lamp.at], neutralDayMired)
                    return recipe
                }
            }
        }
        if name == "overcast", let recipe = sx.photoOvercast(seen: seen, mean: mean, col: col) {
            return recipe
        }
        if sx.photoRoom, StateRule.dimRecipes.contains(name), let recipe = sx.states[name] {
            return sx.photoInterior(recipe, seen: seen, diffuse: diffuseFill,
                                    opening: name == "blue hour" ? sx.windowLight : nil)
        }
        // Without a room colour temperature reading (external webcam / desktop Mac /
        // Continuity Camera), keep the authored interior kelvin and levels untouched.
        guard let roomK = seen.roomK else { return nil }
        let share = StateRule.interiorShare(name, kelvin: roomK)
        let isDim = StateRule.dimRecipes.contains(name)
        guard share > 0, var recipe=sx.states[name], let warm=sx.states["night"] ?? sx.states["evening"],
              let soft=sx.states["overcast"] ?? sx.states["day"],
              let front=sx.fixtures.first(where:{$0.name=="front"})
                ?? sx.fixtures.first(where:{$0.name == (isDim ? "fill" : "df")}) else { return nil }
        let (warmPower, warmKelvin) = sx.seatLight(warm, mean: mean, col: col)
        guard let warmK = warmKelvin, let softK = sx.seatLight(soft, mean: mean, col: col).1,
              softK > warmK else { return nil }
        let authored=recipe, i=front.at
        let mix=StateRule.ramp(1e6/roomK,1e6/warmK,1e6/softK)
        let base=Double(name == "blue hour" ? authored.level[i] : warm.level[i])
        let full=Double(max(soft.level[i], authored.level[i]))
        guard full>base, mean[i]>0 else { return nil }
        let warmMired = name == "blue hour" ? authored.mired[i] : warm.mired[i]
        let source = warmMired + mix * (soft.mired[i] - warmMired)
        // Colour estimates a mixture, not absolute exposure. With the warm
        // practical held at its authored level, fill/warm = mix/(1-mix).
        // Bound it by the set's diffuse interior.
        let fill = mix < 1 ? warmPower * mix / (1 - mix) / Double(mean[i]) : full
        var level = min(full, base + fill)
        if !isDim { level = max(level, Double(authored.level[i])) }
        // Keep the recipe's camera white. The room sensor measures incident light,
        // while the colour of clothing combines that light with an unknown reflectance.
        recipe.level[i] = authored.level[i]+CGFloat(share)*(CGFloat(level)-authored.level[i])
        recipe.mired[i] = authored.mired[i]+share*(source-authored.mired[i])
        return recipe
    }

    /// The decision, twice a second: measures -> shares -> at most two states -> hysteresis -> one log line when the mix changes.
    private func decide(at time: Double) -> LightSeen {
        let s = sx, now = s.dirty || s.applied.isEmpty
        s.dirty = false
        let interval = s.lastDecision.map { max(0,time - $0) }
        if let interval, interval > 1 { s.pendingSince = nil }
        s.lastDecision = time
        var seen = s.seen(at: time, solarAltitude: sunAltitude(hour: Double(hour), date: sunDay, tz: TimeZone.current, lat: sunLat, lon: sunLon))
        s.windowLight = s.windowExposure(
            rim: openingRim, key: mirror ? -authoredKeyX : authoredKeyX,
            kelvin: seen.roomK, visible: toneOpening.brightOpening(onRight:)
        )
        seen.observedDaylight = s.forced == nil && s.personOn && s.states["day"] != nil
            && StateRule.observedDaylight(seen, window: s.windowLight != nil,
                                          brightRoom: toneOpening.brightBackground,
                                          lateralOpening: toneOpening.lateralOpening)
        var want: [String: Double] = [:]
        if let f = s.forced { want = [f: 1] } else {
            if seen.observedDaylight, s.windowLight != nil {
                want = ["day": 1]
            } else {
                want = StateRule.shares(seen, available: s.names)
            }
            let top = want.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(s.blendOn ? 2 : 1)
            let sum = top.reduce(0) { $0 + $1.value }; want = [:]
            for (k, v) in top { let q = (v / max(sum, 1e-9) * 20).rounded() / 20; if q >= StateRule.leastShare { want[k] = q } }
            let s2 = want.values.reduce(0, +); for k in want.keys { want[k] = want[k]! / max(s2, 1e-9) }
        }
        if want["night"] != nil { s.windowLight = nil }
        exteriorDaylight = realism.clock && s.forced == nil ? seen.daylight : 0
        if s.forced == nil, s.personOn {
            for name in Set(want.keys).union(s.applied.keys) {
                s.interior[name]=interiorRecipe(named:name, seen:seen)
            }
        } else { s.interior.removeAll() }
        // hysteresis
        // Drop an ineligible exterior immediately, even if the old scene's dwell is still running.
        let clearlyDay = seen.observedDaylight || seen.sunAlt >= StateRule.clockMargin
        let clearlyNight = !seen.observedDaylight && seen.sunAlt <= -StateRule.clockMargin
        let wrongPeriod = s.applied.keys.contains {
            StateRule.dimRecipes.contains($0) ? clearlyDay : clearlyNight
        }
        // The old clock recipe can also be overcast. Accept a confirmed
        // opening consistently, then let the normal fixture fade do the work.
        var take = now || wrongPeriod || (seen.observedDaylight && s.windowLight != nil)
        let keys = Set(want.keys).union(s.applied.keys)
        let distance = keys.map { abs((want[$0] ?? 0) - (s.applied[$0] ?? 0)) }.max() ?? 0
        let weight = -expm1(-max(0, interval ?? 0) / StateRule.holdSeconds)
        if !s.lastProposal.isEmpty {
            let all = Set(want.keys).union(s.lastProposal.keys)
            let step = all.map { abs((want[$0] ?? 0) - (s.lastProposal[$0] ?? 0)) }.max() ?? 0
            s.proposalVariance += weight * (step*step/2 - s.proposalVariance)
        }
        let noise = max(sqrt(max(0, s.proposalVariance)), s.updateSignalNoise(seen, weight:weight))
        s.lastProposal = want
        if !take {
            let changedScene = Set(want.keys) != Set(s.applied.keys)
            // Allow a two-state blend (e.g. 75/25 night + blue hour) to finish settling
            // into its pure target state instead of trapping the minor share forever.
            let settlingToPure = want.count == 1 && s.applied.count > 1
            let baseBand = settlingToPure ? StateRule.leastShare * 0.9 : StateRule.deadBand
            let band = max(baseBand, 2 * noise)
            // Follow the signed share of a deterministic state. Its sign stays
            // meaningful as a gradual blend crosses the 50:50 point.
            let anchor = keys.sorted().first { want[$0] != s.applied[$0] }
            let proposal = Set(want.keys)
            if want == s.applied {
                s.pendingSince = nil
            } else {
                // A reversal while the same two states are present restarts the clock.
                let sign = anchor.map { ($0,(want[$0] ?? 0) > (s.applied[$0] ?? 0)) }
                let direction = sign.map { ($0.1 ? "+" : "-") + $0.0 } ?? ""
                if s.pending != proposal || s.pendingDirection != direction || s.pendingSince == nil {
                    s.pending = proposal; s.pendingDirection = direction; s.pendingSince = time
                }
                let samples = pow(2*noise/max(distance, Double.ulpOfOne),2)
                let dwell = max(changedScene ? StateRule.holdSeconds : 1, min(StateRule.holdSeconds*3, samples*0.5))
                take = distance > band && time - (s.pendingSince ?? time) >= dwell
            }
        }
        guard take, want != s.applied else { return seen }
        let was = s.text; s.applied = want; s.pendingSince = nil
        invalidateRoomMeter()
        let lead = want.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }!
        if want[s.sunOwner] == nil || lead.value >= StateRule.sunTakeover { s.sunOwner = lead.key }
        func num(_ v: Double?, _ f: String) -> String { v.map { String(format: f, $0) } ?? "not measured" }
        logLine("state: room " + num(seen.lux, "%.0f lux") + ", " + num(seen.roomK, "%.0f K") + String(format: " · side %+.2f · sun %+.0f degrees", seen.side, seen.sunAlt)
                + (roomMatch.face.map { String(format: " · face %.3f", $0.luminance) } ?? "")
                + " -> " + want.sorted { $0.value > $1.value }.map { String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: " + ")
                + (s.forced != nil ? " (STATE)" : "") + (was.isEmpty ? "" : " (was" + was.replacingOccurrences(of: " · estado", with: "") + ")") + " · sun of " + s.sunOwner + " · set " + URL(fileURLWithPath: directory).lastPathComponent)
        return seen
    }

    /// The room for the mix now: every pass that is up, times its level, its colour and the set camera's white balance.
    func stateSum(_ big: CGRect, _ expo: CGFloat, front: Bool = false) -> CIImage? {
        guard sx.on, let k = front ? fgAcc3Kernel : acc3Kernel else { return nil }
        let blank = CIImage(color: front ? CIColor(red: 0, green: 0, blue: 0, alpha: 0) : CIColor(red: 0, green: 0, blue: 0)).cropped(to: big), zero = CIVector(x: 0, y: 0, z: 0)
        let act: [(CIImage, Int)] = (0..<w.count).compactMap { i in
            guard w[i] > 0.001 else { return nil }
            let image: CIImage? = front ? sx.fg[i] : bgPlate(at: i)
            return image.map { ($0, i) }
        }
        var sm = blank
        for j in stride(from: 0, to: act.count, by: 3) {
            var ims: [Any] = [], ws: [Any] = []
            for q in 0..<3 {
                if j + q < act.count { let (im, i) = act[j + q], g = sx.room[i]; ims.append(im); ws.append(CIVector(x: g[0] * w[i] * expo, y: g[1] * w[i] * expo, z: g[2] * w[i] * expo)) }
                else { ims.append(blank); ws.append(zero) }
            }
            sm = k.apply(extent: big, arguments: [sm] + ims + ws) ?? sm
        }
        if !front, auto, sx.recoverNightView, sx.forced == nil, !sx.lampOff,
           let window = sx.fixtures.first(where: { $0.name == "window" }),
           let lamp = sx.fixtures.first(where: { $0.name == "lamp" }),
           w[window.at] < 0.18, w[lamp.at] > 0 {
            let sky = sx.fixtures.first { $0.name == "sky" } ?? window
            sm = RoomRealism.nightView(sm, day: bgPlate(at: window.at), lamp: bgPlate(at: lamp.at),
                                        mask: sx.segmentation, boost: sx.glassBoost,
                                        exposure: expo, daylight: w[window.at], lampLevel: w[lamp.at],
                                        tint: sx.room[sky.at])
        }
        if !front, auto, realism.clock, sx.forced == nil, let day = sx.states["day"],
           let window = sx.fixtures.first(where: { $0.name == "window" }) {
            // The camera adapts to the interior. Preserve the change from the
            // authored daylight white to the current sky only through glass.
            let i = window.at
            let shift = sx.segmentation == nil ? 0 : sx.mNow[i] - day.mired[i]
            let sky = PersonLight.gain(mired: PersonLight.neutralM + min(100, max(-100, shift)))
            // Keep the authored twilight floor. A bright capture can also
            // establish daylight when the clock is off by an hour.
            let floor = sx.states["blue hour"]?.level[i] ?? 0
            let lit = sx.applied["day", default: 0] + sx.applied["clear midday", default: 0]
            let daylight = min(1, max(exteriorDaylight, lit, floor / max(w[i], 0.001)))
            // Do not add the clock's extra daylight back through a shaded window.
            let missing = max(0, 1.10 * day.level[i] * exteriorDaylight - w[i]) * (1 - sx.windowShade)
            sm = RoomRealism.window(sm, plate: bgPlate(at: i), missing: missing * expo,
                                    mask: sx.segmentation, level: w[i] * expo, tint: sx.room[i], sky: sky,
                                    daylight: daylight, shade: sx.windowShade)
        }
        return sm
    }

    /// Bench: the switches and numbers of this file while running.
    func stateSwitch(_ name: String, _ v: Bool) -> Bool {
        switch name {
        case "STATE_PERSON": sx.personOn = v
        case "STATE_BLEND": sx.blendOn = v
        case "STATE_SEAT": sx.seatOn = v
        default: return false
        }
        invalidateRoomMeter()
        sx.dirty = true; return true
    }
    func stateNumber(_ name: String, _ v: CGFloat) -> Bool {
        if name == "STATE_N" {
            let k = Int(v)
            sx.forced = k >= 1 && k <= sx.names.count ? sx.names[k - 1] : nil
            invalidateRoomMeter()
            sx.dirty = true
            return true
        }
        guard StateMix.benchMeasures.contains(name) else { return false }
        sx.test[name] = Double(v); return true
    }
}
