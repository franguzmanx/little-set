// The room of a set as relightable Gaussian splats, drawn live as the background (flag --splat <room.lroom>, key G).
// The file comes from experiments/live-room-splat: one colour set per light, so any light mix is a weighted sum in the vertex shader.
// Only the background SOURCE changes: Stage.compose gives this class the same per-light gains (exposure included) the plates get,
// and everything after it (white balance, blur, grain, the person, the foreground) is the same code for both sources.
//
// Renderer: RelightSplatter, the patched copy of MetalSplatter (MIT) in experiments/live-room-splat/viewer, used from there.
//
//   LiveSplat <set> <out> roomtest --splat <room.lroom>      test bench, no camera and no person: stills of both sources for the same gains
import Foundation
import QuartzCore
import Metal
import CoreImage
import simd
import RelightSplatter

// the finished splat picture: negative light (the fit allows it per splat) is cut at zero, and it is opaque like a plate
private let roomKernel = CIColorKernel(source: "kernel vec4 room(__sample s) { return vec4(max(s.rgb, 0.0), 1.0); }")

final class SplatRoom {
    struct Mix: Decodable { let name: String; let w: [Float] }
    struct Head: Decodable {
        let mixes: [Mix]
        let n: Int; let lights: [String]; let k: Int; let cov_scale: Float; let center: [Float]; let half: [Float]
        let tilt: [Float]; let yaw: [Float]; let hfov: Float
    }
    let head: Head, file: String
    /// Lights the set's own render had on that the app has no plate for: in the plates their light is inside the "window" pass
    /// (b05: the afternoon sun, sun2). These lights follow the window's gain. How strong: measured against the plates and written in
    /// <room>.match.json ({"with_window": {"sun2": 1.36}}); without that file, as the room file's "day" mix has them.
    let withWindow: [String: Float]
    private(set) var matchSource = "the room file's day mix"
    private let device: MTLDevice, queue: MTLCommandQueue, renderer: RelightSplatter.SplatRenderer
    private var hdr: [MTLTexture] = [], depth: MTLTexture
    private var turn = 0                                   // three pictures in turn: one drawn later (a proof picture) still reads its own frame
    private let lock = NSLock()
    private var sorts = 0, sortsAtMove = 0, lastTilt: Float = .nan
    /// The picture last drawn has the splats in the right order for its camera (the depth sort runs behind, about 22 ms): only then may it be kept.
    private(set) var settled = false
    var ms = 0.0, misses = 0
    /// The webcam sits in the lid, about this far from the hinge (a guess for a 14 inch MacBook, not measured): tilting the lid also moves it.
    static let lidLength: Float = 0.21
    /// The pose the plates were rendered from (held-out view "test_ref" of the experiment): the centre of the camera box, this many degrees up.
    let setTilt: Float
    private let projectionX: Float

    init?(path: String, setTilt: Float, viewTangent: Float) {
        self.setTilt = setTilt; projectionX = 1 / viewTangent; file = (path as NSString).lastPathComponent
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe), d.count > 16, String(decoding: d.prefix(6), as: UTF8.self) == "LROOM1" else { logLine("splat room: \(path) is not a room file"); return nil }
        let headLen = Int(d.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) })
        guard d.count > 16 + headLen, let h = try? JSONDecoder().decode(Head.self, from: d.subdata(in: 16..<16 + headLen)) else { logLine("splat room: bad header"); return nil }
        head = h
        var extra: [String: Float] = [:]
        if let day = h.mixes.first(where: { $0.name == "day" }), let wi = h.lights.firstIndex(of: "window"), day.w.count == h.lights.count, day.w[wi] > 0 {
            let k = ProcessInfo.processInfo.environment["SPLAT_SUN"].flatMap { Float($0) } ?? 1          // SPLAT_SUN=0: test switch, the window light alone
            for (i, l) in h.lights.enumerated() where !Stage.names.contains(l) && day.w[i] > 0 { extra[l] = k * day.w[i] / day.w[wi] }
        }
        struct Match: Decodable { let with_window: [String: Float] }
        if let md = try? Data(contentsOf: URL(fileURLWithPath: (path as NSString).deletingPathExtension + ".match.json")), let m = try? JSONDecoder().decode(Match.self, from: md) {
            let k = ProcessInfo.processInfo.environment["SPLAT_SUN"].flatMap { Float($0) } ?? 1
            extra = m.with_window.mapValues { $0 * k }; matchSource = "measured against the plates (match.json)"
        }
        withWindow = extra
        let N = h.n, G = h.lights.count, K = h.k
        let offPos = 16 + headLen, offCov = offPos + N * 12, offOpa = offCov + N * 12, offCol = offOpa + N * 2 + (4 - (N * 2) % 4) % 4
        guard d.count == offCol + N * G * K * 3 * 2 else { logLine("splat room: file size does not match its header"); return nil }
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(),
              let r = try? RelightSplatter.SplatRenderer(device: dev, colorFormat: .rgba16Float, depthFormat: .depth32Float, sampleCount: 1, maxViewCount: 1, maxSimultaneousRenders: 3,
                                                         highQualityDepth: true, clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)) else { logLine("splat room: no renderer"); return nil }
        device = dev; queue = q; renderer = r
        func tex(_ f: MTLPixelFormat) -> MTLTexture? {
            let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: Int(W), height: Int(H), mipmapped: false); t.usage = [.renderTarget, .shaderRead]; t.storageMode = .private
            return dev.makeTexture(descriptor: t)
        }
        guard let dp = tex(.depth32Float) else { return nil }
        depth = dp
        for _ in 0..<3 { guard let t = tex(.rgba16Float) else { return nil }; hdr.append(t) }
        guard let splats = try? MetalBuffer<EncodedSplatPoint>(device: dev, capacity: N), let colours = try? MetalBuffer<Float16>(device: dev, capacity: N * G * K * 3) else { return nil }
        splats.count = N; colours.count = N * G * K * 3
        d.withUnsafeBytes { raw in
            let pos = raw.baseAddress!.advanced(by: offPos).assumingMemoryBound(to: Float.self)
            let cov = raw.baseAddress!.advanced(by: offCov).assumingMemoryBound(to: Float16.self)
            let opa = raw.baseAddress!.advanced(by: offOpa).assumingMemoryBound(to: Float16.self)
            for i in 0..<N {
                splats.values[i] = EncodedSplatPoint(position: SIMD3(pos[i * 3], pos[i * 3 + 1], pos[i * 3 + 2]), opacity: opa[i],
                                                     cov: (cov[i * 6], cov[i * 6 + 1], cov[i * 6 + 2], cov[i * 6 + 3], cov[i * 6 + 4], cov[i * 6 + 5]))
            }
            memcpy(colours.values, raw.baseAddress!.advanced(by: offCol), N * G * K * 3 * 2)
        }
        // the colour buffer has the file's own layout (lights x coefficients), so the chunk keeps the file's order
        let chunk = SplatChunk(splats: splats, shCoefficients: colours, shDegree: .sh1)
        let sem = DispatchSemaphore(value: 0)
        Task.detached { _ = await r.addChunk(chunk, sortByLocality: false); sem.signal() }
        sem.wait()
        r.coefsPerLight = K; r.covScale = h.cov_scale; r.boxCenter = SIMD3(h.center[0], h.center[1], h.center[2])
        r.onSortComplete = { [weak self] _ in guard let s = self else { return }; s.lock.lock(); s.sorts += 1; s.lock.unlock() }
    }

    func clamp(tilt: CGFloat) -> CGFloat { min(max(tilt, CGFloat(head.tilt[0])), CGFloat(head.tilt[1])) }

    /// Blender convention: world Z up, the camera looks down its -Z. The camera turns about the laptop's hinge, as the real one does,
    /// and stays inside the box the splat was trained for.
    private func cameraToWorld(tilt: Float) -> simd_float4x4 {
        let a = tilt * .pi / 180, a0 = setTilt * .pi / 180, L = SplatRoom.lidLength
        var p = SIMD3(head.center[0], head.center[1] + L * (sinf(a) - sinf(a0)), head.center[2] + L * (cosf(a) - cosf(a0)))
        for i in 0..<3 { p[i] = min(max(p[i], head.center[i] - head.half[i]), head.center[i] + head.half[i]) }
        var m = simd_float4x4(simd_quatf(angle: (90 + tilt) * .pi / 180, axis: SIMD3(1, 0, 0)))
        m.columns.3 = SIMD4(p, 1); return m
    }

    /// The room for these lights, scene-linear like the sum of the plates. gains: light name -> gain, exposure included (the factor its plate gets).
    /// The projection matches the set's authored view. Nil when the renderer could not draw this frame.
    func render(gains: [String: CGFloat], tilt: CGFloat, crop: CGAffineTransform = .identity) -> CIImage? {
        let t0 = CACurrentMediaTime(), t = Float(clamp(tilt: tilt))
        lock.lock(); let done = sorts; lock.unlock()
        if t != lastTilt { lastTilt = t; sortsAtMove = done; settled = false }
        guard renderer.isReadyToRender, let cb = queue.makeCommandBuffer() else { misses += 1; return nil }
        renderer.lightWeights = head.lights.map { l in gains[l].map { Float($0) } ?? (withWindow[l] ?? 0) * Float(gains["window"] ?? 0) }
        let xs = projectionX, ys = xs * Float(W / H), n: Float = 0.05, f: Float = 200, zs = f / (n - f)
        // Apply the digital crop in clip space before rasterizing splats.
        let xShift = Float(crop.a - 1 + 2*crop.tx/W), yShift = Float(crop.d - 1 + 2*crop.ty/H)
        let proj = simd_float4x4(columns: (SIMD4(xs*Float(crop.a), 0, 0, 0), SIMD4(0, ys*Float(crop.d), 0, 0), SIMD4(-xShift, -yShift, zs, -1), SIMD4(0, 0, zs * n, 0)))
        let vp = RelightSplatter.SplatRenderer.ViewportDescriptor(viewport: MTLViewport(originX: 0, originY: 0, width: Double(W), height: Double(H), znear: 0, zfar: 1),
                                                                  projectionMatrix: proj, viewMatrix: cameraToWorld(tilt: t).inverse, screenSize: SIMD2(Int(W), Int(H)))
        turn = (turn + 1) % hdr.count
        let target = hdr[turn]
        guard let ok = try? renderer.render(viewports: [vp], colorTexture: target, colorStoreAction: .store, depthTexture: depth, rasterizationRateMap: nil, renderTargetArrayLength: 0, to: cb), ok
        else { cb.commit(); misses += 1; return nil }
        cb.commit(); cb.waitUntilCompleted()
        // one sort may have been running for the pose before; the second one since the camera stopped is for this pose
        if done >= sortsAtMove + 2 { settled = true }
        ms += ((CACurrentMediaTime() - t0) * 1000 - ms) * 0.1
        guard let im = CIImage(mtlTexture: target, options: [.colorSpace: NSNull()])?.oriented(.downMirrored) else { return nil }
        let ext = CGRect(x: 0, y: 0, width: W, height: H)
        return roomKernel?.apply(extent: ext, arguments: [im]) ?? im
    }
}

/// --splat <room.lroom>: gives the set its splat room. --splat-on starts with it shown (for tests); otherwise the plates show until G is pressed.
func attachSplatRoom(_ st: Stage) {
    guard let p = splatPath else { return }
    guard let rm = SplatRoom(path: p, setTilt: Float(st.tilt0), viewTangent: Float(st.renderTangent)) else { logLine("ROOM: plates only, the splat room did not load (\(p))"); return }
    st.splat = rm
    logLine("splat room loaded: \(rm.file), \(rm.head.n) splats, lights \(rm.head.lights), camera tilt \(rm.head.tilt[0]) to \(rm.head.tilt[1]) degrees, set camera at \(st.tilt0), lights that follow the window gain \(rm.withWindow), \(rm.matchSource)")
    st.setRoom(splat: flags.contains("--splat-on"))
}

// ---------- test bench: both sources for the same gains, no camera and no person
func runRoomTest() -> Never {
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    guard let st = Stage(dir: platesDir) else { print("roomtest: \(platesDir) is not a set"); exit(2) }
    attachSplatRoom(st)
    guard st.splat != nil else { print("roomtest: needs --splat <room.lroom>"); exit(2) }
    let ext = CGRect(x: 0, y: 0, width: W, height: H), srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: ext)      // an empty frame and an empty matte: nobody in front of the camera
    // the four lights as the app sets them: all on (day), the lamp alone, dusk as the clock schedules it, and each other light alone
    let cases: [(String, [CGFloat])] = [("day", [1, 0.7, 0.9, 1]), ("lamp", [0, 0, 0.9, 0]), ("dusk", [0.04, 0, 0.9, 0.5]), ("window", [1, 0, 0, 0]), ("key", [0, 0.7, 0, 0]), ("ambient", [0, 0, 0, 1])]
    var tilts: [CGFloat] = [st.tilt0]
    if let t = ProcessInfo.processInfo.environment["ROOMTEST_TILTS"] { tilts += t.split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) } }
    for (name, v) in cases {
        for splat in [false, true] {
            for tilt in (splat && name == "day" ? tilts : [st.tilt0]) {
                st.manual(v); st.setRoom(splat: splat)
                if splat { st.lidAngle = st.lidRef + (tilt - st.tilt0) }                 // as if the lid had been moved after the switch
                var out = black, n = 0
                st.heldFrames = 0
                while st.heldFrames < 2, n < 600 { out = st.compose(frame: black, mask: black, people: black); n += 1; if splat { usleep(8000) } }      // until the lights settled and the room is kept
                let tag = name + (splat ? "_splat" : "_plates") + (tilt == st.tilt0 ? "" : String(format: "_tilt%02.0f", tilt))
                guard let sharp = st.lastSharp else { continue }
                // the set before blur and grain, scene-linear with exposure and white balance: the one picture that differs between the two sources
                var px = [Float](repeating: 0, count: Int(W * H) * 4)
                ciContext.render(sharp, toBitmap: &px, rowBytes: Int(W) * 16, bounds: ext, format: .RGBAf, colorSpace: linearSpace)
                try? px.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(tag + ".f32"))
                try? ciContext.writePNGRepresentation(of: out, to: URL(fileURLWithPath: outDir).appendingPathComponent(tag + ".png"), format: .RGBA8, colorSpace: srgb, options: [:])
                print("roomtest: \(tag) after \(n) frames, gains \(st.w.map { String(format: "%.2f", $0) }), splat \(String(format: "%.1f", st.splat?.ms ?? 0)) ms, misses \(st.splat?.misses ?? 0)")
            }
        }
    }
    exit(0)
}
