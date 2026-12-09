// Scalar camera metering only. A vendor's gain codes are not ISO or calibrated lux.
import AVFoundation
import ImageIO

struct CameraExposure {
    static let meterFields = ["AELimitsReached", "AEAverage", "AETarget"]
    static let awbFields = ["AWBStable", "CCT", "AWBRGain", "AWBGGain", "AWBBGain",
                            "AWBComputedRGain", "AWBComputedGGain", "AWBComputedBGain"]
    static let vendorFields = meterFields + ["AEFaceAverage",
                               "AGC", "BrightnessValue", "ConversionGain", "AdaptiveLuxValue"] + awbFields
    static let columns = vendorFields + ["exposureSeconds", "iso", "fNumber"]
    private(set) var values: [String: Double] = [:]

    init(_ sample: CMSampleBuffer, diagnostics: Bool = true) {
        func attachment(_ key: CFString) -> NSDictionary? {
            if let d = CMGetAttachment(sample, key: key, attachmentModeOut: nil) as? NSDictionary { return d }
            guard let buffer = sample.imageBuffer else { return nil }
            return CVBufferCopyAttachment(buffer, key, nil) as? NSDictionary
        }
        func number(_ value: Any?) -> Double? {
            let n = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
            guard let n, n.isFinite else { return nil }
            return n
        }
        let vendor = attachment("MetadataDictionary" as CFString)
        for key in diagnostics ? Self.vendorFields : Self.meterFields + ["AGC"] + Self.awbFields {
            values[key] = number(vendor?[key])
        }
        let exif = attachment(kCGImagePropertyExifDictionary) ?? vendor?[kCGImagePropertyExifDictionary] as? NSDictionary
        func positive(_ v: Any?) -> Double? {
            guard let n = number(v), n > 0 else { return nil }
            return n
        }
        func iso(_ d: NSDictionary?) -> Double? {
            let ratings = d?[kCGImagePropertyExifISOSpeedRatings]
            return positive((ratings as? NSArray)?.firstObject) ?? positive(ratings)
                ?? positive(d?["ISOSpeedRating"]) ?? positive(d?["PhotographicSensitivity"])
                ?? positive(d?["ISOSpeed"]) ?? positive(d?["ISO"])
        }
        values["iso"] = iso(exif) ?? iso(vendor)
        values["exposureSeconds"] = positive(exif?[kCGImagePropertyExifExposureTime])
            ?? positive(vendor?["ExposureTime"])
        guard diagnostics else { return }
        values["fNumber"] = positive(exif?[kCGImagePropertyExifFNumber]) ?? positive(vendor?["FNumber"])
    }

    // Replay restores only the recorded scalars on their original frame.
    static func restore(on sample: CMSampleBuffer, value: (String) -> Double?) {
        var d: [String: Double] = [:]
        for field in vendorFields { d[field] = value(field) }
        d["ExposureTime"] = value("exposureSeconds")
        d["ISO"] = value("iso")
        d["FNumber"] = value("fNumber")
        if !d.isEmpty {
            CMSetAttachment(sample, key: "MetadataDictionary" as CFString, value: d as CFDictionary,
                            attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
        }
    }

    // Limit direction is unspecified. The simultaneous deficit distinguishes dim from bright.
    // Provisional until measured with the 30 fps capture policy. Average and target
    // are both in the camera's meter units. AEFaceAverage has no known face target.
    var meterDark: Bool? {
        guard let limit = values["AELimitsReached"], limit >= 0, limit.rounded() == limit,
              let average = values["AEAverage"], average >= 0,
              let target = values["AETarget"], target > 0 else { return nil }
        return limit != 0 && average < 0.8 * target
    }

    func tooDark(lux: Double?, face: Double?) -> Bool {
        if let meterDark { return meterDark }
        guard let lux, lux >= 0, let face else { return false }
        return lux < 8 && face < 0.08
    }

    func log(at pts: Double, lux: Double?, face: Double?, shown: Bool) -> String {
        func fmt(_ x: Double?) -> String { x.map { String(format: "%.5g", $0) } ?? "?" }
        let fields = Self.columns.map { $0 + "=" + fmt(values[$0]) }.joined(separator: " ")
        return "camera exposure: pts=\(String(format: "%.3f", pts)) \(fields) lux=\(fmt(lux)) faceY=\(fmt(face))"
            + " rule=\(meterDark == nil ? "lux+face" : "AE") dark=\(tooDark(lux:lux,face:face) ? 1 : 0) shown=\(shown ? 1 : 0)"
    }
}

// Runs on the frame queue. Capture timestamps keep the delays in seconds at any frame rate.
struct NoticeHold {
    private(set) var shown: String?
    private var wanted: String?
    private var since = 0.0
    private var absentSince: Double?
    private var lastTime: Double?

    mutating func update(_ id: String?, at time: Double) -> Bool {
        guard time.isFinite else { return false }
        let previous = shown
        if let lastTime, time < lastTime { self = NoticeHold() }
        lastTime = time
        if wanted != id { wanted = id; since = time }
        if shown != nil && shown != id {
            let start = absentSince ?? time
            absentSince = start
            if time - start >= 2 { shown = nil }
        } else { absentSince = nil }
        if let id, shown != id, time - since >= 3 { shown = id; absentSince = nil }
        return previous != shown
    }
}
