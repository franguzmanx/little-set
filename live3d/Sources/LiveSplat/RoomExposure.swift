import Foundation

/// The plate measures a 50% diffuse reflector. A face can constrain incident light,
/// but its unknown reflectance and the camera ISP preclude an absolute light reading.
struct RoomExposure {
    private static let standInReflectance = 0.5
    private(set) var targetEV = 0.0
    private var autoEV = 0.0
    private(set) var requestedEV = 0.0
    private(set) var appliedEV = 0.0
    var seatGain: Double { exp2(autoEV) }
    var value: CGFloat { CGFloat(seatGain * exp2(appliedEV)) }

    /// Negative EV offset when a genuinely bright real background forces the camera's
    /// auto-exposure to stop down relative to the caller's face. Returns strictly 0
    /// in normal or dim lighting so skin tone in non-backlit rooms never darkens the set.
    static func backlitDeficitEV(cameraExposure: CameraExposure? = nil,
                                 lux: Double? = nil,
                                 faceLuminance: Double? = nil,
                                 brightBackground: Bool = false) -> Double {
        if let exposure = cameraExposure, let faceRatio = exposure.backlitFaceRatio {
            guard exposure.isBrightMetered(lux: lux), faceRatio < 0.65 else { return 0 }
            return max(-0.85, min(0, 0.95 * log2(max(faceRatio, 1e-4) / 0.65)))
        }
        guard brightBackground,
              let lux, lux.isFinite, lux >= 500,
              let face = faceLuminance, face.isFinite, face > 0, face < 0.18 else { return 0 }
        return max(-0.70, min(0, 1.15 * log2(face / 0.18)))
    }

    // The stand-in defines an interval of exposures, not a unique skin tone.
    // Prefer the recipe. If its surveyed daylight wall falls below the cheek,
    // use the available interval to raise it while protecting reflective highlights.
    // When corroborated backlighting stops the camera down, allow a negative target
    // within the reflectance interval without letting positive preferredEV cancel it.
    private(set) var faceEV = 0.0
    mutating func meter(face: Double?, seat: Double, peak: Double?, highlight: Double?,
                        preferredEV: Double = 0, backlitEV: Double? = nil) {
        let backlit = backlitEV.flatMap { $0.isFinite ? min(0, $0) : nil } ?? 0
        if let face, face.isFinite, face > 0, seat.isFinite, seat >= Double(Float16.leastNormalMagnitude) {
            let reflectance = face * Self.standInReflectance / seat
            let preferred = backlit < 0 ? min(preferredEV, backlit) : preferredEV
            faceEV = min(log2(reflectance / 0.12), max(log2(reflectance / 0.55), preferred))
        } else if backlit < 0 {
            faceEV = min(faceEV, backlit)
        }
        targetEV = faceEV
        if let peak, peak.isFinite, peak > 0, let highlight, highlight.isFinite, highlight > 0 {
            targetEV = min(targetEV, log2(highlight / peak))
        }
    }

    static func limitsGeneratedWindowLift(folder: String, metadata: [String: Any], enabled: Bool) -> Bool {
        guard enabled, folder.hasPrefix("rg-"), metadata["person_light_mode"] as? String == "analytical" else {
            return false
        }
        let windows = (metadata["fixtures"] as? [[String: Any]] ?? []).filter {
            ($0["name"] as? String)?.lowercased() == "window" && ($0["on"] as? Bool ?? true)
        }
        guard windows.count == 1, let side = (windows[0]["dir"] as? [Double])?.first else { return false }
        return abs(side) <= 0.12
    }

    /// A centered window behind the caller does not provide frontal fill.
    /// Keep bright generated plates closer to their authored exposure, without
    /// darkening an already restrained plate or changing the camera image.
    mutating func limitWindowLift(daylight: Double) {
        guard daylight.isFinite, targetEV > 0.25 else { return }
        let strength = min(1, max(0, (daylight - 0.75) * 4))
        targetEV -= strength * (targetEV - 0.25)
    }

    /// Preserve at least half of the package's day/night separation in stops.
    /// Read the limit back through the current wall's own colours and view.
    mutating func limitNight(wall: RoomView.ExposureResponse, dayLuma: Float,
                             authoredRatio: Float, share: Double) {
        guard dayLuma > 0, authoredRatio > 0, share > 0 else { return }
        let limit = dayLuma * sqrt(min(1, authoredRatio))
        let trim = exp2(appliedEV)
        guard wall.displayLevel(at: exp2(targetEV) * trim) > limit,
              let gain = wall.sceneLevel(limit), gain > 0 else { return }
        targetEV += min(1, share) * min(0, log2(gain / trim) - targetEV)
    }

    static func boundedEV(_ value: Double) -> Double {
        value.isFinite ? min(1, max(-1, value)) : 0
    }

    mutating func requestEV(_ value: Double) { requestedEV = Self.boundedEV(value) }

    mutating func reset(trimEV: Double = 0, applied: Double? = nil) {
        faceEV = 0
        targetEV = 0
        autoEV = 0
        heldTarget = nil
        restoreEV(trimEV, applied: applied ?? trimEV)
    }

    mutating func restoreEV(_ requested: Double, applied: Double) {
        requestEV(requested)
        appliedEV = Self.boundedEV(applied)
    }

    /// The exposure the room is easing to, when a held measurement drives it.
    private(set) var heldTarget: Double?

    mutating func step(seconds: Double, enteringRoom: Bool = false, heldEV: Double? = nil) {
        // The incoming room already has the current camera measurement. Start
        // at its own metered exposure. A measurement that arrives or changes
        // later is eased in: a step in room brightness reads as a switch.
        let goal = heldEV ?? targetEV
        if enteringRoom {
            autoEV = goal
        } else {
            let tau: Double = heldEV == nil ? (goal < autoEV - 0.15 ? 0.75 : 2.5) : 1.5
            autoEV += (goal - autoEV) * -expm1(-max(0, seconds) / tau)
            if abs(goal - autoEV) < 0.002 { autoEV = goal }
        }
        heldTarget = heldEV
        appliedEV += (requestedEV - appliedEV) * -expm1(-max(0, seconds) / 2)
    }
}

/// A cheek is an exposure reference for the opening measurement. After that,
/// a change of pose in the same incident light is not a new exposure reading.
struct SeatExposureHold {
    private var referenceLux: Double?
    private var referenceFace: Double?
    private var exposures: [String: Double] = [:]
    private(set) var meteredFace: RoomMatch.Face?

    mutating func lightChanged(lux: Double?, faceLuminance: Double? = nil) -> Bool {
        if let lux, lux.isFinite, lux >= 0 {
            let reading = max(1, lux)
            guard let referenceLux else { self.referenceLux = reading; return false }
            // The sensor already rejects single obstructions. Use an anchored third
            // of a photographic stop, so slow, cumulative real changes still register.
            guard abs(log2(reading / referenceLux)) >= 1.0 / 3 else { return false }
            self.referenceLux = reading
            self.referenceFace = faceLuminance
            exposures.removeAll()
            meteredFace = nil
            return true
        }
        // Without an ambient light sensor (desktop Mac, Continuity Camera, USB webcam),
        // watch for a sustained half-stop shift in settled cheek luminance.
        if let face = faceLuminance, face.isFinite, face > 0.005 {
            guard let referenceFace else { self.referenceFace = face; return false }
            guard abs(log2(face / referenceFace)) >= 0.5 else { return false }
            self.referenceFace = face
            exposures.removeAll()
            meteredFace = nil
            return true
        }
        return false
    }

    func cached(in room: String) -> Double? { exposures[room] }

    mutating func exposure(in room: String, measuredEV: Double?, face: RoomMatch.Face? = nil) -> Double? {
        if let held = exposures[room] { return held }
        guard let measuredEV, measuredEV.isFinite else { return nil }
        exposures[room] = measuredEV
        meteredFace = face
        return measuredEV
    }

    mutating func invalidate(_ room: String) { exposures.removeValue(forKey: room) }
}

/// One relative room exposure per capture device in the app's defaults domain.
enum RoomBrightnessPreference {
    static let key = "RoomBrightnessEVByCamera"

    static func read(cameraID: String, defaults: UserDefaults = .standard) -> Double {
        guard !cameraID.isEmpty,
              let number = defaults.dictionary(forKey:key)?[cameraID] as? NSNumber else { return 0 }
        return RoomExposure.boundedEV(number.doubleValue)
    }

    static func write(_ ev: Double, cameraID: String, defaults: UserDefaults = .standard) {
        guard !cameraID.isEmpty else { return }
        var settings = defaults.dictionary(forKey:key) ?? [:]
        let bounded = RoomExposure.boundedEV(ev)
        if bounded == 0 { settings.removeValue(forKey:cameraID) }
        else { settings[cameraID] = bounded }
        defaults.set(settings,forKey:key)
    }
}
