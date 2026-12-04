// Measured light (key U, or launch with --probe or PROBE=1). Off: everything is as before.
//
// What it replaces: the real light used to be ONE number (left side of the silhouette against the right side). Two windows on
// opposite sides cancelled to "frontal", light from above or below was invisible, and a dark jacket read as a light direction.
//
// What it does: on the skin of the face, every pixel has a surface direction (MoGe-2 normals) and a brightness. Brightness as a
// smooth function of direction IS the light of the room as the face receives it, whatever made it: one window, three, ten lamps.
// It is fitted as 9 numbers per colour (spherical harmonics up to order 2). The fit is divided by its own mean, so the camera's
// exposure and white balance drop out (macOS does not let an app lock or read either on the built-in camera: checked).
//
// What it cannot know: light that only reaches the back of the head (the camera never sees those surfaces), and the split
// between skin colour and light colour (only colour DIFFERENCES between directions are kept).
import CoreImage
import simd

/// The 9 basis functions of a direction (x right, y up, z towards the camera).
func sh9(_ n: SIMD3<Double>) -> [Double] { [1, n.x, n.y, n.z, n.x * n.y, n.y * n.z, 3 * n.z * n.z - 1, n.x * n.z, n.x * n.x - n.y * n.y] }

final class LightProbe {
    static let g = 48
    /// The directions a face shows the camera, each counted by how much of the picture it fills (the same set readLights3 uses).
    static let disc: [SIMD3<Double>] = {
        var o: [SIMD3<Double>] = []
        for a in 0..<24 { for b in 0..<24 {
            let x = (Double(a) + 0.5) / 12 - 1, y = (Double(b) + 0.5) / 12 - 1, r = x * x + y * y
            if r < 1 { o.append(SIMD3(x, y, (1 - r).squareRoot())) }
        } }
        return o
    }()
    static let discMean: [Double] = { var m = [Double](repeating: 0, count: 9); for n in disc { let y = sh9(n); for k in 0..<9 { m[k] += y[k] / Double(disc.count) } }; return m }()

    /// coef[c][k]: the light of the real room on the face, per colour, mean 1 over the face. Starts as "even light".
    private(set) var coef: [[Double]] = Array(repeating: [1, 0, 0, 0, 0, 0, 0, 0, 0], count: 3)
    private(set) var conf = 0.0, samples = 0, resid = 0.0, runs = 0
    private var fpx = [Float](repeating: 0, count: g * g * 4), npx = [Float](repeating: 0, count: g * g * 4)

    /// Brightness (0.2126, 0.7152, 0.0722) of the fitted light for one direction.
    func lum(_ n: SIMD3<Double>) -> Double { let y = sh9(n); return (0..<9).reduce(0) { $0 + (0.2126 * coef[0][$1] + 0.7152 * coef[1][$1] + 0.0722 * coef[2][$1]) * y[$1] } }
    /// How one-sided the light is, on the scale the old left/right number used (+ = from the right of the picture).
    var side: Double { min(max(0.5 * (lum(SIMD3(0.8, 0, 0.6)) - lum(SIMD3(-0.8, 0, 0.6))) / 1.6, -1), 1) }
    var up: Double { (lum(SIMD3(0, 0.8, 0.6)) - lum(SIMD3(0, -0.8, 0.6))) / 1.6 }
    /// Two lights on opposite sides leave the middle of the face darker than both cheeks: > 0 says so.
    var twoSided: Double { 0.5 * (lum(SIMD3(0.8, 0, 0.6)) + lum(SIMD3(-0.8, 0, 0.6))) - lum(SIMD3(0, 0, 1)) }
    var vectors: [CIVector] { (0..<9).map { CIVector(x: CGFloat(coef[0][$0]), y: CGFloat(coef[1][$0]), z: CGFloat(coef[2][$0])) } }
    var text: String { String(format: "lado %+.2f · arriba %+.2f · dos lados %+.2f · confianza %.0f%% (%d muestras, error %.0f%%)", side, up, twoSided, conf * 100, samples, resid * 100) }

    /// The fit itself. Returns nil when there is too little skin or the directions do not spread enough to tell light from shape.
    static func fit(_ s: [(n: SIMD3<Double>, c: SIMD3<Double>)]) -> (coef: [[Double]], resid: Double, spread: Double)? {
        guard s.count >= 150 else { return nil }
        var A = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 9), b = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 3)
        var mx = 0.0, sx = 0.0
        for p in s {
            let y = sh9(p.n)
            for i in 0..<9 { for j in 0..<9 { A[i][j] += y[i] * y[j] }; for c in 0..<3 { b[c][i] += y[i] * p.c[c] } }
            mx += p.n.x; sx += p.n.x * p.n.x
        }
        let N = Double(s.count), spread = max(sx / N - (mx / N) * (mx / N), 0).squareRoot()
        // only the front half of the sphere is seen, so the second-order terms are held back: they may bend the fit, not invent light
        for k in 0..<9 { A[k][k] += N * (k == 0 ? 1e-4 : (k < 4 ? 2e-3 : 0.03)) }
        var out: [[Double]] = []
        for c in 0..<3 {
            guard let x = solve(A, b[c]) else { return nil }
            let m = (0..<9).reduce(0) { $0 + x[$1] * discMean[$1] }
            guard m > 1e-4 else { return nil }
            out.append(x.map { $0 / m })
        }
        // how well the smooth light explains the pixels (brightness only): what is left is pores, beard, glasses, wrong normals
        var e = 0.0, t = 0.0
        let w = [0.2126, 0.7152, 0.0722]
        let raw = (0..<3).map { c in solve(A, b[c]) ?? [] }
        for p in s {
            let y = sh9(p.n); var f = 0.0, l = 0.0
            for c in 0..<3 { l += w[c] * p.c[c]; for k in 0..<9 { f += w[c] * raw[c][k] * y[k] } }
            e += (f - l) * (f - l); t += l
        }
        return (out, (e / N).squareRoot() / max(t / N, 1e-5), spread)
    }

    /// frame: the camera frame (frame pixels, y up). normals: MoGe-2 result for that frame, premultiplied (rgb = (0.5 + 0.5 n) * a). pose: the head in it.
    /// Nothing is saved: 48 x 48 numbers are read, fitted and dropped.
    func measure(frame: CIImage, normals: CIImage, pose: HeadPose) {
        guard pose.ok, pose.w > 20 else { return }
        let g = LightProbe.g, out = CGRect(x: 0, y: 0, width: g, height: g)
        let rect = CGRect(x: pose.c.x - 0.6 * pose.w, y: pose.c.y - 0.75 * pose.w, width: 1.2 * pose.w, height: 1.5 * pose.w)
        let to = CGAffineTransform(translationX: -rect.minX, y: -rect.minY).concatenating(CGAffineTransform(scaleX: CGFloat(g) / rect.width, y: CGFloat(g) / rect.height))
        let blur = Double(rect.width) / Double(g) * 0.5
        ciContext.render(frame.clampedToExtent().applyingGaussianBlur(sigma: blur).transformed(by: to).cropped(to: out), toBitmap: &fpx, rowBytes: g * 16, bounds: out, format: .RGBAf, colorSpace: linearSpace)
        ciContext.render(normals.transformed(by: to).cropped(to: out), toBitmap: &npx, rowBytes: g * 16, bounds: out, format: .RGBAf, colorSpace: nil)
        var all: [(n: SIMD3<Double>, c: SIMD3<Double>, l: Double)] = []
        for i in 0..<(g * g) {
            let a = Double(npx[i * 4 + 3]); if a < 0.7 { continue }
            var n = SIMD3(Double(npx[i * 4]) / a * 2 - 1, Double(npx[i * 4 + 1]) / a * 2 - 1, Double(npx[i * 4 + 2]) / a * 2 - 1)
            let len = simd_length(n); if len < 0.5 || n.z < 0.05 { continue }
            n /= len
            let c = SIMD3(Double(fpx[i * 4]), Double(fpx[i * 4 + 1]), Double(fpx[i * 4 + 2])), l = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            if l < 0.02 || max(c.x, c.y, c.z) > 0.92 { continue }          // too dark to trust, or burnt out by the camera
            all.append((n, c, l))
        }
        guard all.count >= 150 else { settle(nil); return }
        // skin only: eyes, brows, hair, beard, lips and glasses have another colour than most of the face
        let rs = all.map { $0.c.x / $0.l }.sorted(), bs = all.map { $0.c.z / $0.l }.sorted(), r0 = rs[rs.count / 2], b0 = bs[bs.count / 2]
        let skin = all.filter { abs($0.c.x / $0.l - r0) < 0.10 && abs($0.c.z / $0.l - b0) < 0.10 }
        // stubble, a shadow under the nose, a shine on the forehead: fit once, keep the 70 % of the skin the smooth light explains best, fit again
        var keep = skin.map { (n: $0.n, c: $0.c) }
        if let f = LightProbe.fit(keep) {
            let w = [0.2126, 0.7152, 0.0722]
            let err = skin.map { p -> Double in let y = sh9(p.n); var v = 0.0, m = 0.0; for c in 0..<3 { m += w[c] * f.coef[c][0]; for k in 0..<9 { v += w[c] * f.coef[c][k] * y[k] } }; return v }
            let scale = skin.map { $0.l }.reduce(0, +) / max(err.reduce(0, +), 1e-6)
            let d = zip(skin, err).map { abs($0.l - $1 * scale) }, cut = d.sorted()[Int(Double(d.count) * 0.7)]
            keep = zip(skin, d).filter { $0.1 <= cut }.map { (n: $0.0.n, c: $0.0.c) }
        }
        settle(LightProbe.fit(keep), count: keep.count)
    }

    private func settle(_ f: (coef: [[Double]], resid: Double, spread: Double)?, count: Int = 0) {
        runs += 1
        guard let f else { conf += (0 - conf) * 0.2; samples = count; return }
        func ramp(_ v: Double, _ a: Double, _ b: Double) -> Double { min(max((v - a) / (b - a), 0), 1) }
        // sure when there is enough skin, it faces enough different ways, and the smooth light explains it
        let now = ramp(Double(count), 150, 400) * ramp(f.spread, 0.12, 0.28) * (1 - ramp(f.resid, 0.18, 0.40))
        let k = runs <= 2 ? 1.0 : 0.25 * max(now, 0.1)
        for c in 0..<3 { for i in 0..<9 { coef[c][i] += (f.coef[c][i] - coef[c][i]) * k } }
        conf += (now - conf) * 0.3; samples = count; resid = f.resid
    }
}

// The real light as a picture: for every pixel of the person, how bright the real room lights a surface that faces that way (1 = the face's mean).
// s = the soft-silhouette facing (where the model has no answer), m = MoGe-2 normals (premultiplied), as in light3.
let shMapKernel = CIColorKernel(source: """
kernel vec4 shmap(__sample s, __sample m, float k, vec3 c0, vec3 c1, vec3 c2, vec3 c3, vec3 c4, vec3 c5, vec3 c6, vec3 c7, vec3 c8) {
    vec3 nf = vec3(s.r * 2.0 - 1.0, s.g * 2.0 - 1.0, 0.0); nf.z = sqrt(1.0 - min(dot(nf.xy, nf.xy), 0.96));
    vec3 nm = m.a > 0.002 ? (m.rgb / m.a) * 2.0 - 1.0 : nf;
    vec3 n = normalize(mix(nf, nm, clamp(m.a * k, 0.0, 1.0)));
    vec3 r = c0 + c1 * n.x + c2 * n.y + c3 * n.z + c4 * n.x * n.y + c5 * n.y * n.z + c6 * (3.0 * n.z * n.z - 1.0) + c7 * n.x * n.z + c8 * (n.x * n.x - n.y * n.y);
    return vec4(clamp(r, 0.4, 2.5), 1.0);
}
""")
// Take the real room's light off the camera pixel (a of it), so the set's lights start from an evenly lit person. Never more than a stop either way.
let unlightKernel = CIColorKernel(source: "kernel vec4 unlight(__sample p, __sample r, float a) { vec3 d = clamp(mix(vec3(1.0), r.rgb, a), 0.6, 1.6); return vec4(p.rgb / d, p.a); }")

/// Test bench, no camera and no picture: made-up faces under known lights, measured by the same fit.  LiveSplat <set> <out> lighttest
func runLightTest() -> Never {
    struct Lamp { var d: SIMD3<Double>; var c: SIMD3<Double>; var wrap: Double }
    let cool = SIMD3(0.85, 0.92, 1.0), warm = SIMD3(1.0, 0.66, 0.36), white = SIMD3(1.0, 1.0, 1.0)
    let cases: [(String, [Lamp])] = [
        ("one window, right", [Lamp(d: SIMD3(1, 0.2, 0.3), c: cool, wrap: 0.6)]),
        ("two windows, opposite sides", [Lamp(d: SIMD3(1, 0.1, 0.2), c: cool, wrap: 0.5), Lamp(d: SIMD3(-1, 0.1, 0.2), c: cool, wrap: 0.5)]),
        ("ceiling light only", [Lamp(d: SIMD3(0, 1, 0.3), c: white, wrap: 0.4)]),
        ("cool window left, warm lamp right", [Lamp(d: SIMD3(-1, 0.2, 0.4), c: cool, wrap: 0.6), Lamp(d: SIMD3(0.9, -0.1, 0.5), c: warm * 0.7, wrap: 0.25)]),
        ("laptop screen at night, from below", [Lamp(d: SIMD3(0, -0.5, 1), c: cool * 0.8, wrap: 0.8)]),
        ("five lamps around", (0..<5).map { i in let a = Double(i) * 1.2566; return Lamp(d: SIMD3(cos(a), 0.5, 0.4 + 0.5 * sin(a)), c: i % 2 == 0 ? warm : white, wrap: 0.3) }),
    ]
    var rng = SystemRandomNumberGenerator()
    func noise() -> Double { Double.random(in: -1...1, using: &rng) }
    let skin = SIMD3(0.55, 0.36, 0.29) // Fixed RGB for the synthetic test face.
    var lines: [String] = [], worst = 0.0
    for (name, lamps) in cases {
        func light(_ n: SIMD3<Double>) -> SIMD3<Double> {
            var v = SIMD3(0.08, 0.08, 0.08)
            for l in lamps { v += l.c * max((simd_dot(n, simd_normalize(l.d)) + l.wrap) / (1 + l.wrap), 0) }
            return v
        }
        // a made-up face: the directions of a sphere, with the camera's exposure and white balance unknown, noise, and 12 % of pixels that are not skin
        let expo = Double.random(in: 0.15...0.5, using: &rng), wb = SIMD3(Double.random(in: 0.8...1.2, using: &rng), 1, Double.random(in: 0.8...1.2, using: &rng))
        var s: [(n: SIMD3<Double>, c: SIMD3<Double>)] = []
        for n in LightProbe.disc where n.z > 0.05 {
            var c = skin * light(n) * wb * expo * (1 + 0.04 * noise())
            if Double.random(in: 0...1, using: &rng) < 0.12 { c *= Double.random(in: 0.5...0.8, using: &rng) }
            let bent = simd_normalize(n + SIMD3(noise(), noise(), noise()) * 0.06)          // the model's normals are not exact either
            s.append((bent, c))
        }
        guard let f = LightProbe.fit(s) else { lines.append("\(name): NO FIT"); worst = 9; continue }
        // truth, on the same footing: mean 1 over the face, per colour
        var mean = SIMD3(0.0, 0.0, 0.0); for n in LightProbe.disc { mean += light(n) / Double(LightProbe.disc.count) }
        var e = 0.0, old = [0.0, 0.0], oldW = [0.0, 0.0]
        for n in LightProbe.disc {
            let y = sh9(n), t = light(n) / mean
            for c in 0..<3 { let v = (0..<9).reduce(0) { $0 + f.coef[c][$1] * y[$1] }; e += (v - t[c]) * (v - t[c]) / 3 }
            let l = 0.2126 * t.x + 0.7152 * t.y + 0.0722 * t.z
            old[n.x > 0 ? 0 : 1] += l * abs(n.x); oldW[n.x > 0 ? 0 : 1] += abs(n.x)
        }
        let rms = (e / Double(LightProbe.disc.count)).squareRoot(), R = old[0] / oldW[0], L = old[1] / oldW[1]
        worst = max(worst, rms)
        lines.append(String(format: "%@: light map error %.1f%% (pixel fit error %.1f%%) · the old single number would say %+.2f", name, rms * 100, f.resid * 100, (R - L) / (R + L)))
    }
    lines.append(String(format: "worst light map error %.1f%%", worst * 100))
    for l in lines { print(l) }
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    try? lines.joined(separator: "\n").write(toFile: outDir + "/lighttest.txt", atomically: true, encoding: .utf8)
    exit(worst < 0.08 ? 0 : 1)
}
