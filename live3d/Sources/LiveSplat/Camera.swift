// The set through a camera (tasks/realism-audit.md, main finding): the room is rendered light, the person went through a real webcam
// (lens, sensor, tone curve, sharpening). Here is what a camera does to light, applied to the set after its light passes are summed:
//
//   lens:    corner darkening, glare (a halo round what is over range, and a lift of the whole frame)
//   sensor:  channels clip together (bright colours go to white), a shoulder instead of a hard clip
//   maker's processing: sharpening, local contrast, saturation (copied from the person's pixels)
//
// No frame of the owner's camera was available when this was written (the camera is private). Every number below is a published
// shape or a textbook quantity, has a name, and is meant to be fitted to a real frame later (audit section C, test 12: a lamp with a
// shade against a white wall, through the unprocessed camera).
//
// This file has no state and needs nothing from the app, so its numbers can be checked alone.
import Foundation
import CoreImage

enum CamLook {
    // ---- 1. Tone curve (rows 30, 31)
    // Shape: Reinhard's extended operator (Reinhard, Stark, Shirley, Ferwerda, "Photographic tone reproduction for digital images",
    // SIGGRAPH 2002, equation 4), used only above a knee, as the knee of a video camera does:
    //     x <= k:  y = x                                     (nothing changes: mid-grey 0.18 stays 0.18)
    //     x >  k:  t = (x - k) / (1 - k),  tw = (Lw - k) / (1 - k)
    //              y = k + (1 - k) * t * (1 + t / tw^2) / (1 + t)     (slope 1 at the knee, y = 1 at x = Lw, clipped after)
    /// k: where the shoulder starts (linear light, 1 = clip without a curve). Under it the set is shown as rendered. 0.70 in linear light
    /// is 85 % of the video signal, the usual factory setting of the knee point on broadcast cameras. Tried on the bench: 0.50 made the
    /// daylit curtain grey (1.0 came out at 0.76; with 0.70 at 0.85). To fit: the level in a real frame where a grey ramp leaves the
    /// straight line. CAM_KNEE sets it by hand.
    static var shoulderStart = num("CAM_KNEE", 0.70)
    /// Lw: the light that just reaches white, in the same units. 4 = two stops over 1.0, the headroom small sensors are usually given.
    /// To fit: how far over a white wall a lamp shade is when it just clips. CAM_WHITE sets it by hand.
    static var whitePoint = num("CAM_WHITE", 4.0)
    /// Highlight colour: from k up the colour moves to white (to its largest channel), all the way at this level. A sensor's three
    /// channels overlap and all clip in a bright source; clipping the three sRGB channels one by one kept a lamp saturated orange.
    /// Tried on the bench: 2 turned the whole lamp glow white, with no warmth left; 4 (the white point) keeps a warm edge round a white core.
    /// To fit: the level at which a coloured lamp shade has lost its colour in a real frame. CAM_DESAT sets it by hand.
    static var whiteAt = num("CAM_DESAT", 4.0)
    static func num(_ name: String, _ d: Double) -> CGFloat { CGFloat(Double(ProcessInfo.processInfo.environment[name] ?? "") ?? d) }

    static func curve(_ x: Double) -> Double {
        let k = Double(shoulderStart), lw = Double(whitePoint)
        if x <= k { return x }
        let t = (x - k) / (1 - k), tw = (lw - k) / (1 - k)
        return min(k + (1 - k) * t * (1 + t / (tw * tw)) / (1 + t), 1)
    }

    static func sceneLevel(_ level: Float) -> Float {
        let k = Float(shoulderStart), white = Float(whitePoint)
        guard level > k, k < 1, white > k else { return level }
        let v = min(1, (level - k) / (1 - k))
        let tw = (white - k) / (1 - k), q = 1 - v
        return k + (1 - k) * 2 * v / (q + sqrt(q*q + 4*v/(tw*tw)))
    }

    // ---- 3. Glare (rows 25, 26, 62)
    /// What counts as over range: the light above the sensor's clip without a curve (1.0).
    static let clip: CGFloat = 1.0
    /// One pixel of a bare bulb is 12 000 in the plates. Counted in full it would paint a halo of its own; over this (4 stops) it is not counted.
    static let bloomCeiling: CGFloat = 16
    /// Share of the over-range light that lands in a halo round its source, and how wide that halo is (Gaussian sigma, part of the frame width).
    /// Small lenses with a cover glass scatter a few per cent. To fit: the profile next to a blown window in a real frame.
    static var bloomShare = num("CAM_BLOOM_SHARE", 0.06), bloomRadius: CGFloat = 0.02
    /// Share that lands evenly on the whole frame (veiling glare). The audit gives 1 to 5 % for a bright window; ISO 9358 measures the same thing.
    static var veilShare = num("CAM_VEIL", 0.03)

    // ---- 5. Match to the person's pixels (rows 114, 115, 42, 91)
    /// Sharpening: an unsharp mask on brightness. Radius in pixels (camera makers use about one), and the most it may add.
    static let sharpRadius: CGFloat = 1.2, sharpMax = 1.0
    /// Local contrast: the same thing at a wide radius (pixels at 1280 across).
    static let localRadius: CGFloat = 24
    /// Saturation and local contrast depend on what is in the picture, not only on the camera: a red sweater is not a saturated camera.
    /// Xue et al. 2012 found that the two layers of a real picture agree in these, in part. So the set goes half of the way (in stops)
    /// towards the person, and never further than these limits.
    static let matchHalf = 0.5, satLimit = 1.15, localLimit = 0.20

    // ---- 6. Time of day (rows 64, 67, 70)
    /// The set's own day: its lights were scheduled for a sun that rises at 6.5 and sets at 19.5. The real day is mapped onto it.
    static let setDawn: CGFloat = 6.5, setDusk: CGFloat = 19.5
    /// With no usable time zone: 40 degrees north (most people live between 20 and 50 north), and the longitude the zone's offset gives.
    static let defaultLatitude = 40.0
}

let shoulderSource = """
vec3 shoulder(vec3 x, float k, float lw) { float tw = (lw - k) / (1.0 - k); vec3 t = max(x - k, 0.0) / (1.0 - k); vec3 y = k + (1.0 - k) * t * (1.0 + t / (tw * tw)) / (1.0 + t); return mix(x, min(y, vec3(1.0)), step(k, x)); }
vec3 unshoulder(vec3 y, float k, float lw) { float tw = (lw - k) / (1.0 - k); vec3 v = clamp((y - k) / (1.0 - k), 0.0, 1.0); vec3 q = 1.0 - v; vec3 t = 2.0 * v / (q + sqrt(q * q + 4.0 * v / (tw * tw))); return mix(y, k + (1.0 - k) * t, step(k, y)); }

"""
/// What is over range in the set (linear light, before any curve): the light a lens scatters visibly.
let overKernel = CIColorKernel(source: "kernel vec4 over(__sample b, float clip, float cap) { return vec4(clamp(b.rgb - clip, 0.0, cap), 1.0); }")
/// The person stands in front of some of it.
let overCutKernel = CIColorKernel(source: "kernel vec4 overcut(__sample o, __sample m) { return vec4(o.rgb * (1.0 - clamp(m.r, 0.0, 1.0)), 1.0); }")
/// Glare = a share of that light spread round its source + a share spread over the whole frame.
let glareKernel = CIColorKernel(source: "kernel vec4 glare(__sample halo, __sample all, float a, float v) { return vec4(halo.rgb * a + all.rgb * v, 1.0); }")
/// Lens and sensor on rendered light. s = the set (or the things in front, premultiplied), g = glare, p = (shoulder start, white point,
/// level where colour is all white (0 = colours kept), corner darkening), c = centre of the frame. With the curve off p.x is far above any light: nothing bends.
let cameraKernel = CIColorKernel(source: shoulderSource + "kernel vec4 camera(__sample s, __sample g, vec4 p, vec2 c, float gain) { vec3 x = gain * s.rgb / max(s.a, 0.0005); vec2 d = (destCoord() - c) / c.x; x = max(x * (1.0 - p.w * dot(d, d)) + g.rgb, 0.0); float m = max(x.r, max(x.g, x.b)); x = mix(x, vec3(m), step(0.0001, p.z) * smoothstep(p.x, max(p.z, p.x + 0.001), m)); return vec4(shoulder(x, p.x, p.y) * s.a, s.a); }")
/// Glare is added in the lens, before the sensor's curve. The person's pixel already has a curve: it is taken back through ours, gets the
/// glare, and comes forward again. With no glare the pixel comes back as it was.
let glarePersonKernel = CIColorKernel(source: shoulderSource + "kernel vec4 glareon(__sample p, __sample g, float k, float lw) { return vec4(shoulder(unshoulder(max(p.rgb, 0.0), k, lw) + g.rgb, k, lw), p.a); }")
/// Sharpening and local contrast are done on screen-like values (square root), as a camera does after its curve.
let encKernel = CIColorKernel(source: "kernel vec4 enc(__sample s) { return vec4(sqrt(max(s.rgb, 0.0)), s.a); }")
/// e = the set (square root values), f = e a little blurred, w = e blurred wide, k = (sharpening, local contrast, saturation).
let matchKernel = CIColorKernel(source: "kernel vec4 match(__sample e, __sample f, vec2 k) { vec3 l = vec3(0.2126, 0.7152, 0.0722); float y = dot(e.rgb, l); vec3 o = max(e.rgb + k.x * (y - dot(f.rgb, l)), 0.0); o = o * o; return vec4(max(mix(vec3(dot(o, l)), o, k.y), 0.0), e.a); }")

// ---------- 5. measuring the person's pixels

/// One step edge in 11 samples across it: how far the picture goes past each side's level, as a share of the step. Sharpening makes
/// that light and dark line; an edge that is only soft reads 0. nil = no clean step here (not centred, or the two sides are not flat).
@inline(__always) func stepOvershoot(_ v: (Int) -> Float) -> Float? {
    var lo = Float.infinity, hi = -Float.infinity, g: Float = 0, at = 0
    for k in -5...5 { let x = v(k); lo = min(lo, x); hi = max(hi, x); if k < 5 { let d = abs(v(k + 1) - x); if d > g { g = d; at = k } } }
    guard hi - lo > 0.15, at >= -1, at <= 0 else { return nil }
    let a = 0.5 * (v(-5) + v(-4)), b = 0.5 * (v(4) + v(5)), step = abs(b - a)
    guard step > 0.6 * (hi - lo) else { return nil }
    return ((hi - max(a, b)) + (min(a, b) - lo)) / step
}
/// The same over a picture. L = brightness (screen values), mask = where the person is (nil: everywhere). The lower quarter of all the
/// edges is taken: texture and noise push single edges up, sharpening pushes all of them.
func edgeOvershoot(_ L: [Float], mask: [Float]?, w: Int, h: Int) -> (ratio: Double, edges: Int) {
    var r: [Float] = []
    for y in stride(from: 8, to: h - 8, by: 2) {
        for x in stride(from: 8, to: w - 8, by: 2) {
            let o = y * w + x
            for step in [1, w] {
                if let m = mask, m[o] < 0.95 || m[o - 5 * step] < 0.95 || m[o + 5 * step] < 0.95 { continue }      // edges inside the person, not the outline
                if let v = stepOvershoot({ L[o + $0 * step] }) { r.append(v) }
            }
        }
    }
    guard r.count >= 150 else { return (0, r.count) }
    r.sort()
    return (Double(r[r.count / 4]), r.count)
}
/// What that measure reads on a clean edge of softness `edge` (Gaussian sigma, pixels) after an unsharp mask of `amount` at `radius`.
func usmOvershoot(amount a: Double, edge se: Double, radius su: Double) -> Double {
    let st = (se * se + su * su).squareRoot()
    func phi(_ x: Double) -> Double { 0.5 * (1 + erf(x / 2.0.squareRoot())) }
    return Double(stepOvershoot { k in let x = Double(k) + 0.5; return Float((1 + a) * phi(x / se) - a * phi(x / st)) } ?? 0)
}
/// The unsharp mask that gives the person's edges their overshoot. `set` is what the same measure reads on the set with no sharpening
/// (its grain alone gives a little): only what the person has over that is sharpening.
func sharpenAmount(person: Double, set: Double, edge: Double) -> Double {
    let want = person - set, se = max(edge, 0.5), su = Double(CamLook.sharpRadius)
    if want < 0.005 { return 0 }
    var lo = 0.0, hi = CamLook.sharpMax
    if usmOvershoot(amount: hi, edge: se, radius: su) <= want { return hi }
    for _ in 0..<24 { let mid = 0.5 * (lo + hi); if usmOvershoot(amount: mid, edge: se, radius: su) < want { lo = mid } else { hi = mid } }
    return 0.5 * (lo + hi)
}

/// Saturation and local contrast of a small picture (linear RGBA floats), only where weight (its red) is over 0.9.
/// sat: mean of (max - min) / max over the mid tones. local: mean distance of a pixel's brightness from its 3 x 3 neighbourhood, over the
/// mean brightness (square root values). At an eighth of the frame a neighbourhood is 24 pixels of the full picture.
func lookStats(_ px: [Float], weight: [Float]?, w: Int, h: Int) -> (sat: Double, local: Double, n: Int) {
    var e = [Float](repeating: 0, count: w * h), ok = [Bool](repeating: true, count: w * h)
    for i in 0..<(w * h) {
        e[i] = max(0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2], 0).squareRoot()
        if let m = weight { ok[i] = m[i * 4] > 0.9 }
    }
    var s = 0.0, sn = 0, c = 0.0, cy = 0.0, cn = 0
    for y in 1..<(h - 1) {
        for x in 1..<(w - 1) {
            let i = y * w + x; guard ok[i] else { continue }
            if e[i] > 0.25, e[i] < 0.95 {
                let r = px[i * 4], g = px[i * 4 + 1], b = px[i * 4 + 2], mx = max(r, g, b), mn = min(r, g, b)
                s += Double((mx - mn) / max(mx, 1e-3)); sn += 1
            }
            var sum: Float = 0, all = true
            for dy in -1...1 { for dx in -1...1 { let j = i + dy * w + dx; if !ok[j] { all = false }; sum += e[j] } }
            if all { c += Double(abs(e[i] - sum / 9)); cy += Double(e[i]); cn += 1 }
        }
    }
    return (sn > 0 ? s / Double(sn) : 0, cy > 0 ? c / cy : 0, min(sn, cn))
}

// ---------- 6. the sun, from the date

/// Where the system's time zone is, roughly: the city it is named after (/usr/share/zoneinfo/zone.tab, "+DDMM+DDDMM" or with seconds).
/// No permission is asked and nothing leaves the Mac. LATLON=-34.6,-58.4 sets it by hand.
func zonePlace(_ tz: TimeZone, at date: Date) -> (lat: Double, lon: Double, from: String) {
    if let p = ProcessInfo.processInfo.environment["LATLON"]?.split(separator: ",").compactMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), p.count == 2 { return (p[0], p[1], "LATLON") }
    func deg(_ s: Substring, _ d: Int) -> Double? {          // sign, d digits of degrees, minutes, maybe seconds
        guard s.count >= 1 + d + 2, let dd = Double(s.dropFirst().prefix(d)), let mm = Double(s.dropFirst(1 + d).prefix(2)) else { return nil }
        let ss = Double(s.dropFirst(3 + d).prefix(2)) ?? 0
        return (s.first == "-" ? -1 : 1) * (dd + mm / 60 + ss / 3600)
    }
    if let tab = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) {
        for line in tab.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: "\t"); guard f.count >= 3, f[2] == tz.identifier else { continue }
            let c = f[1]; guard let cut = c.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { break }
            if let la = deg(c[c.startIndex..<cut], 2), let lo = deg(c[cut...], 3) { return (la, lo, tz.identifier) }
        }
    }
    return (CamLook.defaultLatitude, Double(tz.secondsFromGMT(for: date)) / 240, "default: 40 N, the zone's own meridian")
}
/// Sunrise and sunset as hours on the wall clock. Textbook formulas: the sun's declination from the day of the year, the equation of time,
/// and the hour angle at which the sun's upper edge is at the horizon with refraction (-0.833 degrees). Good to a few minutes.
func sunTimes(date: Date, tz: TimeZone, lat: Double, lon: Double) -> (rise: Double, set: Double) {
    var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
    let n = Double(cal.ordinality(of: .day, in: .year, for: date) ?? 172), rad = Double.pi / 180
    let decl = -23.44 * cos(2 * Double.pi * (n + 10) / 365) * rad
    let b = 2 * Double.pi * (n - 81) / 364, eot = 9.87 * sin(2 * b) - 7.53 * cos(b) - 1.5 * sin(b)          // minutes
    let noon = 12 + Double(tz.secondsFromGMT(for: date)) / 3600 - lon / 15 - eot / 60
    let ch = (sin(-0.833 * rad) - sin(lat * rad) * sin(decl)) / (cos(lat * rad) * cos(decl))
    let half = acos(min(max(ch, -1), 1)) / rad / 15                                                          // hours; 0 or 12 at the poles
    return (noon - half, noon + half)
}
/// How high the sun is at this hour of the wall clock, in degrees (under 0: below the horizon). The same formulas as sunTimes.
func sunAltitude(hour: Double, date: Date, tz: TimeZone, lat: Double, lon: Double) -> Double {
    var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
    let n = Double(cal.ordinality(of: .day, in: .year, for: date) ?? 172), rad = Double.pi / 180
    let decl = -23.44 * cos(2 * Double.pi * (n + 10) / 365) * rad
    let b = 2 * Double.pi * (n - 81) / 364, eot = 9.87 * sin(2 * b) - 7.53 * cos(b) - 1.5 * sin(b)
    let noon = 12 + Double(tz.secondsFromGMT(for: date)) / 3600 - lon / 15 - eot / 60
    return asin(min(max(sin(lat * rad) * sin(decl) + cos(lat * rad) * cos(decl) * cos((hour - noon) * 15 * rad), -1), 1)) / rad
}
