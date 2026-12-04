// Optional look (off by default; key N, or launch with --moge or MOGE=1): the surface direction of the face and shoulders from
// MoGe-2 (ViT-S, MIT code and weights, Core ML fp16), and the person lit by the room's lights as real lights in 3D.
//
// The model takes about 30 to 40 ms, so it runs on its own queue on a head-and-shoulders crop, every few frames, and never holds
// a frame. Each result is stamped with the head position of the frame it came from and moved to the head's position in the frame
// it is used on (Track.swift), the same way as the depth shape. Results are smoothed over time against flicker.
import CoreImage
import CoreML
import CoreVideo
import QuartzCore
import simd

/// One light of the set as the set camera sees it (metres: x right, y up, z towards the viewer).
struct Light3 {
    var v = SIMD3<Float>(0, 0, 1)      // a place (point and area lights) or a direction towards the light (sun)
    var placed = true
    var wrap: Float = 0.25             // how far the light reaches round a curved surface: a small bulb little, a big soft panel a lot
    var mean: Float = 0.5              // what a face at the head position gets from it, averaged over the directions a face shows the camera
}

/// h for one direction: 0 facing away, 1 facing the light.
func wrapLambert(_ n: SIMD3<Float>, _ l: SIMD3<Float>, _ wrap: Float) -> Float { max((simd_dot(n, simd_normalize(l)) + wrap) / (1 + wrap), 0) }

extension Stage {
    /// Read "lights3d" from set.json. Without it, the old two-number directions and the behind/in-front value give a direction only.
    func readLights3(_ json: [String: Any]?) {
        func vec(_ a: Any?) -> SIMD3<Float>? { (a as? [Double]).flatMap { $0.count == 3 ? SIMD3(Float($0[0]), Float($0[1]), Float($0[2])) : nil } }
        // a light with a place: a panel as wide as its distance lights well past the edge of a round surface; a bulb in a shade a little
        func placed(_ o: [String: Any], _ p: SIMD3<Float>, _ h: SIMD3<Float>) -> Light3 {
            let type = o["type"] as? String ?? "point", size = (o["size"] as? [Double])?.max() ?? (o["radius"] as? Double ?? 0.05)
            let far = simd_length(p - h), wrap = type == "point" ? 0.25 : min(max(Float(size) / max(far, 0.1) * 0.55, 0.2), 1.0)
            return Light3(v: type == "sun" ? simd_normalize(p) : p, placed: type != "sun", wrap: wrap)
        }
        var out: [Light3] = []
        if let l3 = json?["lights3d"] as? [String: Any], let h = vec(l3["head"]) {
            head3 = h
            for n in Stage.names {
                guard let o = l3[n] as? [String: Any], let p = vec(o["pos"]) else { out = []; break }
                out.append(placed(o, p, h))
            }
            lights3Source = out.isEmpty ? "" : "set.json lights3d"
        }
        if out.isEmpty {
            let width = (json?["head"] as? [Double]).flatMap { $0.count == 3 ? $0[2] : nil } ?? 0.1645
            head3 = SIMD3(0, 0.09, -Float(0.155 / (width * 2 * renderTangent)))
            for i in 0..<4 {
                let d = SIMD3<Float>(Float(dirs[i].x), Float(dirs[i].y), -Float(depth[i]))
                out.append(i == 3 || simd_length(d) < 0.05 ? Light3(v: SIMD3(0, 1, 0.1), placed: false, wrap: 1) : Light3(v: simd_normalize(d), placed: false, wrap: 0.3))
            }
            lights3Source = "directions only (set.json has no lights3d)"
        }
        // the suns: far away, so a direction is all there is
        for i in 0..<sunDirs.count {
            let dz = ((json?["suns"] as? [[String: Any]])?[i]["depth"] as? Double) ?? 0
            out.append(Light3(v: simd_normalize(SIMD3(Float(sunDirs[i].x), Float(sunDirs[i].y), -Float(dz))), placed: false, wrap: 0.1))
        }
        // the extra lights: a place when the set gives one ("pos", in the space of lights3d), else only the direction it comes from
        for x in extras {
            let d = SIMD3<Float>(Float(x.dir.x), Float(x.dir.y), -Float(x.depth))
            if let p = vec(x.spec["pos"]) { out.append(placed(x.spec, p, head3)) }
            else { out.append(simd_length(d) < 0.05 ? Light3(v: SIMD3(0, 1, 0.1), placed: false, wrap: 1) : Light3(v: simd_normalize(d), placed: false, wrap: Float(x.spec["wrap"] as? Double ?? 0.5))) }
        }
        // what a face gets from each light on average: the directions a face shows the camera, each counted by how much of the picture it fills
        for i in 0..<out.count {
            var s: Float = 0, c: Float = 0
            for a in 0..<24 { for b in 0..<24 {
                let x = (Float(a) + 0.5) / 12 - 1, y = (Float(b) + 0.5) / 12 - 1, r = x * x + y * y
                if r >= 1 { continue }
                s += wrapLambert(SIMD3(x, y, (1 - r).squareRoot()), out[i].placed ? out[i].v - head3 : out[i].v, out[i].wrap); c += 1
            } }
            out[i].mean = max(s / c, 0.02)
        }
        lights3 = out
        logLine("3D lights (\(lights3Source)): " + zip(lightNames, out).map { String(format: "%@ %@ %.2f %.2f %.2f wrap %.2f face mean %.2f", $0, $1.placed ? "at" : "from", $1.v.x, $1.v.y, $1.v.z, $1.wrap, $1.mean) }.joined(separator: " · "))
    }

    /// The person lit by the set's lights in 3D. N = the soft-silhouette facing (used where the model has no answer), normals = MoGe-2
    /// result already moved to this frame (premultiplied: rgb = (0.5 + 0.5 n) * a). Returns nil when the kernel is missing.
    func light3D(person pf: CIImage, facing N: CIImage, normals: CIImage?, tint: [CGFloat], side: [CGFloat], m: CGFloat, gain: CGFloat, k: CGFloat) -> CIImage? {
        guard let kern = light3Kernel, lights3.count >= 4 else { return nil }
        let sgn: Float = mirror ? -1 : 1
        // a set that turns its camera: the lights turn the other way in the camera's space
        let d = Float((tiltNow - tilt0) * .pi / 180), cs = cos(d), sn = sin(d)
        func seen(_ v: SIMD3<Float>) -> SIMD3<Float> { SIMD3(v.x * sgn, v.y * cs - v.z * sn, v.y * sn + v.z * cs) }
        // Each light gives the person the same total as before (its share of the light on the grey stand-in, in its colour); the normal only decides
        // WHERE on the person it lands. A light behind the person reaches the stand-in mostly by bounce, so only part of its share is treated as direct.
        var L: [CIVector] = [], C: [CIVector] = [], base = tint.map { Float($0) }
        var sunV = SIMD3<Float>(0, 0, 0), sunC = SIMD3<Float>(0, 0, 0), sunMean: Float = 0, sunW: Float = 0
        func strength(_ i: Int) -> SIMD3<Float> {
            let share = Float(w[i] * mean[i] / m), direct = min(lights3[i].mean / 0.5, 1).squareRoot()
            var c = SIMD3(Float(col[i][0]), Float(col[i][1]), Float(col[i][2])) * (share * direct * Float(strength3 * relight))
            c *= SIMD3(Float(wb[0] * realTint[0]), Float(wb[1] * realTint[1]), Float(wb[2] * realTint[2]))
            return c
        }
        func one(_ i: Int) -> (l: CIVector, c: CIVector) {
            var c = strength(i) / lights3[i].mean
            let top = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            if top > 0.5 { c *= 0.5 / top }                 // no single light may more than add half again: skin, not plastic
            for ch in 0..<3 { base[ch] -= c[ch] * lights3[i].mean }
            let v = seen(lights3[i].v)
            return (CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z), w: lights3[i].placed ? 1 : 0), CIVector(x: CGFloat(c.x), y: CGFloat(c.y), z: CGFloat(c.z), w: CGFloat(lights3[i].wrap)))
        }
        for i in 0..<4 { let s = one(i); L.append(s.l); C.append(s.c) }
        for i in 4..<min(x0, lights3.count) where w[i] > 0.001 {      // the suns that are up now, as one sun
            let c = strength(i), lum = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            sunV += lights3[i].v * lum; sunC += c; sunMean += lights3[i].mean * lum; sunW += lum
        }
        if sunW > 1e-5 {
            var c = sunC / (sunMean / sunW); let top = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            if top > 0.5 { c *= 0.5 / top }
            for ch in 0..<3 { base[ch] -= c[ch] * (sunMean / sunW) }
            let v = seen(simd_normalize(sunV))
            L.append(CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z), w: 0)); C.append(CIVector(x: CGFloat(c.x), y: CGFloat(c.y), z: CGFloat(c.z), w: 0.1))
        } else { L.append(CIVector(x: 0, y: 1, z: 0, w: 0)); C.append(CIVector(x: 0, y: 0, z: 0, w: 1)) }
        let hd = seen(head3), f = (W / 2) / renderTangent * framing.scale
        let nm = normals ?? CIImage(color: .clear)
        let cam = CIVector(x: W * (0.5 + framing.dx), y: H * (0.5 + framing.dy), z: f, w: CGFloat(-hd.z)), hv = CIVector(x: CGFloat(hd.x), y: CGFloat(hd.y), z: CGFloat(hd.z))
        // The extra lights that are on: the kernel has five places, so they are added up five at a time into a picture of their own, and the last
        // step takes that sum in with the others. Any number works; a set with no extra light on takes the one-step kernel, exactly as before.
        var sum: CIImage?
        let more = (x0..<min(w.count, lights3.count)).filter { w[$0] > 0.001 }
        if !more.isEmpty, let mk = light3MoreKernel, light3SumKernel != nil {
            let off = (l: CIVector(x: 0, y: 1, z: 0, w: 0), c: CIVector(x: 0, y: 0, z: 0, w: 1))
            for a in stride(from: 0, to: more.count, by: 5) {
                let five = (0..<5).map { a + $0 < more.count ? one(more[a + $0]) : off }
                sum = mk.apply(extent: ext, arguments: [N, nm, sum ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: ext)] + five.flatMap { [$0.l, $0.c] as [Any] } + [cam, hv, k])
            }
        }
        let bv = CIVector(x: CGFloat(base[0]), y: CGFloat(base[1]), z: CGFloat(base[2])), sv = CIVector(x: side[0], y: side[1], z: side[2])
        if let sum, let sk = light3SumKernel {
            return sk.apply(extent: ext, arguments: [pf, N, nm, sum, L[0], C[0], L[1], C[1], L[2], C[2], L[3], C[3], L[4], C[4], bv, sv, cam, hv, k, gain])
        }
        return kern.apply(extent: ext, arguments: [pf, N, nm, L[0], C[0], L[1], C[1], L[2], C[2], L[3], C[3], L[4], C[4], bv, sv, cam, hv, k, gain])
    }
}

// Every pixel of the person gets: its place in the room (its ray from the camera, at the person's distance), its surface direction, and from
// those the light each lamp sends to it. A lamp with a place lights the near side more than the far side; a sun lights all the same.
// The result multiplies the camera pixel and is held between 0.55 and 1.7, as the side light always was: the real skin stays, only its light moves.
let light3Kernel = CIColorKernel(source: """
vec3 one3(vec3 n, vec3 P, vec4 l, vec4 c, vec3 head) {
    vec3 d = l.xyz; float fall = 1.0;
    if (l.w > 0.5) { d = l.xyz - P; vec3 d0 = l.xyz - head; fall = clamp(dot(d0, d0) / max(dot(d, d), 0.01), 0.6, 1.6); }
    return c.rgb * max((dot(n, normalize(d)) + c.w) / (1.0 + c.w), 0.0) * fall;
}
kernel vec4 light3(__sample p, __sample s, __sample m, vec4 l0, vec4 c0, vec4 l1, vec4 c1, vec4 l2, vec4 c2, vec4 l3, vec4 c3, vec4 l4, vec4 c4, vec3 base, vec3 side, vec4 cam, vec3 head, float k, float gain) {
    vec2 d = destCoord();
    vec3 nf = vec3(s.r * 2.0 - 1.0, s.g * 2.0 - 1.0, 0.0); nf.z = sqrt(1.0 - min(dot(nf.xy, nf.xy), 0.96));
    vec3 nm = m.a > 0.002 ? (m.rgb / m.a) * 2.0 - 1.0 : nf;
    vec3 n = normalize(mix(nf, nm, clamp(m.a * k, 0.0, 1.0)));
    vec3 P = vec3((d.x - cam.x) / cam.z, (d.y - cam.y) / cam.z, -1.0) * cam.w;
    vec3 g = base + one3(n, P, l0, c0, head) + one3(n, P, l1, c1, head) + one3(n, P, l2, c2, head) + one3(n, P, l3, c3, head) + one3(n, P, l4, c4, head) + side * n.x;
    return vec4(p.rgb * clamp(g, 0.55, 1.7) * gain, p.a);
}
""")
// More lights than five. light3more: the light of up to five lights added to a running sum (a = the sum so far), not yet held to any range.
// light3sum: the kernel above with that sum taken in before the range is applied, so the result is the same as one kernel with every light in it.
private let light3Parts = """
vec3 one3(vec3 n, vec3 P, vec4 l, vec4 c, vec3 head) {
    vec3 d = l.xyz; float fall = 1.0;
    if (l.w > 0.5) { d = l.xyz - P; vec3 d0 = l.xyz - head; fall = clamp(dot(d0, d0) / max(dot(d, d), 0.01), 0.6, 1.6); }
    return c.rgb * max((dot(n, normalize(d)) + c.w) / (1.0 + c.w), 0.0) * fall;
}
"""
let light3MoreKernel = CIColorKernel(source: light3Parts + """
kernel vec4 light3more(__sample s, __sample m, __sample a, vec4 l0, vec4 c0, vec4 l1, vec4 c1, vec4 l2, vec4 c2, vec4 l3, vec4 c3, vec4 l4, vec4 c4, vec4 cam, vec3 head, float k) {
    vec2 d = destCoord();
    vec3 nf = vec3(s.r * 2.0 - 1.0, s.g * 2.0 - 1.0, 0.0); nf.z = sqrt(1.0 - min(dot(nf.xy, nf.xy), 0.96));
    vec3 nm = m.a > 0.002 ? (m.rgb / m.a) * 2.0 - 1.0 : nf;
    vec3 n = normalize(mix(nf, nm, clamp(m.a * k, 0.0, 1.0)));
    vec3 P = vec3((d.x - cam.x) / cam.z, (d.y - cam.y) / cam.z, -1.0) * cam.w;
    return vec4(a.rgb + one3(n, P, l0, c0, head) + one3(n, P, l1, c1, head) + one3(n, P, l2, c2, head) + one3(n, P, l3, c3, head) + one3(n, P, l4, c4, head), 1.0);
}
""")
let light3SumKernel = CIColorKernel(source: light3Parts + """
kernel vec4 light3sum(__sample p, __sample s, __sample m, __sample a, vec4 l0, vec4 c0, vec4 l1, vec4 c1, vec4 l2, vec4 c2, vec4 l3, vec4 c3, vec4 l4, vec4 c4, vec3 base, vec3 side, vec4 cam, vec3 head, float k, float gain) {
    vec2 d = destCoord();
    vec3 nf = vec3(s.r * 2.0 - 1.0, s.g * 2.0 - 1.0, 0.0); nf.z = sqrt(1.0 - min(dot(nf.xy, nf.xy), 0.96));
    vec3 nm = m.a > 0.002 ? (m.rgb / m.a) * 2.0 - 1.0 : nf;
    vec3 n = normalize(mix(nf, nm, clamp(m.a * k, 0.0, 1.0)));
    vec3 P = vec3((d.x - cam.x) / cam.z, (d.y - cam.y) / cam.z, -1.0) * cam.w;
    vec3 g = base + a.rgb + one3(n, P, l0, c0, head) + one3(n, P, l1, c1, head) + one3(n, P, l2, c2, head) + one3(n, P, l3, c3, head) + one3(n, P, l4, c4, head) + side * n.x;
    return vec4(p.rgb * clamp(g, 0.55, 1.7) * gain, p.a);
}
""")
let premulKernel = CIColorKernel(source: "kernel vec4 premul(__sample n, __sample m, __sample f) { float a = smoothstep(0.5, 0.97, m.r) * f.r; return vec4(n.rgb * a, a); }")

/// MoGe-2 normals of the head and shoulders, on a queue of their own.
final class MogeNormals {
    static let file = "moge2_vits_504x476_functions"
    private let depthOnly: Bool
    init(depthOnly: Bool = false) { self.depthOnly = depthOnly }
    static let nw = 504, nh = 476
    private let q = DispatchQueue(label: "moge", qos: .userInitiated)
    private var model: MLModel?, input: MLMultiArray?
    private var busy = false, loading = false
    private let lock = NSLock(), pool = BufPool(MogeNormals.nw, MogeNormals.nh)
    private var last: (im: CIImage, pose: HeadPose?, rect: CGRect)?
    private lazy var px = [Float](repeating: 0, count: MogeNormals.nw * MogeNormals.nh * 4)
    // The model queue serializes access. A call with one person never allocates this buffer.
    private var crossingPixels = [UInt8]()
    private static let crossingCodes = (0...255).map { Float16($0)/255 }
    private var feather: CIImage?
    var ms = 0.0, runs = 0, follow = true
    private(set) var state = "sin cargar"
    var ready: Bool { lock.lock(); defer { lock.unlock() }; return model != nil }

    /// Where the Core ML package is: MOGE_MODEL, or live3d/models next to the set's repo, or next to the app.
    static func find() -> URL? {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let e = ProcessInfo.processInfo.environment["MOGE_MODEL"] { let u = URL(fileURLWithPath: e); if fm.fileExists(atPath: u.path) { return u } }
        dirs.append(URL(fileURLWithPath: platesDir).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("live3d/models"))
        dirs.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("models"))
        dirs.append(URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("live3d/models"))
        for d in dirs { for e in ["mlmodelc", "mlpackage"] { let u = d.appendingPathComponent(file + "." + e); if fm.fileExists(atPath: u.path) { return u } } }
        return nil
    }

    /// Load the model (the first time it is compiled, which takes some seconds; the compiled copy is kept next to the package).
    func load(wait: Bool = false, then: ((Bool) -> Void)? = nil) {
        lock.lock(); let skip = loading || model != nil; if !skip { loading = true }; lock.unlock()
        if skip { then?(ready); return }
        let work = {
            let t0 = CACurrentMediaTime()
            var ok = false
            defer { self.lock.lock(); self.loading = false; self.lock.unlock(); then?(ok) }
            guard var url = MogeNormals.find() else { self.state = "falta el modelo"; logLine("moge: model not found (expected live3d/models/\(MogeNormals.file).mlpackage)"); return }
            do {
                if url.pathExtension == "mlpackage" {
                    let made = try MLModel.compileModel(at: url), keep = url.deletingPathExtension().appendingPathExtension("mlmodelc")
                    try? FileManager.default.removeItem(at: keep)
                    if (try? FileManager.default.moveItem(at: made, to: keep)) != nil { url = keep } else { url = made }
                }
                let cfg = MLModelConfiguration()
                cfg.functionName = self.depthOnly ? "depth" : "main"
                switch ProcessInfo.processInfo.environment["MOGE_UNITS"] ?? "gpu" { case "all": cfg.computeUnits = .all; case "ane": cfg.computeUnits = .cpuAndNeuralEngine; case "cpu": cfg.computeUnits = .cpuOnly; default: cfg.computeUnits = .cpuAndGPU }
                let m = try MLModel(contentsOf: url, configuration: cfg)
                let arr = try MLMultiArray(shape: [1, 3, NSNumber(value: MogeNormals.nh), NSNumber(value: MogeNormals.nw)], dataType: .float16)
                _ = try? m.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": arr]))        // warm up: the first run builds the GPU program
                self.lock.lock(); self.model = m; self.input = arr; self.lock.unlock()
                self.state = "listo"; ok = true
                logLine(String(format: "moge: model ready in %.1f s from %@", CACurrentMediaTime() - t0, url.path))
            } catch { self.state = "falló"; logLine("moge: load FAILED \(error)") }
        }
        if wait { q.sync(execute: work) } else { q.async(execute: work) }
    }

    func finishLoadingForCrossing() -> Bool {
        if ready { return true }
        q.sync {}
        return ready
    }

    func crossingDepth(_ camera: CVPixelBuffer, crop: CGRect) -> MLMultiArray? {
        q.sync { predictCrossing(camera, crop: crop) }
    }

    private func predictCrossing(_ camera: CVPixelBuffer, crop: CGRect) -> MLMultiArray? {
        guard let model, let input else { return nil }
        let w = Self.nw, h = Self.nh, count = w*h
        let raw = CIImage(cvPixelBuffer: camera)
        let frame = raw.transformed(by: .init(scaleX: W/raw.extent.width, y: H/raw.extent.height))
        let toModel = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
            .concatenating(.init(scaleX: CGFloat(w)/crop.width, y: CGFloat(h)/crop.height))
        if crossingPixels.isEmpty { crossingPixels = [UInt8](repeating: 0, count: count*4) }
        ciContext.render(frame.cropped(to: crop).transformed(by: toModel), toBitmap: &crossingPixels, rowBytes: w*4,
                         bounds: CGRect(x: 0,y: 0,width: w,height: h), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        crossingPixels.withUnsafeBufferPointer { src in
            Self.crossingCodes.withUnsafeBufferPointer { lut in
                input.withUnsafeMutableBytes { raw, _ in
                    let value = raw.bindMemory(to: Float16.self)
                    let c1 = count, c2 = 2 * count
                    for i in 0..<count {
                        let p = i * 4
                        value[i] = lut[Int(src[p])]
                        value[c1 + i] = lut[Int(src[p + 1])]
                        value[c2 + i] = lut[Int(src[p + 2])]
                    }
                }
            }
        }
        return (try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image":input])))?
            .featureValue(for: "points")?.multiArrayValue
    }

    /// frame: this camera frame at working size. mask: the person matte in a buffer of its own. pose: the head in this frame.
    func update(frame: CIImage, mask: CIImage, pose: HeadPose, done: @escaping (CIImage, HeadPose) -> Void) {
        guard pose.ok else { return }
        lock.lock(); let skip = busy || model == nil; if !skip { busy = true }; lock.unlock()
        if skip { return }
        q.async {
            defer { self.lock.lock(); self.busy = false; self.lock.unlock() }
            guard let model = self.model, let arr = self.input else { return }
            let t0 = CACurrentMediaTime(), nw = MogeNormals.nw, nh = MogeNormals.nh
            let ext = CGRect(x: 0, y: 0, width: W, height: H), out = CGRect(x: 0, y: 0, width: nw, height: nh)
            // head and shoulders: 3.2 heads wide, the head a little above the middle
            let cw = 3.2 * pose.w, chh = cw * CGFloat(nh) / CGFloat(nw)
            let rect = CGRect(x: pose.c.x - cw / 2, y: pose.c.y - 0.58 * chh, width: cw, height: chh)
            let toCrop = CGAffineTransform(translationX: -rect.minX, y: -rect.minY).concatenating(CGAffineTransform(scaleX: CGFloat(nw) / cw, y: CGFloat(nh) / chh))
            let crop = frame.cropped(to: ext).clampedToExtent().transformed(by: toCrop).cropped(to: out)
            ciContext.render(crop, toBitmap: &self.px, rowBytes: nw * 16, bounds: out, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            let n = nw * nh
            arr.withUnsafeMutableBytes { raw, _ in
                let p = raw.bindMemory(to: Float16.self)
                self.px.withUnsafeBufferPointer { s in
                    for i in 0..<n { p[i] = Float16(min(max(s[i * 4], 0), 1)); p[n + i] = Float16(min(max(s[i * 4 + 1], 0), 1)); p[2 * n + i] = Float16(min(max(s[i * 4 + 2], 0), 1)) }
                }
            }
            guard let res = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": arr])), let nrm = res.featureValue(for: "normal")?.multiArrayValue, nrm.count == n * 3 else { return }
            // the model's camera is x right, y down, z forward; here: x right, y up, z towards the viewer. Stored as 0.5 + 0.5 n.
            nrm.withUnsafeBytes { raw in
                if nrm.dataType == .float16 {
                    let s = raw.bindMemory(to: Float16.self)
                    for i in 0..<n { self.px[i * 4] = 0.5 + 0.5 * Float(s[i * 3]); self.px[i * 4 + 1] = 0.5 - 0.5 * Float(s[i * 3 + 1]); self.px[i * 4 + 2] = 0.5 - 0.5 * Float(s[i * 3 + 2]); self.px[i * 4 + 3] = 1 }
                } else {
                    let s = raw.bindMemory(to: Float32.self)
                    for i in 0..<n { self.px[i * 4] = 0.5 + 0.5 * s[i * 3]; self.px[i * 4 + 1] = 0.5 - 0.5 * s[i * 3 + 1]; self.px[i * 4 + 2] = 0.5 - 0.5 * s[i * 3 + 2]; self.px[i * 4 + 3] = 1 }
                }
            }
            let data = self.px.withUnsafeBufferPointer { Data(buffer: $0) }
            var im = CIImage(bitmapData: data, bytesPerRow: nw * 16, size: CGSize(width: nw, height: nh), format: .RGBAf, colorSpace: nil)
                .clampedToExtent().applyingGaussianBlur(sigma: 1.5).cropped(to: out)             // pores and stubble are not shape
            // only on the person, and fading out towards the sides of the crop so there is no seam where the model's answer ends
            if self.feather == nil {
                self.feather = CIImage(color: .white).cropped(to: out.insetBy(dx: 26, dy: 26)).composited(over: CIImage(color: .black)).applyingGaussianBlur(sigma: 10).cropped(to: out)
            }
            // the answer fades in over the first centimetre inside the outline: when the head turns faster than the model answers, the old outline
            // is then a soft change to the silhouette shading, never a line across the face
            let mk = mask.cropped(to: ext).clampedToExtent().transformed(by: toCrop).applyingGaussianBlur(sigma: 9).cropped(to: out)
            guard let pk = premulKernel, let pre = pk.apply(extent: out, arguments: [im, mk, self.feather!]) else { return }
            im = pre
            if let l = self.last {       // against flicker: half of the result before, brought to where the head is now; less of it the further the head went
                let mv = self.follow ? HeadPose.move(from: l.pose, to: pose) : (t: CGAffineTransform.identity, far: 0)
                let fromOld = CGAffineTransform(scaleX: l.rect.width / CGFloat(nw), y: l.rect.height / CGFloat(nh)).concatenating(CGAffineTransform(translationX: l.rect.minX, y: l.rect.minY))
                let prev = l.im.transformed(by: fromOld.concatenating(mv.t).concatenating(toCrop))
                let keep = 0.5 * Double(1 - smooth(0.08, 0.5, mv.far))
                let both = prev.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": im, "inputTime": 1 - keep]).cropped(to: out)
                im = both
            }
            guard let kept = self.pool.keep(im, out, nil) else { return }
            self.last = (kept, pose, rect)
            self.ms += ((CACurrentMediaTime() - t0) * 1000 - self.ms) * (self.runs == 0 ? 1 : 0.2); self.runs += 1
            done(kept.transformed(by: toCrop.inverted()), pose)
        }
    }
}

// ---------- Which way is up, from the picture alone (for cameras without a tilt sensor: an iPhone, a webcam on a monitor).
// The same model gives the surface direction of the real room behind the person. Rooms are made of walls (direction level) and floor, ceiling, table tops
// (direction straight up or down). The camera's tilt and roll are the ones for which most of the background is one or the other.
// Angles in degrees: pitch + = the camera looks up; roll + = the picture shows the room turned clockwise. agree = share of the background that fits (0-1).
extension MogeNormals {
    func gravity(frame: CIImage, mask: CIImage, done: @escaping (_ pitch: Double, _ roll: Double, _ agree: Double) -> Void) {
        lock.lock(); let skip = busy || model == nil; if !skip { busy = true }; lock.unlock()
        if skip { return }
        q.async {
            defer { self.lock.lock(); self.busy = false; self.lock.unlock() }
            guard let model = self.model, let arr = self.input else { return }
            let nw = MogeNormals.nw, nh = MogeNormals.nh, n = nw * nh, out = CGRect(x: 0, y: 0, width: nw, height: nh)
            let cw = H * CGFloat(nw) / CGFloat(nh), rect = CGRect(x: (W - cw) / 2, y: 0, width: cw, height: H)       // the middle of the frame, full height
            let toCrop = CGAffineTransform(translationX: -rect.minX, y: -rect.minY).concatenating(CGAffineTransform(scaleX: CGFloat(nw) / cw, y: CGFloat(nh) / H))
            var rgb = [Float](repeating: 0, count: n * 4), mk = [Float](repeating: 0, count: n * 4)
            ciContext.render(frame.transformed(by: toCrop).cropped(to: out), toBitmap: &rgb, rowBytes: nw * 16, bounds: out, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            ciContext.render(mask.transformed(by: toCrop).applyingGaussianBlur(sigma: 6).cropped(to: out), toBitmap: &mk, rowBytes: nw * 16, bounds: out, format: .RGBAf, colorSpace: nil)
            arr.withUnsafeMutableBytes { raw, _ in
                let p = raw.bindMemory(to: Float16.self)
                for i in 0..<n { p[i] = Float16(min(max(rgb[i * 4], 0), 1)); p[n + i] = Float16(min(max(rgb[i * 4 + 1], 0), 1)); p[2 * n + i] = Float16(min(max(rgb[i * 4 + 2], 0), 1)) }
            }
            guard let res = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": arr])), let nrm = res.featureValue(for: "normal")?.multiArrayValue, nrm.count == n * 3 else { return }
            // background only, one pixel in 25. Model space: x right, y down, z forward.
            var ns: [SIMD3<Float>] = []
            nrm.withUnsafeBytes { raw in
                let f16 = nrm.dataType == .float16, a = raw.bindMemory(to: Float16.self), b = raw.bindMemory(to: Float32.self)
                for y in stride(from: 8, to: nh - 8, by: 5) { for x in stride(from: 8, to: nw - 8, by: 5) {
                    let i = y * nw + x; guard mk[i * 4] < 0.03 else { continue }
                    let v = f16 ? SIMD3<Float>(Float(a[i * 3]), Float(a[i * 3 + 1]), Float(a[i * 3 + 2])) : SIMD3<Float>(b[i * 3], b[i * 3 + 1], b[i * 3 + 2])
                    let l = simd_length(v); if l > 0.5 { ns.append(v / l) }
                } }
            }
            guard ns.count > 400 else { return }
            func score(_ p: Double, _ r: Double) -> Int {
                let cp = cos(p * .pi / 180), up = SIMD3<Float>(Float(sin(r * .pi / 180) * cp), Float(-cos(r * .pi / 180) * cp), Float(sin(p * .pi / 180)))
                var k = 0; for v in ns { let d = abs(simd_dot(v, up)); if d < 0.10 || d > 0.985 { k += 1 } }; return k
            }
            var best = (k: -1, p: 0.0, r: 0.0)
            for p in stride(from: -40.0, through: 40, by: 2) { for r in stride(from: -14.0, through: 14, by: 2) { let k = score(p, r); if k > best.k { best = (k, p, r) } } }
            let c = best
            for p in stride(from: c.p - 2, through: c.p + 2, by: 0.5) { for r in stride(from: c.r - 2, through: c.r + 2, by: 0.5) { let k = score(p, r); if k > best.k { best = (k, p, r) } } }
            done(best.p, best.r, Double(best.k) / Double(ns.count))
        }
    }
}
