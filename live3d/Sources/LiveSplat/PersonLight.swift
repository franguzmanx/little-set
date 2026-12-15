// Two links between the person and the set (tasks/realism-audit.md, section A, items 5 and 9). Each has a switch, on by default;
// NAME=0 gives the picture as it was.
//
// PERSON_LIGHT (item 5): the set's lights fall on the person where they would in the set. A window at the right and behind lights the
// right cheek, hair and shoulder; the lamp does the same from its side at night.
//   Where the numbers come from: person_<light>.exr (or the fixture's declared "person" pass in set.json) is a grey stand-in in the
//   set, rendered under that light alone. Its head is an ellipsoid of known size at a known place, so every pixel of it has a known
//   surface direction. Brightness as a function of direction is fitted once per light at launch (9 numbers per colour, as LightMap.swift
//   does for the real face). Per frame the fits are added up with the live level of each light. The reference is the light on the part
//   of the head that faces the camera (within 30 degrees): the webcam exposed for the face, so the face stays exactly as before, and
//   every other surface gets (its light - the face's light) / the face's light. A light at level 0 gives 0. No strength is set by hand.
//   The old left/right ramp (0.6 x the light's side) is left out when this is on.
//   What stays from before: the multiplier on the camera pixel stays between 0.55 and 1.7 (it now bends towards those limits instead
//   of stopping dead: the stand-in's window edge is 6 times as bright as its face, far past the limit), the real room's own side
//   light is taken out (realX), and the set's bounce is added.
//   It acts on the default look. With the 3D look (key N) the person is already lit per pixel by Moge.swift; that path is not touched.
//
// Sets without fixtures use the same presenter white reading on their daylight passes.
import CoreImage
import QuartzCore
import simd

final class PersonLight {
    private static func env(_ n: String) -> String? { ProcessInfo.processInfo.environment[n] }
    var on = PersonLight.env("PERSON_LIGHT") != "0"
    var dayOn = PersonLight.env("DAY_KELVIN") != "0"

    struct BankReadResult {
        let bank: [[[Double]]]
        let notes: [String]
        let headFound: Double
        let error: String?
    }

    /// Resolves the person probe pass for a light slot, honoring explicit `"person"`
    /// declarations in `set.json` (`fixtures` or `lights`) before falling back to
    /// `person_<name>.exr` (or `.heic`).
    static func personPlate(for lightName: String, in directory: URL, json: [String: Any]?) -> (url: URL?, expected: String) {
        let declared: String? = {
            for key in ["fixtures", "lights"] {
                guard let entries = json?[key] as? [[String: Any]] else { continue }
                for entry in entries where (entry["name"] as? String) == lightName {
                    if let raw = (entry["person"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                        return raw
                    }
                }
            }
            return nil
        }()

        if let declared {
            let exact = directory.appendingPathComponent(declared)
            if (try? exact.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return (exact, declared)
            }
            let base = declared
                .replacingOccurrences(of: ".exr", with: "")
                .replacingOccurrences(of: ".heic", with: "")
            return (RoomCatalog.plateURL(named: base, in: directory), declared)
        }

        let base = "person_" + lightName
        return (RoomCatalog.plateURL(named: base, in: directory), base + ".exr")
    }

    /// Reads the stand-in's brightness by surface direction for every light slot.
    /// Honors explicit fixture `"person"` filenames in `set.json` (e.g. `"sky"` -> `"person_key.exr"`),
    /// falling back to `person_<name>.exr` (or `.heic`).
    static func readBank(
        lightNames: [String],
        noPerson: Set<String>,
        dir: String,
        json: [String: Any]?,
        head3: SIMD3<Float>,
        tilt0: CGFloat,
        renderTangent: CGFloat,
        over: CGSize,
        aspect: CGFloat,
        context: CIContext,
        linearColorSpace: CGColorSpace
    ) -> BankReadResult {
        guard let place = pixelPlaceKernel, personLightKernel != nil else {
            return BankReadResult(bank: [], notes: [], headFound: 0, error: "person light: kernel failed, off")
        }
        let r = (json?["standin_head"] as? [Double]).flatMap { $0.count == 3 ? SIMD3($0[0], $0[2], $0[1]) : nil } ?? SIMD3(0.078, 0.115, 0.095)      // x, up, towards the viewer
        let T = Double(tilt0) * .pi / 180, cs = cos(T), sn = sin(T)
        // camera space (x right, y up, z towards the viewer) <-> the room's own upright axes: the camera looks up by T
        func upright(_ v: SIMD3<Double>) -> SIMD3<Double> { SIMD3(v.x, v.y * cs - v.z * sn, v.y * sn + v.z * cs) }
        func camera(_ v: SIMD3<Double>) -> SIMD3<Double> { SIMD3(v.x, v.y * cs + v.z * sn, -v.y * sn + v.z * cs) }
        let h = SIMD3(Double(head3.x), Double(head3.y), Double(head3.z)), far = -h.z
        guard far > 0.2 else {
            return BankReadResult(bank: [], notes: [], headFound: 0, error: "person light: the set gives no head place, off")
        }
        let tx = Double(renderTangent * over.width), ty = Double(renderTangent * aspect * over.height)
        let u0 = 0.5 + 0.5 * (h.x / far) / tx, v0 = 0.5 + 0.5 * (h.y / far) / ty, reach = 1.25 * max(r.x, r.y, r.z) / far
        let du = 0.5 * reach / tx, dv = 0.5 * reach / ty, g = 48, out = CGRect(x: 0, y: 0, width: g, height: g)
        // the surface direction of the head at each of the 48 x 48 places (nil: the ray misses it, grazes it, or meets the neck first)
        let C = upright(h)
        var normal = [SIMD3<Double>?](repeating: nil, count: g * g), inner = [Bool](repeating: false, count: g * g)       // inner: well away from the outline, where the plate must be solid
        for b in 0..<g { for a in 0..<g {
            let u = u0 + du * ((Double(a) + 0.5) / Double(g) * 2 - 1), v = v0 + dv * ((Double(b) + 0.5) / Double(g) * 2 - 1)
            let D = upright(SIMD3((2 * u - 1) * tx, (2 * v - 1) * ty, -1)), d = D / r, c = C / r
            let qa = simd_dot(d, d), qb = simd_dot(d, c), qc = simd_dot(c, c) - 1, disc = qb * qb - qa * qc
            if disc <= 0 { continue }
            let P = D * ((qb - disc.squareRoot()) / qa), rel = P - C, n = simd_normalize(rel / (r * r))
            let turn = simd_dot(n, simd_normalize(D)); if turn > -0.2 || rel.y / r.y < -0.85 { continue }
            normal[b * g + a] = camera(n); inner[b * g + a] = turn < -0.6
        } }
        var where_ = [Float](repeating: 0, count: g * g * 4), px = [Float](repeating: 0, count: g * g * 4)
        guard let pim = place.apply(extent: out, arguments: []) else {
            return BankReadResult(bank: [], notes: [], headFound: 0, error: "person light: kernel failed, off")
        }
        context.render(pim, toBitmap: &where_, rowBytes: g * 16, bounds: out, format: .RGBAf, colorSpace: nil)
        let dirURL = URL(fileURLWithPath: dir)
        var bank: [[[Double]]] = [], notes: [String] = [], found = 1.0
        for name in lightNames {
            if noPerson.contains(name) { bank.append(Array(repeating: [Double](repeating: 0, count: 9), count: 3)); continue }      // a pass that lights nothing at the seat
            let plate = PersonLight.personPlate(for: name, in: dirURL, json: json)
            guard let url = plate.url, let im = CIImage(contentsOf: url) else {
                return BankReadResult(bank: [], notes: [], headFound: 0, error: "person light: \(plate.expected) is missing, off")
            }
            let e = im.extent, rect = CGRect(x: e.minX + CGFloat(u0 - du) * e.width, y: e.minY + CGFloat(v0 - dv) * e.height, width: CGFloat(2 * du) * e.width, height: CGFloat(2 * dv) * e.height)
            let to = CGAffineTransform(translationX: -rect.minX, y: -rect.minY).concatenating(CGAffineTransform(scaleX: CGFloat(g) / rect.width, y: CGFloat(g) / rect.height))
            context.render(im.applyingGaussianBlur(sigma: Double(rect.width) / Double(g) * 0.5).transformed(by: to).cropped(to: out), toBitmap: &px, rowBytes: g * 16, bounds: out, format: .RGBAf, colorSpace: linearColorSpace)
            var A = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 9), rhs = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 3)
            var s: [(n: SIMD3<Double>, c: SIMD3<Double>)] = [], hits = 0, solid = 0
            for i in 0..<(g * g) {
                let a = Int(where_[i * 4]), b = Int(where_[i * 4 + 1]); guard a >= 0, a < g, b >= 0, b < g, let n = normal[b * g + a] else { continue }
                let al = Double(px[i * 4 + 3])
                if inner[b * g + a] { hits += 1; if al >= 0.98 { solid += 1 } }
                if al < 0.98 { continue }
                s.append((n, SIMD3(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2])) / al))
            }
            found = min(found, Double(solid) / Double(max(hits, 1)))
            guard s.count >= 300, found > 0.9 else {
                let msg = String(format: "person light: the stand-in's head is not where set.json says in %@ (%.0f%% of it found), off", url.lastPathComponent, found * 100)
                return BankReadResult(bank: [], notes: [], headFound: found, error: msg)
            }
            for p in s { let y = sh9(p.n); for i in 0..<9 { for j in 0..<9 { A[i][j] += y[i] * y[j] }; for c in 0..<3 { rhs[c][i] += y[i] * p.c[c] } } }
            for k in 0..<9 { A[k][k] += Double(s.count) * 1e-6 }
            var coef: [[Double]] = []
            for c in 0..<3 {
                guard let x = solve(A, rhs[c]) else {
                    return BankReadResult(bank: [], notes: [], headFound: found, error: "person light: no fit for \(name), off")
                }
                coef.append(x)
            }
            // how well 9 numbers describe the plate, and what they say: the light on a surface that faces right, left, and the camera
            let wl = [0.2126, 0.7152, 0.0722]
            func lum(_ n: SIMD3<Double>) -> Double { let y = sh9(simd_normalize(n)); return (0..<3).reduce(0) { a, c in a + wl[c] * (0..<9).reduce(0) { $0 + coef[c][$1] * y[$1] } } }
            var e2 = 0.0, tot = 0.0
            for p in s { let l = wl[0] * p.c.x + wl[1] * p.c.y + wl[2] * p.c.z, f = lum(p.n); e2 += (f - l) * (f - l); tot += l }
            let fl = (0..<3).reduce(0) { a, c in a + wl[c] * (0..<9).reduce(0) { $0 + coef[c][$1] * PersonLight.front[$1] } }
            notes.append(String(format: "%@ face %.3f right %.3f left %.3f (fit error %.0f%%)", name, fl, lum(SIMD3(0.9, 0, 0.436)), lum(SIMD3(-0.9, 0, 0.436)), (e2 / Double(s.count)).squareRoot() / max(tot / Double(s.count), 1e-6) * 100))
            bank.append(coef)
        }
        return BankReadResult(bank: bank, notes: notes, headFound: found, error: nil)
    }

    // ---- item 5: per light, per colour, 9 numbers: the stand-in's brightness by surface direction
    var bank: [[[Double]]] = []
    /// The 9 basis functions averaged over the directions within 30 degrees of the camera: the face the webcam exposed for.
    static let front: [Double] = {
        let f = LightProbe.disc.filter { $0.z > 0.866 }; var m = [Double](repeating: 0, count: 9)
        for n in f { let y = sh9(n); for k in 0..<9 { m[k] += y[k] / Double(f.count) } }
        return m
    }()
    var sideSeen = (right: 0.0, left: 0.0), sideLogged = (right: 9.0, left: 9.0)

    // ---- item 9
    static let neutralK = 6504.0, limits = 2700.0...7500.0
    static let neutralM = 1e6 / neutralK
    var nowM = PersonLight.neutralM
    var testK: Double? = PersonLight.env("DAY_K_TEST").flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil }

    /// Linear sRGB -> CIE xy.
    static func xy(_ c: SIMD3<Double>) -> (x: Double, y: Double)? {
        let X = 0.4124 * c.x + 0.3576 * c.y + 0.1805 * c.z, Y = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z, Z = 0.0193 * c.x + 0.1192 * c.y + 0.9505 * c.z
        let s = X + Y + Z; return s > 1e-6 ? (X / s, Y / s) : nil
    }
    /// Colour temperature of a chromaticity (McCamy 1992).
    static func kelvin(_ p: (x: Double, y: Double)) -> Double {
        let n = (p.x - 0.3320) / (0.1858 - p.y); return 449 * n * n * n + 3525 * n * n + 6823.3 * n + 5520.33
    }
    /// A black body of this temperature as linear sRGB, brightness 1 (Kim et al. 2002 for the place on the curve).
    static func rgb(kelvin T: Double) -> SIMD3<Double> {
        let x = T <= 4000 ? -0.2661239e9 / (T * T * T) - 0.2343589e6 / (T * T) + 0.8776956e3 / T + 0.179910
                          : -3.0258469e9 / (T * T * T) + 2.1070379e6 / (T * T) + 0.2226347e3 / T + 0.240390
        let y = T <= 2222 ? -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683
              : T <= 4000 ? -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867
                          : 3.0817580 * x * x * x - 5.87338670 * x * x + 3.75112997 * x - 0.37001483
        let X = x / y, Z = (1 - x - y) / y
        return SIMD3(3.2406 * X - 1.5372 - 0.4986 * Z, -0.9689 * X + 1.8758 + 0.0415 * Z, 0.0557 * X - 0.2040 + 1.0570 * Z)
    }
    /// What the daylight passes are multiplied by for a colour temperature: 1 at 6504 K, brightness kept.
    static func gain(mired: Double) -> [CGFloat] {
        let a = rgb(kelvin: 1e6 / mired), b = rgb(kelvin: neutralK)
        let g = SIMD3(a.x / b.x, a.y / b.y, a.z / b.z), l = 0.2126 * g.x + 0.7152 * g.y + 0.0722 * g.z
        return [CGFloat(g.x / l), CGFloat(g.y / l), CGFloat(g.z / l)]
    }
}

// The same sum as the old side light, with the stand-in's light by direction in place of the left/right ramp of the set's lights.
// The result bends towards the old limits (0.55 and 1.7) as a tanh: small changes pass as they are, large ones never go past the limit.
// s = which way the surface faces (red right, green up, from the silhouette and the depth shape). rot = (mirror sign, cos, sin of the set camera's turn).
let personLightKernel = CIColorKernel(source: """
kernel vec4 plight(__sample p, __sample s, vec3 side, vec3 tint, float gain, vec3 c0, vec3 c1, vec3 c2, vec3 c3, vec3 c4, vec3 c5, vec3 c6, vec3 c7, vec3 c8, vec3 rot) {
    vec3 nf = vec3(s.r * 2.0 - 1.0, s.g * 2.0 - 1.0, 0.0); nf.z = sqrt(1.0 - min(dot(nf.xy, nf.xy), 0.96)); nf = normalize(nf);
    vec3 n = vec3(nf.x * rot.x, nf.y * rot.y + nf.z * rot.z, nf.z * rot.y - nf.y * rot.z);
    vec3 d = c0 + c1 * n.x + c2 * n.y + c3 * n.z + c4 * n.x * n.y + c5 * n.y * n.z + c6 * (3.0 * n.z * n.z - 1.0) + c7 * n.x * n.z + c8 * (n.x * n.x - n.y * n.y);
    vec3 g = clamp(tint + side * (s.r * 2.0 - 1.0), 0.55, 1.7);          // the old value: where d is 0 the pixel is exactly as before
    vec3 hi = max(1.7 - g, 0.001), lo = max(g - 0.55, 0.001);
    vec3 up = hi * (1.0 - 2.0 / (exp(2.0 * max(d, 0.0) / hi) + 1.0)), down = lo * (1.0 - 2.0 / (exp(2.0 * max(-d, 0.0) / lo) + 1.0));
    return vec4(p.rgb * (g + up - down) * gain, p.a);
}
""")
private let pixelPlaceKernel = CIColorKernel(source: "kernel vec4 place() { vec2 d = destCoord(); return vec4(d.x, d.y, 0.0, 1.0); }")

extension Stage {
    /// The two switches while running (test bench).
    func lightSwitch(_ name: String, _ v: Bool) -> Bool {
        switch name {
        case "PERSON_LIGHT": pl.on = v
        case "DAY_KELVIN": pl.dayOn = v
        default: return stateSwitch(name, v)
        }
        return true
    }
    /// Test bench only: DAY_K_TEST=3500 a fixed colour temperature (0 = measure again) · MIRROR=1 the set flipped · LIGHT_window=0 one light by hand.
    func lightNumber(_ name: String, _ v: CGFloat) -> Bool {
        if name == "DAY_K_TEST" { pl.testK = v > 0 ? Double(v) : nil; return true }
        if name == "MIRROR" {
            let next = v != 0
            if mirror != next { mirror = next; sx.reflectDirection() }
            return true
        }
        if name.hasPrefix("LIGHT_"), let i = lightNames.firstIndex(of: String(name.dropFirst(6))) { auto = false; timelapse = false; target[i] = max(v, 0); return true }
        return stateNumber(name, v)
    }

    // ---------- item 5

    /// Once at launch: the stand-in's brightness by surface direction, for every light that has a person plate.
    /// The stand-in's head is the ellipsoid blender/room3.py and room4.py make (ball "head": 0.078 wide, 0.095 deep, 0.115 high, half sizes in metres);
    /// set.json may give another as "standin_head". Its place is lights3d.head, the camera is the set's own (authored view x "over", turned up "tilt").
    func readPersonBank(dir: String, json: [String: Any]?) {
        pl.bank = []
        let result = PersonLight.readBank(
            lightNames: lightNames,
            noPerson: sx.noPerson,
            dir: dir,
            json: json,
            head3: head3,
            tilt0: tilt0,
            renderTangent: renderTangent,
            over: over,
            aspect: H / W,
            context: ciContext,
            linearColorSpace: linearSpace
        )
        if let error = result.error {
            logLine(error)
            return
        }
        pl.bank = result.bank
        logLine(String(format: "person light: stand-in read by surface direction (head found %.0f%%) · ", result.headFound * 100) + result.notes.joined(separator: " · "))
    }

    /// The person with the set's lights placed by surface direction. nil: off or no bank, and the old side light is used.
    func personLit(_ pf: CIImage, _ facing: CIImage, tint: [CGFloat], m: CGFloat, gain: CGFloat) -> CIImage? {
        guard pl.on, pl.bank.count == w.count, let kern = personLightKernel else { return nil }
        var C = [SIMD3<Double>](repeating: SIMD3(0, 0, 0), count: 9)
        // a set with fixtures: each pass in its colour now, so a warm sun from the left warms the left side
        for i in 0..<w.count where w[i] > 0 { for c in 0..<3 { let e = sx.on ? Double(sx.person[i][c]) : 1; for k in 0..<9 { C[k][c] += Double(w[i]) * e * pl.bank[i][c][k] } } }
        // the face's own light is the reference: taken off, and everything is counted in units of it
        var face = SIMD3(0.0, 0.0, 0.0); for k in 0..<9 { face += C[k] * PersonLight.front[k] }
        let fl = 0.2126 * face.x + 0.7152 * face.y + 0.0722 * face.z; guard fl > 1e-5 else { return nil }
        C[0] -= face
        let scale = SIMD3(Double(relight * wb[0] * realTint[0]), Double(relight * wb[1] * realTint[1]), Double(relight * wb[2] * realTint[2])) / fl
        for k in 0..<9 { C[k] *= scale }
        let side = (0..<3).map { relight * (-0.5 * realX) + 0.35 * bounce[$0] }
        let d = Double(tiltNow - tilt0) * .pi / 180, sgn: Double = mirror ? -1 : 1
        // for the log: what the set's lights add on the right and left edge of the person as the picture shows them (brightness, 1 = the person's mean)
        func add(_ x: Double) -> Double { let y = sh9(simd_normalize(SIMD3(x * sgn, 0, 0.436))); return (0..<9).reduce(0) { $0 + (0.2126 * C[$1].x + 0.7152 * C[$1].y + 0.0722 * C[$1].z) * y[$1] } }
        pl.sideSeen = (add(0.9), add(-0.9))
        if abs(pl.sideSeen.right - pl.sideLogged.right) > 0.03 || abs(pl.sideSeen.left - pl.sideLogged.left) > 0.03, zip(w, target).allSatisfy({ $0 == $1 }) {
            pl.sideLogged = pl.sideSeen
            logLine(String(format: "person light: right edge %+.2f, left edge %+.2f, in units of the light on the face · levels ", pl.sideSeen.right, pl.sideSeen.left) + zip(lightNames, w).filter { $1 > 0.001 }.map { String(format: "%@ %.2f", $0, $1) }.joined(separator: ", "))
        }
        let args: [Any] = [pf, facing, CIVector(x: side[0], y: side[1], z: side[2]), CIVector(x: tint[0], y: tint[1], z: tint[2]), gain]
            + C.map { CIVector(x: CGFloat($0.x), y: CGFloat($0.y), z: CGFloat($0.z)) } + [CIVector(x: CGFloat(sgn), y: CGFloat(cos(d)), z: CGFloat(sin(d)))]
        return kern.apply(extent: ext, arguments: args)
    }

    // ---------- item 9

    func dayStep() {
        if pl.dayOn { realTint = [1, 1, 1] }
        guard !sx.on, pl.dayOn else { pl.nowM = PersonLight.neutralM; return }
        if let k = pl.testK {
            pl.nowM = 1e6 / min(max(k, PersonLight.limits.lowerBound), PersonLight.limits.upperBound)
        } else {
            pl.nowM = PersonLight.neutralM + cameraLight.residual
        }
    }
    /// The person is left as the camera gave them (the old sensor tint on the person is not applied).
    var dayKeepsPerson: Bool { pl.dayOn }
    var dayKey: String { String(format: "k%.2f", pl.nowM) }
    /// What the daylight passes are multiplied by now. nil: nothing to do.
    var dayGain: [CGFloat]? { pl.nowM == PersonLight.neutralM ? nil : PersonLight.gain(mired: pl.nowM) }
    /// Daylight: window, key fill, ambient, every sun, and an extra light that goes with one of those or is named as one. Not the lamp.
    func isDaylight(_ i: Int) -> Bool {
        if i < 4 { return i != 2 }
        if i < x0 { return true }
        guard let x = extras.first(where: { $0.at == i }) else { return false }
        if let r = x.with { return r != 2 }
        return x.name.hasPrefix("window") || x.name.hasPrefix("sun") || x.name.hasPrefix("sky")
    }
    func dayTint(_ im: CIImage) -> CIImage {
        guard let g = dayGain else { return im }
        return im.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: g[0], y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g[1], z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: g[2], w: 0)])
    }
    /// The room's lights added up, with the daylight ones in the measured colour. nil: no colour to apply, the old sum is used.
    func daySum(_ big: CGRect, _ expo: CGFloat) -> CIImage? {
        guard dayGain != nil, let s4 = sum4Kernel, let ak = addKernel, bg.count >= 4 else { return nil }
        guard var sm = s4.apply(extent: big, arguments: [bgPlate(at: 0), bgPlate(at: 1), bgPlate(at: 2), bgPlate(at: 3), CIVector(x: w[0] * expo, y: w[1] * expo, z: 0, w: w[3] * expo)]) else { return nil }
        for i in 4..<w.count where w[i] > 0.001 && isDaylight(i) { sm = ak.apply(extent: big, arguments: [sm, bgPlate(at: i), w[i] * expo]) ?? sm }
        sm = dayTint(sm)
        sm = ak.apply(extent: big, arguments: [sm, bgPlate(at: 2), w[2] * expo]) ?? sm
        for i in 4..<w.count where w[i] > 0.001 && !isDaylight(i) { sm = ak.apply(extent: big, arguments: [sm, bgPlate(at: i), w[i] * expo]) ?? sm }
        return sm
    }
    /// The same for what stands in front of the person (the four base lights; an extra light's foreground keeps its own colour).
    func dayFront(_ big: CGRect, _ expo: CGFloat) -> CIImage? {
        guard dayGain != nil, fg.count >= 4, let s4 = sum4Kernel, let fk = fgAddKernel else { return nil }
        guard let sm = s4.apply(extent: big, arguments: [fg[0], fg[1], fg[2], fg[3], CIVector(x: w[0] * expo, y: w[1] * expo, z: 0, w: w[3] * expo)]) else { return nil }
        return fk.apply(extent: big, arguments: [dayTint(sm), fg[2], w[2] * expo])
    }
}
