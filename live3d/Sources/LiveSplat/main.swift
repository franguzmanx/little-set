// Live prototype: the background re-matches the real room light several times per second.
// Apple frameworks only: AVFoundation (camera), Vision (person matte), Core Image (GPU compositing).
//
// Keys: 1-9 choose set · L lens · space Original/Matched · A adaptive on/off · Q quit
import AppKit
import AVFoundation
import Vision
import CoreImage
import CoreImage.CIFilterBuiltins
import SceneKit
import Metal
import MetalSplatter
import SplatIO
import simd
import CoreML
import LittleSetAccount

private let appOpenedAt = CACurrentMediaTime()
let flags = Set(CommandLine.arguments.filter { $0.hasPrefix("--") })
// --splat <room.lroom>: the same room as Gaussian splats (SplatRoom.swift). Its path is the flag's value, not a positional argument.
let splatAt = CommandLine.arguments.firstIndex(of: "--splat").flatMap { $0 + 1 < CommandLine.arguments.count ? $0 + 1 : nil }
let splatPath = splatAt.map { CommandLine.arguments[$0] }
let benchPictures = ProcessInfo.processInfo.environment["BENCH"] == "1"
let args = CommandLine.arguments.enumerated().filter { !$0.element.hasPrefix("--") && !$0.element.hasPrefix("-psn") && $0.offset != splatAt }.map { $0.element }
let bundledRooms = Bundle.main.resourceURL?.appendingPathComponent("Rooms", isDirectory: true)
let isPackagedApp = bundledRooms.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
/// Official signed Little Set builds only (used to isolate official purchase checks, Sparkle updates,
/// and littleset.com telemetry/feedback from local source builds and third-party forks).
let buildPolicy = BuildPolicy(isPackagedApp: isPackagedApp, bundleIdentifier: Bundle.main.bundleIdentifier)
let isOfficialBuild = buildPolicy.isOfficialBuild
let specifiedSet = args.count > 1 ? URL(fileURLWithPath: args[1]).standardizedFileURL : nil
// Finder and the command line can start with different working directories.
let developmentRooms = [Bundle.main.bundleURL, URL(fileURLWithPath: FileManager.default.currentDirectoryPath)]
    .compactMap { RoomCatalog.developmentPlaces(from: $0) }.first
let defaultRoomMaker: any RoomMaker = {
    let env = ProcessInfo.processInfo.environment
    let info = Bundle.main.infoDictionary
    let apiBase = RemoteRoomMaker.Configuration.resolvedAPIBase(environment: env, infoDictionary: info)
    let extraHeaders = RemoteRoomMaker.Configuration.resolvedExtraHeaders(infoDictionary: info)
    let remote = RemoteRoomMaker.Configuration(
        apiBase: apiBase,
        extraHeaders: extraHeaders,
        roomsDirectory: RoomCatalog.userRoomsURL,
        accountState: {
            await MainActor.run {
                let account = AppAccount.shared
                return RemoteRoomAccountState(
                    plan: account.plan,
                    signedPlanToken: account.signedPlanToken,
                    owner: account.claims?.sub
                )
            }
        },
        roomToken: { rejected in try await AppAccount.shared.roomToken(replacing: rejected) }
    )
    if isOfficialBuild { return RemoteRoomMaker(configuration: remote) }
    return RoomMakerFactory.makeDefault(environment: env, remote: remote)
}()
let userRooms = (defaultRoomMaker as? LocalScriptRoomMaker)?.configuration.output ?? RoomCatalog.userRoomsURL
func discoverInstalledRooms() -> [RoomInfo] {
    RoomCatalog.discover(bundled: bundledRooms, user: UIShot.active ? nil : userRooms, development: developmentRooms, explicit: specifiedSet, packaged: isPackagedApp)
}
// The downloaded app lists its bundled rooms plus custom rooms in ~/Library/Application Support/Little Set/Rooms.
// A checkout holds many experiments in places/: list the named ones, user rooms, and the one asked for.
let installedRooms = discoverInstalledRooms()
let startupRoom = RoomCatalog.selected(in: installedRooms, defaults: .standard)
let platesDir = specifiedSet?.path ?? startupRoom?.directory?.path ?? "places/b12_it20"
// Exercise the shipping gates without opening the live log, account store, camera or extension.
if DistributionCheck.requested {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        print("bundle=\(buildPolicy.bundleIdentifier ?? "none") isPackagedApp=\(isPackagedApp) isOfficialBuild=\(isOfficialBuild)")
        let camera = VirtualCam()
        let signedOut = AccountService(config: .littleSet, store: InMemoryStore(), browser: SystemAuthorizationBrowser())
        AppAccount.bindCallCamera(camera, account: signedOut) {}
        print("signedIn=\(signedOut.isSignedIn) callCameraOverride=\(AppAccount.callCameraOverride)")
        print("account: call camera \(camera.unlocked ? "unlocked" : "locked")")
        let updater = AppUpdater.shared
        updater.startIfEligible()
        print("AppUpdater: Sparkle enabled=\(updater.available) automatic=\(updater.available && updater.automaticallyChecksForUpdates)")
    }
    exit(0)
}
let outDir = args.count > 2 ? args[2] : ProcessInfo.processInfo.environment["LIVE_OUT"] ?? {
    // No folder given (a double click): live.log goes to ~/Library/Logs/Little Set, never into the bundle or a repo.
    // One older log is kept, so the file cannot grow without end.
    let fm = FileManager.default
    let logs = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Little Set", isDirectory: true)
    try? fm.createDirectory(at: logs, withIntermediateDirectories: true)
    let log = logs.appendingPathComponent("live.log"), old = logs.appendingPathComponent("live.1.log")
    if let size = (try? fm.attributesOfItem(atPath: log.path))?[.size] as? Int, size > 8_000_000 {
        try? fm.removeItem(at: old); try? fm.moveItem(at: log, to: old)
    }
    return logs.path
}()

// Apply the CLI policy before creating any Core Image or AppKit resources.
let mode = args.count > 3 ? args[3] : nil
let benchModes: Set<String> = ["clip", "synth", "stagetest", "photometry-check", "cameras", "lighttest", "roomtest"]
// The live look the installer launches with (tools/install-live.py: CAM_BLOOM=0 CAM_VEIL=0) is the default of the live app, so a
// double click gives the same picture. A value set in the environment still wins. The test benches keep their own switches.
let liveOutput = mode.map { !benchModes.contains($0) } ?? true
if liveOutput { setenv("CAM_BLOOM", "0", 0); setenv("CAM_VEIL", "0", 0) }
if let mode, benchModes.contains(mode) || flags.contains("--headless") {
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    guard application.activationPolicy() == .prohibited else {
        fputs("Unable to run this check without a user interface.\n", stderr)
        exit(2)
    }
    guard benchModes.contains(mode) else { fputs("Unknown headless check.\n", stderr); exit(2) }
    if ["clip", "synth", "stagetest", "photometry-check"].contains(mode), args.count < 5 {
        fputs("Missing input for headless check.\n", stderr)
        exit(2)
    }
} else if flags.contains("--headless") {
    fputs("Missing headless check.\n", stderr)
    exit(2)
}
guard let replaySize = ReplaySize.resolve(args, live: liveOutput) else {
    fputs("clip: choose one size=1280x720 or size=1920x1080\n", stderr)
    exit(2)
}
let W = replaySize.dimensions.width, H = replaySize.dimensions.height
let pixelScale = replaySize.pixelScale
let GW = 64, GH = 36                      // measurement grid
let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB)!
let ciContext = CIContext(options: [.workingColorSpace: linearSpace])

private let logLock = NSLock()
private var logHandle: FileHandle?
private var logPath = ""
/// One line into live.log. Called from many queues (camera, frames, clip writer, main): one at a time, so no line overwrites another.
func logLine(_ s: String) {
    if DistributionCheck.requested { print(s); return }
    logLock.lock(); defer { logLock.unlock() }
    let path = URL(fileURLWithPath: outDir).appendingPathComponent("live.log").path
    if logHandle == nil || logPath != path {
        try? logHandle?.close()
        logHandle = nil
        logPath = path
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile()
            logHandle = h
        }
    }
    let line = s + "\n"
    if let data = line.data(using: .utf8) {
        if let h = logHandle {
            h.write(data)
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

/// Least squares for a small system (normal equations + Gaussian elimination).
func solve(_ A: [[Double]], _ b: [Double]) -> [Double]? {
    let n = b.count
    var m = A, v = b
    for i in 0..<n {
        var p = i
        for r in i+1..<n where abs(m[r][i]) > abs(m[p][i]) { p = r }
        if abs(m[p][i]) < 1e-9 { return nil }
        m.swapAt(i, p); v.swapAt(i, p)
        for r in i+1..<n {
            let f = m[r][i] / m[i][i]
            for c in i..<n { m[r][c] -= f * m[i][c] }
            v[r] -= f * v[i]
        }
    }
    var x = [Double](repeating: 0, count: n)
    for i in stride(from: n-1, through: 0, by: -1) {
        var s = v[i]
        for c in i+1..<n { s -= m[i][c] * x[c] }
        x[i] = s / m[i][i]
    }
    return x
}

func basis(_ x: Double, _ y: Double) -> [Double] { [1, x, y, x*y, x*x, y*y] }

func median(_ a: [Float]) -> Float { a.isEmpty ? 0 : a.sorted()[a.count / 2] }

/// Render an image into a GWxGH linear float grid.
func grid(_ image: CIImage) -> [Float] {
    let s = image.transformed(by: CGAffineTransform(scaleX: CGFloat(GW) / image.extent.width, y: CGFloat(GH) / image.extent.height))
    var buf = [Float](repeating: 0, count: GW * GH * 4)
    ciContext.render(s, toBitmap: &buf, rowBytes: GW * 16, bounds: CGRect(x: 0, y: 0, width: GW, height: GH), format: .RGBAf, colorSpace: linearSpace)
    return buf
}

struct Plate {
    let name: String
    let images: [CIImage]       // one cached image per lens (webcam, phone portrait, 85mm)
    let glow: CIImage           // very soft version, used as light spilling onto the person's edge
    let wall: [Float]           // linear RGB of the plate's wall
    // Living set: the same set with its lamps off (<name>.off.png), and the light those lamps add
    // (on minus off, very soft). The app mixes both states live and puts the lamp light on the person.
    var off: [CIImage]? = nil
    var light: CIImage? = nil
    var near: CIImage? = nil    // depth map (white = near): where the person's shadow can fall
    var hot: CGPoint? = nil     // where the set's main light is (0-1, y from the top): touch it to switch it
}

func loadPlate(_ url: URL) -> Plate? {
    guard var im = CIImage(contentsOf: url) else { return nil }
    // Deep plates are wide shots: zoom in so the room scale fits a head-and-shoulders frame.
    let n = url.lastPathComponent
    let zoom: CGFloat = n.contains("deep") ? 1.45 : n.contains("loft") ? 1.6 : 1.0
    let sc = max(W / im.extent.width, H / im.extent.height) * zoom
    im = im.transformed(by: CGAffineTransform(scaleX: sc, y: sc))
    let x0 = (im.extent.width - W) / 2
    let y0 = n.contains("deep") ? im.extent.height - H : (im.extent.height - H) / 2
    im = im.cropped(to: CGRect(x: x0, y: y0, width: W, height: H)).transformed(by: CGAffineTransform(translationX: -x0, y: -y0))
    let rect = CGRect(x: 0, y: 0, width: W, height: H)
    func cache(_ i: CIImage) -> CIImage? { ciContext.createCGImage(i.cropped(to: rect), from: rect).map { CIImage(cgImage: $0) } }
    // Optional depth map next to the plate (<name>.depth.png, white = near). The camera focuses on the
    // person, so what is near stays sharp and what is far gets the blur. Without it: one flat blur.
    var far: CIImage? = nil
    if let d = CIImage(contentsOf: url.deletingPathExtension().appendingPathExtension("depth.png")) {
        far = d.transformed(by: CGAffineTransform(scaleX: W / d.extent.width, y: H / d.extent.height))
            .applyingFilter("CIColorInvert").clampedToExtent().applyingGaussianBlur(sigma: 5).cropped(to: rect)
    }
    var nearImg: CIImage? = nil
    if let d = CIImage(contentsOf: url.deletingPathExtension().appendingPathExtension("depth.png")) {
        nearImg = cache(d.transformed(by: CGAffineTransform(scaleX: W / d.extent.width, y: H / d.extent.height)).clampedToExtent().applyingGaussianBlur(sigma: 5))
    }
    func develop(_ sharp: CIImage) -> [CIImage]? {
        // Generated plates are about twice as sharp as this webcam (sharp.py: Gaussian sigma 1.6 at 720p
        // makes their edges as soft as the real frame). A background sharper than the person reads as pasted.
        let src = sharp.clampedToExtent().applyingGaussianBlur(sigma: 1.6).cropped(to: rect)
        var res: [CIImage] = []
        for r in [2.5, 6.0, 13.0] {
            let out: CIImage
            if let far = far {
                let blur = CIFilter.maskedVariableBlur(); blur.inputImage = src.clampedToExtent(); blur.mask = far; blur.radius = Float(r * 0.9)
                out = blur.outputImage!
            } else {
                let blur = CIFilter.discBlur(); blur.inputImage = src.clampedToExtent(); blur.radius = Float(r * (zoom > 1 ? 1.4 : 1.0))
                out = blur.outputImage!
            }
            guard let c = cache(out) else { return nil }
            res.append(c)
        }
        return res
    }
    guard let lenses = develop(im) else { return nil }
    guard let glow = cache(im.clampedToExtent().applyingGaussianBlur(sigma: 28)) else { return nil }
    let cached = lenses[1]
    let g = grid(cached)
    var r = [Float](), gg = [Float](), b = [Float]()
    for y in Int(Double(GH) * 0.25)..<Int(Double(GH) * 0.75) {
        for x in Int(Double(GW) * 0.28)..<Int(Double(GW) * 0.72) {
            let i = (y * GW + x) * 4; r.append(g[i]); gg.append(g[i+1]); b.append(g[i+2])
        }
    }
    var plate = Plate(name: n, images: lenses, glow: glow, wall: [median(r), median(gg), median(b)])
    plate.near = nearImg
    if let o0 = CIImage(contentsOf: url.deletingPathExtension().appendingPathExtension("off.png")) {
        let s2 = max(W / o0.extent.width, H / o0.extent.height) * zoom
        let o = o0.transformed(by: CGAffineTransform(scaleX: s2, y: s2)).cropped(to: CGRect(x: x0, y: y0, width: W, height: H))
            .transformed(by: CGAffineTransform(translationX: -x0, y: -y0))
        if let offLenses = develop(o), let offGlow = cache(o.clampedToExtent().applyingGaussianBlur(sigma: 28)) {
            let a = grid(glow), bb = grid(offGlow)
            var d = [Float](repeating: 1, count: GW * GH * 4)
            var best: Float = 0
            for i in 0..<(GW * GH) {
                let v = a[i * 4] + a[i * 4 + 1] + a[i * 4 + 2] - bb[i * 4] - bb[i * 4 + 1] - bb[i * 4 + 2]
                if v > best { best = v; plate.hot = CGPoint(x: (Double(i % GW) + 0.5) / Double(GW), y: (Double(i / GW) + 0.5) / Double(GH)) }
            }
            for i in 0..<(GW * GH) { for c in 0..<3 { d[i * 4 + c] = min(max(a[i * 4 + c] - bb[i * 4 + c], 0), 0.15) } }
            let data = d.withUnsafeBufferPointer { Data(buffer: $0) }
            let li = CIImage(bitmapData: data, bytesPerRow: GW * 16, size: CGSize(width: GW, height: GH), format: .RGBAf, colorSpace: linearSpace)
                .clampedToExtent().transformed(by: CGAffineTransform(scaleX: W / CGFloat(GW), y: H / CGFloat(GH))).applyingGaussianBlur(sigma: 60)
            plate.off = offLenses; plate.light = cache(li)
        }
    }
    return plate
}

/// A real 3D set built from one plate and its depth map: every depth sample becomes a vertex pushed
/// along its camera ray. Apple's renderer then gives optical depth of field and a camera that can move.
/// Lights: the plate with lamps on is a second copy of the mesh, faded in over the lamps-off copy.
final class Scene3D {
    let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
    let camera = SCNCamera(), camNode = SCNNode(), onNode: SCNNode?
    static let hfov = 58.0 // Fixed projection for the separate photo-and-depth mesh viewer.

    init?(plate: CGImage, off: CGImage?, depth: CGImage) {
        let gw = 256, gh = 144
        var d = [UInt8](repeating: 0, count: gw * gh)
        guard let ctx = CGContext(data: &d, width: gw, height: gh, bitsPerComponent: 8, bytesPerRow: gw, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(depth, in: CGRect(x: 0, y: 0, width: gw, height: gh))
        let tx = tan(Scene3D.hfov * .pi / 360), ty = tx * 9 / 16
        var verts: [SCNVector3] = [], uvs: [CGPoint] = [], idx: [UInt32] = []
        for j in 0..<gh { for i in 0..<gw {
            let u = Double(i) / Double(gw - 1), v = Double(j) / Double(gh - 1)
            let z = 1.5 + pow(1 - Double(d[j * gw + i]) / 255, 1.6) * 6.5      // white = 1.5 m, black = 8 m
            verts.append(SCNVector3((u - 0.5) * 2 * tx * z, (0.5 - v) * 2 * ty * z, -z)); uvs.append(CGPoint(x: u, y: v))
        } }
        for j in 0..<gh - 1 { for i in 0..<gw - 1 {
            let p = UInt32(j * gw + i)
            idx += [p, p + UInt32(gw), p + 1, p + 1, p + UInt32(gw), p + UInt32(gw) + 1]
        } }
        func mesh(_ image: CGImage) -> SCNNode {
            let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(textureCoordinates: uvs)],
                                  elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
            let m = SCNMaterial(); m.lightingModel = .constant; m.diffuse.contents = image; m.isDoubleSided = true
            geo.materials = [m]
            return SCNNode(geometry: geo)
        }
        let scene = SCNScene(); scene.background.contents = NSColor.black
        if let off = off {
            scene.rootNode.addChildNode(mesh(off))
            let on = mesh(plate); on.scale = SCNVector3(0.998, 0.998, 0.998)   // same projection, a hair nearer: no z-fighting
            scene.rootNode.addChildNode(on); onNode = on
        } else {
            scene.rootNode.addChildNode(mesh(plate)); onNode = nil
        }
        camera.fieldOfView = CGFloat(Scene3D.hfov); camera.projectionDirection = .horizontal; camera.zNear = 0.05; camera.zFar = 100
        camera.wantsDepthOfField = true; camera.focusDistance = 1.0; camera.apertureBladeCount = 7; camera.focalBlurSampleCount = 48
        camNode.camera = camera; scene.rootNode.addChildNode(camNode)
        renderer.scene = scene; renderer.pointOfView = camNode
    }

    func render(lamp: CGFloat, cam: CGPoint, fStop: CGFloat) -> CIImage? {
        onNode?.opacity = lamp
        camNode.position = SCNVector3(cam.x, cam.y, 0); camera.fStop = fStop
        let im = renderer.snapshot(atTime: 0, with: CGSize(width: W, height: H), antialiasingMode: .multisampling2X)
        return im.cgImage(forProposedRect: nil, context: nil, hints: nil).map { CIImage(cgImage: $0) }
    }
}

/// A set as a real 3D world: Gaussian splats (here generated from one image by Apple's SHARP),
/// drawn by MetalSplatter into a texture. The camera can move inside it.
final class SplatScene {
    let device: MTLDevice, queue: MTLCommandQueue, renderer: SplatRenderer
    let color: MTLTexture, depth: MTLTexture
    let fovy: Float

    init?(device: MTLDevice, fovy: Float) {
        guard let q = device.makeCommandQueue() else { return nil }
        self.device = device; queue = q; self.fovy = fovy
        guard let r = try? SplatRenderer(device: device, colorFormat: .bgra8Unorm_srgb, depthFormat: .depth32Float, sampleCount: 1, maxViewCount: 1,
                                         maxSimultaneousRenders: 2, clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)) else { return nil }
        renderer = r
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: Int(W), height: Int(H), mipmapped: false)
        cd.usage = [.renderTarget, .shaderRead]; cd.storageMode = .private
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: Int(W), height: Int(H), mipmapped: false)
        dd.usage = [.renderTarget]; dd.storageMode = .private
        guard let c = device.makeTexture(descriptor: cd), let d = device.makeTexture(descriptor: dd) else { return nil }
        color = c; depth = d
    }

    func load(_ url: URL) async throws {
        let points = try await AutodetectSceneReader(url).readAll()
        _ = await renderer.addChunk(try SplatChunk(device: device, from: points))
    }

    /// cam: camera position in metres (x right, y up, z towards the viewer); yaw/pitch in radians.
    func render(cam: SIMD3<Float>, yaw: Float, pitch: Float) -> CIImage? {
        guard renderer.isReadyToRender, let cb = queue.makeCommandBuffer() else { return nil }
        let ys = 1 / tanf(fovy * 0.5), xs = ys / Float(W / H), n: Float = 0.05, f: Float = 200, zs = f / (n - f)
        let proj = simd_float4x4(columns: (SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0), SIMD4(0, 0, zs, -1), SIMD4(0, 0, zs * n, 0)))
        // SHARP's world is x right, y down, z forward: turn it half a turn about x for a y-up camera.
        let flip = simd_float4x4(diagonal: SIMD4(1, -1, -1, 1))
        var t = matrix_identity_float4x4; t.columns.3 = SIMD4(-cam.x, -cam.y, -cam.z, 1)
        let ry = simd_float4x4(simd_quatf(angle: -yaw, axis: SIMD3(0, 1, 0))), rx = simd_float4x4(simd_quatf(angle: -pitch, axis: SIMD3(1, 0, 0)))
        let vp = SplatRenderer.ViewportDescriptor(viewport: MTLViewport(originX: 0, originY: 0, width: Double(W), height: Double(H), znear: 0, zfar: 1),
                                                  projectionMatrix: proj, viewMatrix: rx * ry * t * flip, screenSize: SIMD2(Int(W), Int(H)))
        guard let ok = try? renderer.render(viewports: [vp], colorTexture: color, colorStoreAction: .store, depthTexture: depth,
                                            rasterizationRateMap: nil, renderTargetArrayLength: 0, to: cb), ok else { cb.commit(); return nil }
        cb.commit(); cb.waitUntilCompleted()
        return CIImage(mtlTexture: color, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])?.oriented(.downMirrored)
    }
}

// ---------- Stage: a path-traced Blender set with one image per light (see blender/room2.py)
let sum4Kernel = CIColorKernel(source: "kernel vec4 sum4(__sample a, __sample b, __sample c, __sample d, vec4 w) { return vec4(a.rgb * w.x + b.rgb * w.y + c.rgb * w.z + d.rgb * w.w, a.a); }")
let stageKernel = CIColorKernel(source: "kernel vec4 stage(__sample bg, __sample person, __sample m, __sample fg) { vec3 c = mix(bg.rgb, person.rgb, m.r); c = fg.rgb + c * (1.0 - fg.a); return vec4(c, 1.0); }")
// Which way each part of the person faces, from the soft silhouette: r = 0.5 + 0.5 * (facing right), g = same for up.
let facingKernel = CIKernel(source: "kernel vec4 facing(sampler m, float s, float k) { vec2 d = destCoord(); float gx = sample(m, samplerTransform(m, d + vec2(s, 0.0))).r - sample(m, samplerTransform(m, d - vec2(s, 0.0))).r; float gy = sample(m, samplerTransform(m, d + vec2(0.0, s))).r - sample(m, samplerTransform(m, d - vec2(0.0, s))).r; return vec4(0.5 - 0.5 * clamp(gx * k, -1.0, 1.0), 0.5 - 0.5 * clamp(gy * k, -1.0, 1.0), 0.0, 1.0); }")
// Side light: brighten the side that faces the light and darken the other one. dx > 0 = light from the right.
let sideKernel = CIColorKernel(source: "kernel vec4 side(__sample p, __sample n, vec3 grad, vec3 tint, float gain) { vec3 g = clamp(tint + grad * (n.r * 2.0 - 1.0), 0.55, 1.7); return vec4(p.rgb * g * gain, p.a); }")
// Light wrap: at the person's edge, some of the blurred set shows over them, as real light would spill round a body.
let wrapKernel = CIColorKernel(source: "kernel vec4 wrap(__sample p, __sample m, __sample soft, __sample glow, float k) { float e = m.r * clamp(1.0 - soft.r, 0.0, 1.0); return vec4(mix(p.rgb, glow.rgb, clamp(e * k, 0.0, 0.18)), p.a); }")
// For measuring the real light: brightness of the parts of the person that face one side (sgn = 1 right, -1 left).
let sideMeanKernel = CIColorKernel(source: "kernel vec4 sidemean(__sample p, __sample n, __sample m, float sgn) { float w = max(sgn * (n.r * 2.0 - 1.0), 0.0) * m.r; float l = dot(p.rgb, vec3(0.2126, 0.7152, 0.0722)); return vec4(l * w, w, 0.0, 1.0); }")

// Your shadow on the set: the wall behind gets a little darker where your body blocks the main light. s = soft silhouette, already moved away from the light.
let shadowKernel = CIColorKernel(source: "kernel vec4 shadow(__sample b, __sample s, __sample m, float a) { return vec4(b.rgb * (1.0 - a * s.r * (1.0 - m.r)), b.a); }")
// Leaf shadows move with the leaves. s = how much of the sun the plant lets through at each spot (sun with the plant / sun without it),
// ns = the sun with no plant shadow. Looking up s a few pixels away slides the shadows; everything else in the room stays still.
let shadeRatioKernel = CIColorKernel(source: "kernel vec4 ratio(__sample a, __sample b) { vec3 l = vec3(0.2126, 0.7152, 0.0722); float s = clamp(dot(a.rgb, l) / max(dot(b.rgb, l), 0.0005), 0.0, 1.0); return vec4(s, s, s, 1.0); }")
let leafShadeKernel = CIKernel(source: "kernel vec4 leafshade(sampler b, sampler ns, sampler s, sampler m, float t) { vec2 d = destCoord(); vec2 o = vec2(sin(t * 0.9 + d.y * 0.017) * 2.5 + sin(t * 1.7 + d.x * 0.029) * 1.2, sin(t * 0.7 + d.x * 0.023) * 1.5); float s0 = sample(s, samplerCoord(s)).r; float s1 = sample(s, samplerTransform(s, d + o)).r; float k = 1.0 - sample(m, samplerCoord(m)).a; vec4 c = sample(b, samplerCoord(b)); vec3 n = sample(ns, samplerCoord(ns)).rgb; return vec4(max(c.rgb + n * (s1 - s0) * k, 0.0), c.a); }")
// Steady cut-out: where the camera picture did not change since the last frame, the matte should not change either. There most of the
// last matte is kept (the edge stops shimmering); where something moved, the new matte is used at once (no trail behind a hand).
// A big change of the matte itself is never shimmer: skin moving over a wall of the same tone left holes and notches in a fast head.
let steadyKernel = CIColorKernel(source: "kernel vec4 steady(__sample m, __sample p, __sample f, __sample g) { float d = length(f.rgb - g.rgb); float clear = (m.r < p.r) ? (1.0 - smoothstep(0.005, 0.03, m.r)) : 0.0; float k = max(max(smoothstep(0.012, 0.05, d), smoothstep(0.12, 0.35, abs(m.r - p.r))), clear); float v = mix(mix(p.r, m.r, 0.3), m.r, k); return vec4(v, v, v, 1.0); }")
let addKernel = CIColorKernel(source: "kernel vec4 add1(__sample a, __sample b, float w) { return vec4(a.rgb + b.rgb * w, a.a); }")
// one more light on the things in front of the person. Their cover (alpha) is the same in every light, so a thing only the new plate has takes its cover from it
let fgAddKernel = CIColorKernel(source: "kernel vec4 fgadd(__sample a, __sample b, float w) { return vec4(a.rgb + b.rgb * w, max(a.a, b.a)); }")
// The plant's leaves drift a couple of pixels, as in moving air. m = where the plant is (alpha), t = seconds.
let swayKernel = CIKernel(source: "kernel vec4 sway(sampler b, sampler m, float t) { vec2 d = destCoord(); float k = sample(m, samplerCoord(m)).a; vec2 o = k * vec2(sin(t * 1.1 + d.y * 0.021) * 2.0 + sin(t * 1.9 + d.x * 0.034) * 1.0, sin(t * 0.8 + d.x * 0.027) * 1.2); return sample(b, samplerTransform(b, d + o)); }")

// r = the depth picture, already moved to where the head is now: its green is how deep inside the person each spot was in the frame the depth
// came from. Depth shades only where the spot is well inside the person both then and now, so an old outline never draws a band on the face.
let shapeKernel = CIColorKernel(source: "kernel vec4 shape(__sample a, __sample b, __sample m, __sample r, float k) { float w = smoothstep(0.6, 0.9, min(m.r, r.g)) * k; return vec4(clamp(a.rg + (b.rg - 0.5) * w, 0.0, 1.0), 0.0, 1.0); }")
let packKernel = CIColorKernel(source: "kernel vec4 pack(__sample a, __sample b) { return vec4(a.r, b.r, 0.0, 1.0); }")
let insideKernel = CIColorKernel(source: "kernel vec4 inside(__sample p, __sample m) { float a = smoothstep(0.90, 1.0, m.r); return vec4(p.rgb * a, a); }")
let rimKernel = CIColorKernel(source: "kernel vec4 rim(__sample p, __sample m, __sample e) { vec3 c = e.a > 0.03 ? mix(e.rgb / e.a, p.rgb, smoothstep(0.55, 0.98, m.r)) : p.rgb; return vec4(c, p.a); }")
// Clean edge: a camera pixel at the outline is part person, part the real room behind them, and that room showed as a bright rim over the set.
// m = the segmenter's own matte, a little blurred: 0.85...0.99 of it is about 1.5 to 3.5 pixels inside the outline, where the lens has no room
// left in the pixel (solid). That colour is spread outward (blurred, then divided by the blurred cover) and replaces the pixel as far as it is
// not solid. Far from anything solid (a lone wisp of hair) the pixel stays as the camera gave it.
let solidKernel = CIColorKernel(source: "kernel vec4 solid(__sample p, __sample m) { float a = smoothstep(0.85, 0.99, m.r); return vec4(p.rgb * a, a); }")
let cleanKernel = CIColorKernel(source: "kernel vec4 clean(__sample p, __sample m, __sample e) { float a = smoothstep(0.85, 0.99, m.r); vec3 own = e.rgb / max(e.a, 0.0005); return vec4(mix(p.rgb, mix(own, p.rgb, a), smoothstep(0.004, 0.03, e.a)), p.a); }")
final class Stage {
    var replayProbe: ((String, CIImage) -> Void)?
    var onReplayMatte: ((CIImage, CIImage) -> Void)?
    static let names = RoomCatalog.names, keys = ["ventana", "principal", "lámpara", "ambiente"]
    var plateExtent: CGRect { plateStore.plateExtent }
    var bg: [CIImage?] {
        get { plateStore.slots }
        set { plateStore.slots = newValue }
    }
    var fg: [CIImage] = []
    private var plateStore: StagePlateStore
    var mean: [CGFloat] = []                       // how bright each light makes a person sitting there
    var col: [[CGFloat]] = []                      // and its colour on them (brightness 1)
    var room: [[CGFloat]] = []                     // the colour each light gives the room (average of the set image)
    var sunDirs: [CGPoint] = []
    // Extra lights, any number ("lights" in set.json): each has its own plates like the four above. In every per-light list they come after the suns,
    // from x0 on. role "fill": off until something asks for it by name in `extra` (the hand test EXTRA=name:gain; later the measured light map).
    // role "window", "key", "lamp" or "ambient": it goes with that light (a second lamp switches with the lamp), at `base` when that light is at its own level.
    struct ExtraLight { let name: String, at: Int, base: CGFloat, with: Int?, dir: CGPoint, depth: CGFloat, spec: [String: Any] }
    var extras: [ExtraLight] = [], x0 = 4, fgMore: [CIImage?] = []
    var extra: [String: CGFloat] = [:]             // light name -> gain wanted now. A name that is not here: the light's own level (0 for a fill)
    var lightNames = Stage.names                   // every light in the order of the lists: the four, sun0..., then the extra ones
    var dirs: [CGPoint] = Array(repeating: .zero, count: 4)   // where each light comes from, as the camera sees it (x right)
    var base: [CGFloat] = [1, 0.7, 0.9, 1]         // level of each light when it is on (a set with fixtures gives its own)
    var w: [CGFloat] = [1, 0.7, 0.9, 1], target: [CGFloat] = [1, 0.7, 0.9, 1]
    var size: CGFloat { geometry.subjectScale }
    var dx: CGFloat = 0, dy: CGFloat = 0, relight: CGFloat = CGFloat(Double(ProcessInfo.processInfo.environment["RELIGHT"] ?? "") ?? 0)   // 0: the person keeps the light of the real room (the relight put a shadow on a real face, 2026-11-23). RELIGHT=1: as before
    var hot = CGPoint(x: 0.18, y: 0.46)            // the lamp in the frame (0-1, y from the top): touch it to switch it. set.json overrides it
    var mean0: CGFloat = 1
    var realX: CGFloat = 0, setX: CGFloat = 0      // side light on the person: measured in the room, and wanted by the set (+ = from the right)
    var calls = 0
    var depth: [CGFloat] = [0, 0, 0, 0]                 // each light: + behind the person, - in front (for the map and the 3D look)
    let permitsMirror: Bool
    var mirror = false
    private(set) var authoredKeyX = 0.0
    private(set) var openingRim: Int?

    func applyOrientation(_ orientation: RoomOrientation, initialPreview: Bool = false) {
        guard calls == 0 || initialPreview else { return }
        openingRim = orientation.confirmedRim
        guard permitsMirror, let reflected = orientation.mirror(forKeyX: authoredKeyX), mirror != reflected else { return }
        mirror = reflected
        sx.reflectDirection()
        heldKey = ""
    }

    var zoom = ManualZoom() {
        didSet {
            guard zoom.scale != oldValue.scale, calls > 0 else { return }
            heldKey = ""
            if zoom.scale == zoom.target {
                nextLensTime = -.infinity
                lens.discardSamples()
                clearPlateReference()
                grainCalibration.recalibrate(at: calls)
            }
        }
    }
    var layerFraming = LayerFraming() {
        didSet {
            guard layerFraming != oldValue, calls > 0 else { return }
            heldKey = ""
            clearPlateReference()
            nextLensTime = -.infinity
            lens.discardSamples()
        }
    }

    var roomCrop: CGAffineTransform {
        layerFraming.roomTransform(after: zoom.transform(width: W), width: W, height: H)
    }

    var personTransform: CGAffineTransform {
        geometry.subjectTransform(width: W, height: H, dx: dx, dy: dy)
            .concatenating(zoom.transform(width: W))
            .concatenating(layerFraming.personTransform(width: W))
    }
    let ext = CGRect(x: 0, y: 0, width: W, height: H)
    let lin = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    // The sun at several times of day (lights 4...). In auto the set follows the real clock; timelapse runs the day in half a minute.
    var sunHours: [CGFloat] = [], auto = true, timelapse = false, hour: CGFloat = 12, follow: CGFloat = 1
    var plant: CIImage?, sway = true, fgEmpty = false
    // Audit cue 14 (row 100): an indoor plant with no draught does not move. Only the leaf shadows of the tree outside the window still drift.
    // PLANT_STILL=0: the plant sways again, as before. Cue 8: the set shakes with the real camera (Shake.swift, CAM_SHAKE=0 = still, as before).
    var plantStill = ProcessInfo.processInfo.environment["PLANT_STILL"] != "0", shake = Shake()
    var sunFree: [CIImage?] = []                   // each sun again, with the plant casting no shadow
    var fine = ProcessInfo.processInfo.environment["FINE"] != nil                                // E: the finer cut-out
    var cleanEdge = ProcessInfo.processInfo.environment["CLEAN_EDGE"] != "0"                     // 0 = the raw camera pixel at the outline, for a before/after
    // The set through a camera (Camera.swift, tasks/realism-audit.md). Seven fixes, each with a switch: NAME=0 gives the picture as it was, for a before/after.
    static let switches = ["CAM_CURVE", "CAM_BLOOM", "CAM_NOSHADOW", "CAM_MATCH", "CAM_SUN", "CAM_MATCH_LOCAL", "CAM_MATCH_SAT", "PERSON_LIGHT", "DAY_KELVIN", "STATE_PERSON", "STATE_BLEND", "STATE_SEAT"]
    private static func on(_ n: String) -> Bool { ProcessInfo.processInfo.environment[n] != "0" }
    private static func asked(_ n: String) -> Bool { ProcessInfo.processInfo.environment[n] == "1" }
    var camCurve = Stage.on("CAM_CURVE")           // 1. shoulder instead of a clip, bright colours go to white
    var camBloom = Stage.on("CAM_BLOOM")           // 3. halo and veil from what is over range; the light wrap on the person comes from it alone
    var camNoShadow = Stage.on("CAM_NOSHADOW")     // 4. no shadow of the person on the far wall
    var camMatch = Stage.asked("CAM_MATCH")        // Opt in to the local contrast and saturation experiments.
    // Saturation and local contrast only when asked for (CAM_MATCH_SAT=1, CAM_MATCH_LOCAL=1). On the test picture both readings were decided by
    // what is in the picture (a face and a sweater against a plain wall), not by the camera: both ran to their limits and made the wall more mauve.
    var matchLocal = Stage.asked("CAM_MATCH_LOCAL"), matchSat = Stage.asked("CAM_MATCH_SAT")
    var camSun = Stage.on("CAM_SUN")               // 6. one sun at a time, sunrise and sunset from the date
    /// The same switches while running (the test bench steps through them in one run).
    @discardableResult func setSwitch(_ name: String, _ v: Bool) -> Bool {
        switch name {
        case "CAM_CURVE": camCurve = v; invalidateRoomMeter()
        case "CAM_BLOOM": camBloom = v
        case "CAM_NOSHADOW": camNoShadow = v
        case "CAM_MATCH": camMatch = v
        case "CAM_MATCH_LOCAL": matchLocal = v
        case "CAM_MATCH_SAT": matchSat = v
        case "CAM_SUN": camSun = v
        default: return lightSwitch(name, v)          // PERSON_LIGHT, DAY_KELVIN (PersonLight.swift)
        }
        heldKey = ""; return true
    }
    /// The numbers of the camera look while running (test bench: several values in one run).
    @discardableResult func setNumber(_ name: String, _ v: CGFloat) -> Bool {
        switch name {
        case "CAM_KNEE": CamLook.shoulderStart = v
        case "CAM_WHITE": CamLook.whitePoint = v
        case "CAM_DESAT": CamLook.whiteAt = v
        case "CAM_BLOOM_SHARE": CamLook.bloomShare = v
        case "CAM_VEIL": CamLook.veilShare = v
        default: return lightNumber(name, v)          // test numbers of PersonLight.swift
        }
        return true
    }
    // 5. what the person's pixels say about the camera (measured), and what the set gets now (eased, so nothing pumps)
    var localWant: CGFloat = 0, satWant: CGFloat = 1, localNow: CGFloat = 0, satNow: CGFloat = 1
    var lookDue = true, lookSeen = 0
    var lookPerson = (sat: 0.0, local: 0.0), lookSet = (sat: 0.0, local: 0.0)
    // 6. today's sunrise and sunset on the wall clock, and the one sun that is shown
    var dayRise: CGFloat = CamLook.setDawn, daySet: CGFloat = CamLook.setDusk, sunLogged = ""
    private var heldOver: CIImage?
    // F: side light follows the real shape of the face and body (depth model, a few times per second) instead of only the silhouette
    var shape = true, relief: CIImage?
    var needsDepthShape: Bool { shape && (relight > 0 || tapOn) && !look3D }
    // the head in the frame the depth came from, and in the frame being drawn now (see Track.swift); shapeK fades the depth shading out
    // while the head is far from where the depth saw it
    var reliefPose: HeadPose?, pose: HeadPose?, shapeK: CGFloat = 1, follow3 = true
    // N: the optional 3D look (Moge.swift). Off: everything is as before.
    var look3D = false, normals: CIImage?, normalsPose: HeadPose?, normK: CGFloat = 1, strength3: CGFloat = 1
    var lights3: [Light3] = [], lights3Source = ""
    var head3: SIMD3<Float> { geometry.standInHead }
    // U: the real light measured on the face as a full light map (LightMap.swift), instead of one left/right number. Needs the 3D look.
    var measured = false
    let pl = PersonLight()                         // PERSON_LIGHT and DAY_KELVIN: the set's lights on the person by surface direction, the picture's white on the set's daylight (PersonLight.swift)
    let probe = LightProbe()
    let sx = StateMix()                            // fixtures and light states of the set: a colour per pass, the mix chosen from the person (States.swift)
    var sunLat = CamLook.defaultLatitude, sunLon = 0.0, sunDay = Date()      // where and when the sun is worked out for (clockNow)
    // The set through the webcam's own lens: how soft its edges are and how much noise it has, both measured on the live picture at calibration
    var sparseOutputAvailable = false
    private var subjectEdge = SubjectEdge()
    func takeBoundaryInputs() -> BoundaryInputs? {
        defer { subjectEdge.metalInputs = nil }
        return subjectEdge.metalInputs
    }
    var roomMatch = RoomMatch()
    private var tone = RoomTone()
    var diffuseFill: Double { tone.interiorCamera?.diffuseFill ?? 0 }
    var backgroundUpperMid: Float? { tone.interiorCamera?.upperMid }
    private var tonePlate: CIImage?
    private var nextToneTime = -Double.infinity
    private var nextWhiteTime = -Double.infinity
    private var retryBackgroundFit = -Double.infinity
    private var nextPresenterTime = -Double.infinity
    private var presenterMisses = 0
    private var presenterBlack: DarkMaterial?
    private var roomMaterial: DarkMaterial?
    private struct RoomMaterialKey: Equatable {
        let plate: ObjectIdentifier
        let balance: SIMD3<Float>
        let setGain: CGFloat
        let camCurve: Bool
        let whitePoint: CGFloat
    }
    private var roomMaterialKey: RoomMaterialKey?
    private struct BareRoomKey: Equatable {
        let heldKey: String
        let balance: SIMD3<Float>
        let setGain: CGFloat
        let camCurve: Bool
        let whitePoint: CGFloat
        let finish: Bool
    }
    private var bareRoomLuma: (key: BareRoomKey, luma: [Float])?
    private struct RoomSharpnessProfileKey: Equatable {
        let directory: String
        let mirror: Bool
        let stateKey: String
        let tintBuckets: [Double]
        let lightBucket: [Int]
        let tiltBucket: Int
        let zoomBucket: Int
        let gainBucket: Int
        let floorBucket: Int
        let camCurve: Bool
        let finish: Bool
    }
    private var roomSharpnessProfile: (key: RoomSharpnessProfileKey, profile: PersonSharpnessCeiling.RoomProfile)?
    private var sharpnessCeiling = PersonSharpnessCeiling.Tracker()
    private var nextCeilingTime = -Double.infinity
    private var ceilingDue: Bool {
        (lastCaptureTime ?? 0) >= nextCeilingTime && (!sharpnessCeiling.hasReading || toneOpening.validFrame)
    }
    private struct GradedRoomKey: Equatable {
        let base: ObjectIdentifier
        let balance: SIMD3<Float>
        let camOn: Bool
        let camCurve: Bool
        let knee: CGFloat
        let white: CGFloat
        let whitePoint: CGFloat
        let finish: Bool
        let cameraGain: CGFloat
        let hasTonePlate: Bool
        let tone: RoomTone.Fit
        let localNow: CGFloat
        let satNow: CGFloat
    }
    private var heldGradedB: CIImage?
    private var heldGradedKey: GradedRoomKey?
    private var holdPools: [SIMD2<Int>: BufPool] = [:]
    private var garment = DarkMaterial.Opening()
    private var seatHold = SeatExposureHold()
    private(set) var toneOpening = CameraToneOpening()
    private var enteringRoom = false
    private var toneLog = RoomToneLog()

    // Rejected coverage changes which layer is visible at this pixel. It must
    // not change the neighbour sampling used to remove old background colour.
    private static let rejectedRoom = CIColorKernel(source:"""
        kernel vec4 rejectedRoom(__sample front, __sample room, __sample veto) {
            float share = veto.r * (1.0-front.a);
            return front + vec4(room.rgb*share,share);
        }
        """)
    private static let visibleCoverage = CIColorKernel(source:"""
        kernel vec4 visibleCoverage(__sample matte, __sample veto) {
            return vec4(vec3(matte.r*(1.0-veto.r)),1.0);
        }
        """)

    var lens = CameraLensFit()
    var dist: CGFloat = 0.85
    private var wallMetres: Double?
    private var lastCameraSize: CGSize?
    /// Physical minimum optical blur for this room's wall distance and current zoom.
    var naturalLensFloor: Double {
        CameraLensFit.naturalFloor(wallMetres: wallMetres, zoomScale: Double(roomCrop.a)) * pixelScale
    }
    /// Nyquist softness when the native camera is upscaled into the selected output.
    var cameraResolutionBlur: Double {
        CameraLensFit.upscaleSigma(cameraSize: lastCameraSize, outputSize: ext.size, zoomScale: zoom.scale * layerFraming.person)
    }
    /// ISP denoising softness in dim, high-ISO, or noisy scenes.
    private var acceptedLowLight: Double?
    var lowLightBlur: Double {
        (acceptedLowLight ?? CameraLensFit.lowLightSigma(grainRMS: 0, lux: sx.lux, iso: nil)) * pixelScale
    }
    /// Deterministic optical floor before edge measurement: wall depth-of-field in
    /// quadrature with camera resolution upscaling and low-light ISP denoising.
    var baselineLensSoftness: Double {
        CameraLensFit.combineBlur(dofFloor: naturalLensFloor,
                                  cameraResolutionSigma: cameraResolutionBlur,
                                  lowLightSigma: lowLightBlur)
    }
    /// Actual Gaussian blur sigma applied to the room background (never 0 px).
    var effectiveLensSoftness: Double {
        CameraLensFit.outputBlur(baseline: baselineLensSoftness,
                                 lens: lens.softness,
                                 matched: bandwidth.blur,
                                 wall: protectedWallBlur,
                                 ceiling: sharpnessCeiling.applied,
                                 cameraResolutionSigma: cameraResolutionBlur,
                                 lowLightSigma: lowLightBlur)
    }
    private var lastFitBaseline: Double?
    private var protectedWallBlur: Double?
    let realism = RoomRealism()
    var exteriorDaylight = 0.0
    private var sensorFit = RoomRealism.Sensor()
    private var shadowSide = 0.0
    private var metricDepth: CIImage?
    private var heldShadowDepth: (source: CIImage, projection: PlateProjection, shift: CGAffineTransform, image: CIImage)?
    private var frontLight = RoomRealism.FrontLight()
    #if LIGHT_METER
    let lightMeter = LiveLightMeter()
    #endif
    private lazy var fallbackDepth = RoomRealism.wallDepth(wallMetres)
    private var bandwidth = RoomBandwidth.Fit()
    private var plateCleanup = 0.0
    private var detailConfidence = RoomBandwidth.DetailConfidence()
    private var outputDetail: Double {
        if protectedWallBlur != nil || sharpnessCeiling.isActive { return 0 }
        guard detailConfidence.value < 1, let camera = bandwidth.camera.median, camera.sharp > 0,
              let neutral = plateReference?.neutral(at: effectiveLensSoftness, noise: camera.noise)
        else { return bandwidth.detail }
        return bandwidth.detail * detailConfidence.recovery(neutralRatio: neutral.sharp / camera.sharp)
    }
    var bandwidthTrace: [String: Double] {
        var values = ["detail": outputDetail, "plateCleanup": plateCleanup, "sensorEV": sensorFit.ev,
                      "sensorRed": sensorFit.white.x, "sensorBlue": sensorFit.white.z, "daylight": exteriorDaylight]
        if let personSobel = sharpnessCeiling.lastPersonMean { values["personSobel"] = personSobel }
        if let headSobel = sharpnessCeiling.lastHeadMean { values["headSobel"] = headSobel }
        if let ceilingBlur = sharpnessCeiling.applied { values["roomCeilingBlur"] = ceilingBlur }
        if let camera = bandwidth.camera.median {
            values["cameraSharp"] = camera.sharp
            values["cameraResidual"] = camera.noise
            if let target = bandwidth.targetBlur { values["goalBlur"] = target }
            if let point = plateReference?.neutral(at: effectiveLensSoftness, noise: camera.noise) {
                values["plateResidual"] = point.noise
                values["plateSharp"] = point.sharp
            }
        }
        return values
    }
    var replayDaylightFit: [String: Double] {
        let fit = tone.value.daylight
        return ["shadowLift": Double(fit.x), "highlightRoll": Double(fit.y),
                "desaturation": Double(fit.z), "tint": Double(fit.w)]
    }
    private var nextOutputMeasure = -Double.infinity
    private var lastBandwidthGain: Double?
    private var lastBandwidthBlur: Double?
    private var recentPeople: CIImage?
    private var meterGeneration = 0
    private var meterBusy = false

    private var referenceGlare: CIImage?
    private var referenceShift = CGAffineTransform.identity
    private var plateReference: RoomBandwidth.Reference?
    private var plateMeterBusy = false
    // Offline comparisons must apply the same observations at the same capture time.
    let pendingBandwidthReadings = DispatchGroup()
    private var plateVersion = 0
    private var referenceAtlas: ObjectIdentifier?
    private var referenceGain: Double?
    private var referenceFloor = 0.0
    private var referenceLights = [CGFloat]()
    private var referenceTilt: CGFloat = 0
    private var firstPlateTime: Double?
    private var confirmedRoomReference = false
    private var admitsBandwidth: Bool {
        toneOpening.validFrame || toneOpening.admitsStartupPair
    }

    private func clearPlateReference() {
        plateReference = nil
        firstPlateTime = nil
        confirmedRoomReference = false
        plateMeterBusy = false
        plateVersion += 1
        plateCleanup = 0
        lastBandwidthGain = nil
        lastBandwidthBlur = nil
    }

    /// Characterize a plate independently of the displayed correction. The two
    /// noise levels measure the transfer from peak atlas codes to flat residual.
    private func measurePlate(_ sharp: CIImage, coverage: () -> ([UInt8], Int, Int), renderQueue: DispatchQueue, completion: (() -> Void)? = nil) {
        let floor = baselineLensSoftness
        let gain = Double(cameraGain)
        let settledAtlas = grainCalibration.settledAtlasID
        guard let atlasID = settledAtlas ?? (completion == nil ? nil : grainCalibration.activeAtlasID) else {
            completion?()
            return
        }
        let lights = w, angle = tiltNow, time = lastCaptureTime ?? 0
        let confirmed = firstPlateTime.map { time-$0 >= 1.5 } ?? false
        let lightDelta = zip(lights, referenceLights).reduce(CGFloat(0)) { $0 + abs($1.0-$1.1) }
        let sameMix = lights.count == referenceLights.count && lightDelta < 0.15*max(1,lights.reduce(0,+))
        if plateReference != nil, referenceAtlas == atlasID, let referenceGain, abs(log2(gain / referenceGain)) < 0.5,
           sameMix, abs(angle-referenceTilt) < 2, abs(floor-referenceFloor) < 0.10,
           confirmedRoomReference || !confirmed { completion?(); return }
        guard !plateMeterBusy, grainCalibration.rms > 0 else { completion?(); return }
        let mask = coverage()
        plateMeterBusy = true
        if firstPlateTime == nil { firstPlateTime = time }
        let version = plateVersion, bounds = ext
        let padded = roomDetail(sharp, amount: lens.detail, sigma: lens.sigma).clampedToExtent()
        let levels = [(floor, 3.0), (floor, 1.0), (floor, 0.5), (floor, 0.0), (floor+0.45, 0.0),
                      (floor+0.9, 0.0), (floor+1.7, 0.0), (floor+3.0, 0.0), (floor+5.5, 0.0)]
        var probe = grainCalibration
        let probeRMS = probe.referencePeak
        probe.amplitudeScale = Float(probeRMS) / probe.rms
        let camOn = camCurve || referenceGlare != nil || !roomView.usesCameraCurve
        let vignette: CGFloat = camOn ? 0 : 0.14
        let protect = !roomView.usesCameraCurve || tone.value.source != .zero
        let trials = levels.map { radius, detail in
            let plate = roomTexture(padded.applyingGaussianBlur(sigma: radius), amount: detail)
            func grade(_ source: CIImage) -> CIImage {
                let placed = source.transformed(by: referenceShift).cropped(to: bounds)
                var shown = lensReference(placed, gain: gain, glare: referenceGlare)
                if tonePlate != nil { shown = tone.apply(shown) }
                return matchDisplayResponse(shown)
            }
            var bare = probe
            bare.amplitudeScale = 0
            let shown = grade(plate)
            let cleaned = grade(roomTexture(plate.cropped(to: bounds), amount: -1))
            return (radius, detail, bare.applyOnly(to: shown, vignette: vignette, protectToe: protect).cropped(to: bounds),
                    probe.applyOnly(to: shown, vignette: vignette, protectToe: protect).cropped(to: bounds),
                    bare.applyOnly(to: cleaned, vignette: vignette, protectToe: protect).cropped(to: bounds))
        }
        pendingBandwidthReadings.enter()
        DispatchQueue.global(qos: .utility).async {
            let points = trials.compactMap { radius, detail, bare, grained, cleaned -> RoomBandwidth.Point? in
                func read(_ image: CIImage, save: Bool = false, flat: [Int]? = nil) -> RoomBandwidth.Reading? {
                    RoomBandwidth.read(image, coverage: mask.0, columns: mask.1, rows: mask.2, person: false,
                                       saveFlatPixels: save, flatPixels: flat)
                }
                // Differencing variances from different materials is not a
                // transfer measurement. Keep the bare plate's flat coordinates.
                guard var a = read(bare, save: true), let b = read(grained, flat: a.flatPixels) else { return nil }
                let filtered = read(cleaned, flat: a.flatPixels)
                a.flatPixels.removeAll()
                return .init(blur: radius, detail: detail, bare: a, grained: b, cleaned: filtered, probeRMS: probeRMS)
            }
            renderQueue.async {
                defer { self.pendingBandwidthReadings.leave(); completion?() }
                guard version == self.plateVersion else { return }
                self.plateMeterBusy = false
                guard points.count == trials.count else { return }
                let reference = RoomBandwidth.Reference(points: points)
                self.plateReference = reference
                self.referenceLights = lights
                self.referenceTilt = angle
                self.confirmedRoomReference = confirmed
                self.referenceAtlas = settledAtlas
                self.referenceFloor = floor
                self.referenceGain = gain
                self.bandwidth.aim(reference: reference, applied: self.effectiveLensSoftness,
                                   appliedGrain: Double(self.grainCalibration.appliedRMS))
            }
        }
    }

    private func coverageImage(_ people: CIImage) -> CIImage {
        people.clampedToExtent().transformed(by: personTransform).cropped(to: ext)
            .transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
    }

    private static func meterCoverage(_ mask: CIImage) -> ([UInt8], Int, Int) {
        let width = Int(mask.extent.width), height = Int(mask.extent.height)
        var cells = [UInt8](repeating: 0, count: width * height)
        ciContext.render(mask, toBitmap: &cells, rowBytes: width, bounds: mask.extent, format: .L8, colorSpace: nil)
        return (cells, width, height)
    }

    func measureBandwidth(camera: CIImage, people: CIImage, time: Double, renderQueue: DispatchQueue, calibrating: Bool = true) {
        recentPeople = people
        let currentGain = Double(cameraGain), currentBlur = effectiveLensSoftness
        let outputChanged = lastBandwidthGain.map { abs(log2(max(currentGain, 1e-4) / max($0, 1e-4))) > 0.10 } ?? false
            || lastBandwidthBlur.map { abs(currentBlur - $0) > 0.05 } ?? false
        if outputChanged || replayProbe != nil {
            nextOutputMeasure = min(nextOutputMeasure, time)
        }
        guard finish, !meterBusy, grainCalibration.rms > 0, time >= nextOutputMeasure,
              let sharp = lastSharp, admitsBandwidth || (plateReference == nil && !plateMeterBusy) else { return }
        let steadyBandwidth = !calibrating && plateReference != nil && confirmedRoomReference
            && bandwidth.settled && !outputChanged && replayProbe == nil
        nextOutputMeasure = time + (toneOpening.validFrame ? (steadyBandwidth ? 0.50 : 0.12) : 0.18)
        lastBandwidthGain = currentGain
        lastBandwidthBlur = currentBlur
        let t = personTransform
        let input = camera.clampedToExtent().transformed(by: CaptureLens.frameTransform(from: camera.extent.size)
            .concatenating(t)).cropped(to: ext)
        let mask = coverageImage(people)
        let generation = meterGeneration
        // A refreshed plate shares its mask with the camera meter. With a
        // cached plate, defer the GPU readback to the existing utility job.
        var measured: ([UInt8], Int, Int)?
        measurePlate(sharp, coverage: {
            let maskData = Self.meterCoverage(mask)
            measured = maskData
            return maskData
        }, renderQueue: renderQueue)
        guard admitsBandwidth else { return }
        let peak = Double(grainCalibration.rms), bands = grainCalibration.sensorBands
        let measuredBands = grainCalibration.measuredSensorBands
        meterBusy = true
        pendingBandwidthReadings.enter()
        DispatchQueue.global(qos: .utility).async { [measured] in
            let (coverage, width, height) = measured ?? Self.meterCoverage(mask)
            let reading = RoomBandwidth.read(input, coverage: coverage, columns: width, rows: height, person: true)
            renderQueue.async {
                defer { self.pendingBandwidthReadings.leave() }
                guard self.meterGeneration == generation else { return }
                self.meterBusy = false
                guard self.admitsBandwidth, let reading else { return }
                // Static fabric also registers in a spatial meter. Limit its
                // contribution using the independent, motion-screened exposure pairs.
                let camera = bands.map { reading.cameraReading(sensor: $0, measured: measuredBands) } ?? reading
                self.bandwidth.observe(.init(sharp: camera.sharp, noise: min(2*peak, camera.noise),
                                             midEdgeEnergy: self.realism.softness ? reading.midEdgeEnergy : 0,
                                             bandNoise: camera.bandNoise))
                if let reference = self.plateReference {
                    self.bandwidth.aim(reference: reference, applied: self.effectiveLensSoftness,
                                   appliedGrain: Double(self.grainCalibration.appliedRMS))
                }
            }
        }
    }
    private func matchPlateResidual() {
        guard let camera = bandwidth.camera.median, let reference = plateReference else { return }
        plateCleanup = protectedWallBlur == nil ? reference.cleanup(at: effectiveLensSoftness, detail: outputDetail, noise: camera.noise) : 0
    }

    var distCal: CGFloat = 0.85, headCal: CGFloat = 0, headBand: CGFloat = 0     // distance and head width (pixels) at the last face measure: between measures the head width gives the distance every frame
    // what the set bounces back on you: the colour of the set to your right minus to your left (a warm wood wall warms the cheek next to it)
    var bounce: [CGFloat] = [0, 0, 0]
    private(set) var lastSharp: CIImage?
    var lensFace: CGRect? {
        didSet { if lensFace == nil, oldValue != nil { lens.discardSamples() } }
    }
    private(set) var lastLensCost = 0.0
    private(set) var nextLensTime = -Double.infinity
    private var lensDue: Bool { lensFace != nil && (lastCaptureTime ?? 0) >= nextLensTime }

    /// Carry the camera fit while the new room is metered from its own plate.
    func keepCameraState(from previous: Stage, orientation: RoomOrientation) {
        framing = previous.framing
        layerFraming = previous.layerFraming
        roomCamera = previous.roomCamera
        cameraHalf = previous.cameraHalf
        cameraLight = previous.cameraLight
        frontLight = previous.frontLight
        roomMatch = previous.roomMatch
        captureResponse = previous.captureResponse
        captureLuma = previous.captureLuma
        toneOpening = previous.toneOpening
        seatHold = previous.seatHold
        mirror = permitsMirror && (orientation.mirror(forKeyX: authoredKeyX) ?? false)
        openingRim = orientation.confirmedRim
        sx.keepCameraLight(from: previous.sx, reflected: mirror != previous.mirror)
        roomExposure.restoreEV(previous.roomExposure.requestedEV, applied: previous.roomExposure.appliedEV)
        lastCameraExposure = previous.lastCameraExposure
        tone.startRoom(from: previous.tone)
        presenterBlack = previous.presenterBlack
        garment = previous.garment
        nextPresenterTime = previous.nextPresenterTime
        presenterMisses = previous.presenterMisses
        enteringRoom = previous.lastCaptureTime != nil
        toneLog = previous.toneLog
        sensorFit = previous.sensorFit
        shadowSide = previous.shadowSide
        capturePhoto = previous.capturePhoto
        measuredFX = previous.measuredFX
        nextMetadataTime = previous.nextMetadataTime
        lastCaptureTime = previous.lastCaptureTime
        faceLum = previous.faceLum
        recentPeople = previous.recentPeople
        detailConfidence = previous.detailConfidence
        bandwidth = previous.bandwidth
        bandwidth.interrupt()
        protectedWallBlur = previous.protectedWallBlur
        sharpnessCeiling = previous.sharpnessCeiling
        sharpnessCeiling.keepPersonHistoryForRoomSwitch()
        roomSharpnessProfile = nil
        nextCeilingTime = -.infinity
        lens = previous.lens
        lens.clearGoal()
        lensFace = previous.lensFace
        acceptedLowLight = previous.acceptedLowLight
        lastCameraSize = previous.lastCameraSize
        dist = previous.dist; distCal = previous.distCal
        headCal = previous.headCal; headBand = previous.headBand
        zoom = previous.zoom
        grainCalibration = previous.grainCalibration
        grainCalibration.rebaseFrame(to: 0)
        realTint = previous.realTint
        roll = previous.roll; rollNow = previous.rollNow
        lidAngle = previous.lidAngle; lidRef = previous.lidRef
        relight = previous.relight
        shape = previous.shape; follow3 = previous.follow3
        look3D = previous.look3D; measured = previous.measured; strength3 = previous.strength3
        relief = previous.relief; reliefPose = previous.reliefPose
        normals = previous.normals; normalsPose = previous.normalsPose
        finish = previous.finish; sway = previous.sway
    }

    // Prepare the incoming plate while the old room is still on screen. Both
    // rendering and metering use the same authored lights, framing and optics.
    func prepareRoomReference(on queue: DispatchQueue, completion: @escaping () -> Void) {
        guard finish, bandwidth.camera.median != nil, grainCalibration.activeAtlasID != nil else { completion(); return }
        if sx.on { stateStep() }
        let meanLight = max(zip(w, mean).map { $0 * $1 }.reduce(0,+), 1e-4)
        let expo = sx.driven ? (sx.seatOn ? m0 / meanLight : 1) : m0 / (0.6 * meanLight + 0.4 * m0)
        if sx.driven {
            roomBalance = meteredLight(levels: w, colors: sx.room, mired: sx.mNow, camera: sx.camNow,
                                       exposure: expo, daylight: sx.daylightShare).balance
        }
        let plate = sharpRoom(exposure: expo)
        measurePlate(plate.image.cropped(to: ext), coverage: {
            recentPeople.map { Self.meterCoverage(coverageImage($0)) } ?? ([0], 1, 1)
        }, renderQueue: queue, completion: completion)
    }

    func applyRoomReference(sameCamera: Bool) {
        guard sameCamera else { clearPlateReference(); return }
        guard let reference = plateReference else { return }
        bandwidth.aim(reference: reference, applied: effectiveLensSoftness,
                      appliedGrain: Double(grainCalibration.appliedRMS), roomChanged: true, carryGrain: realism.softness)
        matchPlateResidual()
    }

    private var toneStateDescription: String {
        let anchor = (tone.anchor ?? presenterBlack?.tail.y).map { String(format: "%.1f", 255 * $0) } ?? "none"
        let source = !toneOpening.settled ? "awaiting-camera" : tone.anchor == nil ? (presenterBlack == nil ? "none" : "torso-unmatched")
            : (presenterBlack == nil ? "held-torso" : "masked-torso")
        let room = URL(fileURLWithPath: directory).lastPathComponent
        let cctText = toneOpening.cameraCCT.map { String(format: "%.0fK", $0) } ?? "none"
        return String(format: "tone: set %@ blackOffset=%.1f followGain=%.3f seatGain=%.3f trimEV=%.2f windowCap=%@ anchor=%@ source=%@ materialP1=%@ toeShift=%.1f grainRMS=%.2f addedGrainRMS=%.2f grainChroma=%.2f/%.2f grainSource=%@ wbCast=%+.1fm camCCT=%@ frame=%@ daylightFit=%@ fill=%@",
                      room, tone.blackOffset, exp2(followEV),
                      roomExposure.seatGain, roomExposure.appliedEV, limitsGeneratedWindowLift && relight == 0 ? "on" : "off", anchor, source, roomMaterial.map { String(format: "%.1f", 255 * $0.tail.y) } ?? "none",
                      255 * (tone.value.destination.y - tone.value.source.y), grainCalibration.rms, grainCalibration.appliedRMS,
                      grainCalibration.chromaRMS.x, grainCalibration.chromaRMS.y, grainCalibration.source,
                      cameraLight.residual, cctText, toneOpening.reason, String(describing: tone.value.daylight), String(describing: tone.value.fill))
            + String(format: " frontRGB=%.2f/%.2f/%.2f windowShade=%.2f", frontLight.value.x, frontLight.value.y, frontLight.value.z, sx.windowShade)
    }

    func refitLens() {
        nextLensTime = -.infinity
        nextCeilingTime = -.infinity
        meterGeneration += 1
        meterBusy = false
        nextOutputMeasure = -.infinity
        lastBandwidthGain = nil
        lastBandwidthBlur = nil
        bandwidth.interrupt()
        lastFitBaseline = nil
        lens.discardSamples()
        lensFace = nil
        heldKey = ""
    }

    func discardCaptureReadings() {
        refitLens()
        clearPlateReference()
        recentPeople = nil
        detailConfidence = RoomBandwidth.DetailConfidence()
        shadowSide = 0
        bandwidth = RoomBandwidth.Fit()
        protectedWallBlur = nil
        sharpnessCeiling.reset()
        roomSharpnessProfile = nil
        lens = CameraLensFit()
        acceptedLowLight = nil
        lastCameraSize = nil
        grainCalibration = CameraGrain()
        toneOpening = CameraToneOpening()
        resetCameraTone()
        sx.resetCamera()
        subjectEdge.releaseBuffers()
        subjectEdge = SubjectEdge()
        shake.resetFollow()
    }

    /// The camera stops because nobody is looking. The room and the light are most likely the same when it starts again,
    /// so the readings stay. A real change of light is caught by the normal path once the camera is steady.
    func pauseCaptureReadings() {
        guard toneOpening.settled else { discardCaptureReadings(); return }
        toneOpening.suspend()
        captureResponse = CaptureResponse()
        interruptOpenMeasurements(preserveFaceWindow: false)
        refitLens()
        subjectEdge.releaseBuffers()
        subjectEdge = SubjectEdge()
        shake.resetFollow()
        lastCaptureTime = nil
        nextToneTime = -.infinity
        nextWhiteTime = -.infinity
        retryBackgroundFit = -.infinity
        nextPresenterTime = -.infinity
        presenterMisses = 0
        nextSurfaceTime = -.infinity
        nextMetadataTime = -.infinity
        nextLightTime = -.infinity
        sx.clearTimers()
        roomMatch.resetTimers()
    }

    private func interruptOpenMeasurements(preserveFaceWindow: Bool = false) {
        if !preserveFaceWindow { roomMatch.clearExposureWindow() }
        garment.interruptOpening()
        tone.interruptWhiteOpening()
        captureLuma.interruptPair()
        lens.discardSamples()
        grainCalibration.interruptPair()
    }

    private func resetCameraTone() {
        sensorFit = RoomRealism.Sensor()
        roomMaterial = nil
        roomMaterialKey = nil
        bareRoomLuma = nil
        roomSharpnessProfile = nil
        nextCeilingTime = -.infinity
        heldGradedB = nil
        heldGradedKey = nil
        realTint = [1,1,1]
        roomExposure.reset(trimEV: roomExposure.requestedEV, applied: roomExposure.appliedEV)
        lastCameraExposure = nil
        faceLum = nil
        garment = DarkMaterial.Opening()
        nextWhiteTime = -.infinity
        retryBackgroundFit = -.infinity
        heldKey = ""
        grainCalibration.recalibrate(at: calls)
        localWant = 0; localNow = 0; satWant = 1; satNow = 1
        cameraLight = CameraLight()
        frontLight = RoomRealism.FrontLight()
        roomBalance = SIMD3(repeating: 1)
        nextSurfaceTime = -.infinity
        nightReference = nil
        captureResponse = CaptureResponse()
        captureLuma = CaptureLuma()
        seatHold = SeatExposureHold()
        referenceExposure = RoomExposure()
        roomMatch = RoomMatch()
        tone = RoomTone()
        presenterBlack = nil
        nextPresenterTime = -.infinity
        presenterMisses = 0
        enteringRoom = false
        nextToneTime = -.infinity
    }

    var photoInteriorShare: Float {
        guard auto, sx.photoRoom, sx.personOn, sx.forced == nil, let lux = sx.lux else { return 0 }
        return Float(1 - StateRule.ramp(lux, StateRule.dimLux, StateRule.dayLux))
    }

    func observeToneOpening(_ sample: CaptureLuma.Sample?, metadata: [String: Double], at time: Double) {
        let wasReady = toneOpening.settled
        let wasValid = toneOpening.validFrame
        let wasSamplingCheeks = toneOpening.admitsCheeks
        let acceptedOptics = admitsBandwidth
        toneOpening.observe(sample, metadata: metadata, at: time)
        let exposureRamp = toneOpening.reason == "exposure"
        let hardwareBacklit: Float = {
            guard let exp = lastCameraExposure, let ratio = exp.backlitFaceRatio,
                  exp.isBrightMetered(lux: sx.lux), ratio < 0.65 else { return 0 }
            return Float(StateRule.ramp(0.65 - ratio, 0.0, 0.25))
        }()
        let sampleHarsh = sample?.subjectHarshness ?? 0
        let harshTarget = min(1.0, max(hardwareBacklit, sampleHarsh))
        tone.observeHarshness(harshTarget)
        sx.observeBilateral(Double(sample?.subjectBilateral ?? 0), seconds: captureInterval)
        if admitsBandwidth || exposureRamp {
            if let noise = sample?.backgroundNoise {
                grainCalibration.observeBackground(noise)
                if CameraGrain.traceTexture { print("meter24", calls, noise) }
            }
            if let shadow = sample?.backgroundShadowNoise {
                grainCalibration.observeBackgroundShadow(shadow, exposureRamp: exposureRamp)
                if CameraGrain.traceTexture { print("meter24-shadow", calls, shadow, exposureRamp) }
            }
        }
        if realism.softness, toneOpening.hasHardwareCCT {
            let adjusting = toneOpening.reason == "AWB" || toneOpening.reason == "AE" || toneOpening.reason == "exposure"
            detailConfidence.observe(stable: toneOpening.validFrame, adjusting: adjusting, seconds: captureInterval)
        }
        if wasReady && !toneOpening.settled {
            resetCameraTone()
            sx.resetCamera()
        }
        if acceptedOptics && !admitsBandwidth {
            meterGeneration += 1
            meterBusy = false
            nextOutputMeasure = -.infinity
        }
        if wasValid && !toneOpening.validFrame {
            interruptOpenMeasurements(preserveFaceWindow: toneOpening.admitsCheeks)
        } else if wasSamplingCheeks && !toneOpening.admitsCheeks {
            roomMatch.clearExposureWindow()
        }
        if toneOpening.validFrame {
            if sx.driven {
                captureLuma.observe(sample, seconds: wasReady ? captureInterval : 0)
                if let warmth = sample?.backgroundWarmth { tone.observeBackgroundWarmth(warmth) }
            }
            // A camera can open several stops below its settled exposure.
            // Admit the hardware reference on the same frames as the image meter.
            if realism.exposure {
                sensorFit.observe(seconds: metadata["exposureSeconds"] ?? capturePhoto.seconds,
                                  iso: metadata["iso"] ?? capturePhoto.iso, kelvin: toneOpening.cameraCCT,
                                  lumaEV: captureLuma.exposureEV, dt: captureInterval)
            }
            let hardwareOwnsWB = toneOpening.hasHardwareCCT && sx.roomK != nil
            if hardwareOwnsWB || captureResponse.castTarget == .zero {
                let isp = CameraLight.ispResidual(
                    ambientKelvin: sx.roomK,
                    cameraCCT: toneOpening.cameraCCT,
                    gainRatio: toneOpening.awbGainRatio
                )
                let ambientGlare = sx.roomK != nil && toneOpening.cameraCCT != nil && isp == nil
                cameraLight.observe(isp, ambientGlare: ambientGlare)
            }
        }
    }
    var grainCalibration = CameraGrain()
    // G: the room behind the person comes from the plates, or is drawn live from splats (SplatRoom.swift). Nothing else changes.
    var splat: SplatRoom?, useSplat = false
    // In splat mode the lid turns the splat camera for real. It starts at the set camera (tilt0), so both sources line up at the switch;
    // from then on it follows how far the lid moved since the switch.
    var lidAngle: CGFloat = 0, lidRef: CGFloat = 0, roomTilt: CGFloat = 8, roomTiltNow: CGFloat = 8
    let splatHold = ProcessInfo.processInfo.environment["SPLAT_HOLD"] != "0"      // SPLAT_HOLD=0: draw the splat every frame (to time it)
    var roomText: String { splat == nil ? "" : (useSplat ? String(format: " · ROOM: splat (%@, cámara %.1f°, %.1f ms, sin dibujar %d)", splat!.file, roomTiltNow, splat!.ms, splat!.misses) : " · ROOM: plates") }
    func setRoom(splat on: Bool) {
        useSplat = on && splat != nil; lidRef = lidAngle; roomTilt = tilt0; roomTiltNow = tilt0; heldKey = ""
        logLine(useSplat ? "ROOM: splat (\(splat!.file))" : "ROOM: plates")
    }
    var realTint: [CGFloat] = [1, 1, 1]            // from the Mac's light sensor: takes out part of the colour the real room's light leaves on the person
    var wb: [CGFloat] = [1, 1, 1]                  // white balance of the set camera, from the set's own light
    var faceLum: Double?
    var captureResponse = CaptureResponse()
    var captureLuma = CaptureLuma()
    var roomExposure=RoomExposure()
    var lastCameraExposure: CameraExposure?
    private let limitsGeneratedWindowLift: Bool
    var lastCaptureTime: Double?
    var captureInterval=0.0
    var cameraLight = CameraLight()
    private(set) var roomBalance = SIMD3<Float>(repeating: 1)
    private var surfaceMeter: RoomSurfaceMeter?
    private var activeWall = WallMeterResponse(), referenceWall = WallMeterResponse()
    private var referenceExposure = RoomExposure()
    private var nightReference: (seat: Double, ratio: Float)?
    private var authoredWallLuma: [String: Float] = [:]
    private var nextSurfaceTime = -Double.infinity
    var nextLightTime = -Double.infinity
    var nextMetadataTime = -Double.infinity
    var capturePhoto=CapturePhotometry()
    var measuredFX:Double?
    var setGain: CGFloat { toneOpening.settled ? roomExposure.value : 1 }
    private var followEV: Double { realism.exposure ? sensorFit.ev : captureLuma.exposureEV }
    var cameraGain: CGFloat { setGain * CGFloat(exp2(followEV)) }
    var m0: CGFloat { max(mean0 - base[1] * mean[1] * (1 - keyK), 1e-4) }
    /// set.json "key": scale for the key light. The key falls mostly on the person; too strong and the app, which exposes for the face, shows the room at half brightness (it read as night in daylight).
    var keyK: CGFloat = 1
    var dayNow: CGFloat = 1                        // how much daylight the set has now (0 night, 1 day): a lit lamp in full daylight says evening, so the lamp comes down by day
    var luxDay: CGFloat = 0                        // from the same sensor: a bright real room (300 lux and more) keeps the set in daylight after the clock says dusk
    var roomDay: CGFloat = 1                       // from the Mac's light sensor: a dark real room pulls the set's daylight down with it
    var finish = true
    let sunGain: CGFloat = 3.0                     // the sun patch has to stand clear of the daylight already on the wall
    // While nothing changes (lights settled, camera still) the finished room is kept as one image: per frame only the person is worked on.
    private var heldKey = "", heldB: CIImage?, heldGlow: CIImage?, heldPlant: CIImage?, heldSunFree: CIImage?, heldShade: CIImage?
    var heldFrames = 0, liveFrames = 0
    var tapOn = false, taps: [String: CIImage] = [:]      // test bench: inner pictures of the last frame (see Synth.swift)
    private let t0 = CACurrentMediaTime()
    // A set rendered wider than the webcam ("over" in set.json) can turn its camera: tilt0 is the angle it was rendered at,
    // tilt comes from the lid when available. tiltNow eases towards it.
    let directory: String
    // In an exposed recipe the existing Reinhard shoulder approaches display white
    // asymptotically. A finite white point would turn the whole lamp pool pure white.
    private var roomWhitePoint: CGFloat { sx.driven ? .infinity : CamLook.whitePoint }
    private lazy var neutralResponse = RoomView.ExposureResponse(view: roomView, whitePoint: roomWhitePoint)
    private let roomView: RoomView
    private let geometry: RoomGeometry
    var over: CGSize { geometry.over }
    var tilt0: CGFloat { geometry.tilt }
    var tilt: CGFloat, tiltNow: CGFloat
    var wide: CGRect { CGRect(x: 0, y: 0, width: (W * over.width).rounded(), height: (H * over.height).rounded()) }
    var moves: Bool { geometry.moves }
    var framingDrop: CGFloat { H * geometry.dropFraction }
    var tiltRange: ClosedRange<CGFloat> { geometry.tiltRange(aspect: W / H) }
    var viewHalf: CGFloat { geometry.viewHalf }
    func roomPitch(_ physical: CGFloat, plate: Bool = true) -> CGFloat {
        let crop = roomCrop
        return geometry.composedPitch(physical, aspect: W/H, framing: roomCamera.framing,
                                      drop: plate ? geometry.dropFraction : 0,
                                      cropScale: crop.d, cropOffsetY: crop.ty / H)
    }
    // The set renders the authored view with extra width and height ("over") at the same focal length.
    var renderTangent: CGFloat { geometry.tangent }

    var roomCamera = RoomCamera()
    var framing = CameraFraming.neutral {
        didSet {
            if oldValue != framing {
                heldKey = ""
                lastSharp = nil
                nextLensTime = -.infinity
                lens.discardSamples()
                subjectEdge.releaseBuffers()
                subjectEdge = SubjectEdge() // A camera-side crop moves previously observed wall pixels.
            }
        }
    }
    var cameraHalf = CGFloat(CaptureLens.nominalHalf)
    /// The camera's roll (degrees, + = the picture shows the room turned clockwise): a Mac on a knee or a crooked stand. The set turns the same way as you do.
    var roll: CGFloat = 0, rollNow: CGFloat = 0
    /// set.json "pan": -1...1, how far towards the right (+) or left edge of the wide render the picture is taken. Room 04's window sits in the right margin.
    var pan: CGFloat = 0
    /// The wide render as the camera sees it when it looks up `tiltNow` degrees: a pure rotation, so an exact re-projection.
    /// Then pan, roll and the camera shake, kept inside the render (Shake.swift, Stage.placed).
    var roomSensorTransform: CGAffineTransform {
        roomCamera.transform(width: W, height: H, mirror: mirror)
    }

    private enum PlateProjection: Equatable {
        case affine(CGAffineTransform)
        case perspective([CGPoint], placement: CGAffineTransform?, sensor: CGAffineTransform)

        func apply(to image: CIImage) -> CIImage {
            switch self {
            case .affine(let transform):
                return image.transformed(by: transform)
            case .perspective(let corners, let placement, let sensor):
                let seen = image.applyingFilter("CIPerspectiveTransform", parameters: [
                    "inputTopLeft": CIVector(cgPoint: corners[3]), "inputTopRight": CIVector(cgPoint: corners[2]),
                    "inputBottomLeft": CIVector(cgPoint: corners[0]), "inputBottomRight": CIVector(cgPoint: corners[1]),
                ])
                return placement.map { seen.transformed(by: $0).transformed(by: sensor) } ?? seen
            }
        }
    }

    private func plateProjection(extent: CGRect, sensor: CGAffineTransform) -> PlateProjection {
        guard moves else {
            let e = wide
            let q = [CGPoint.zero, CGPoint(x: e.width, y: 0), CGPoint(x: e.width, y: e.height), CGPoint(x: 0, y: e.height)]
            let normalize = CGAffineTransform(scaleX: e.width / extent.width, y: e.height / extent.height)
            return .affine(normalize.concatenating(placement(quad: q, panMargin: 0)).concatenating(sensor))
        }
        let q = renderQuad(tilt: tiltNow)
        let t = placement(quad: q, panMargin: W * (over.width - 1) / 2)
        // Project directly from the native EXR when cropping. Keep the original
        // sampling path at unity, including the original interpolation at roll.
        let direct = roomCrop.a != 1
        let corners = direct ? q.map { $0.applying(t).applying(sensor) } : q
        return .perspective(corners, placement: direct ? nil : t, sensor: direct ? .identity : sensor)
    }

    func view(_ im: CIImage, sensor: CGAffineTransform = .identity) -> CIImage {
        plateProjection(extent: im.extent, sensor: sensor).apply(to: im)
    }

    private func shadowDepth(_ source: CIImage, sensor: CGAffineTransform, shift: CGAffineTransform) -> CIImage {
        let projection = plateProjection(extent: source.extent, sensor: sensor)
        if let held = heldShadowDepth, held.source === source, held.projection == projection, held.shift == shift {
            return held.image
        }
        let image = projection.apply(to: source).cropped(to: setExt).transformed(by: shift)
        heldShadowDepth = (source, projection, shift, image)
        return image
    }

    init?(dir: String) {
        guard sum4Kernel != nil, stageKernel != nil, facingKernel != nil, sideKernel != nil, sideMeanKernel != nil, wrapKernel != nil else { logLine("stage: kernels failed"); return nil }
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let metadata = RoomCatalog.metadata(in: URL(fileURLWithPath: dir))
        guard let metadata, let projection = RoomGeometry(metadata) else { logLine("stage: invalid set geometry"); return nil }
        guard let view = RoomView(field: metadata["view"], directory: URL(fileURLWithPath: dir)) else {
            logLine("stage: invalid room view in " + dir); return nil
        }
        roomView = view
        let json: [String: Any]? = metadata          // optional room features below
        limitsGeneratedWindowLift = RoomExposure.limitsGeneratedWindowLift(
            folder: URL(fileURLWithPath: dir).lastPathComponent, metadata: metadata,
            enabled: ProcessInfo.processInfo.environment["ROOM_WINDOW_EXPOSURE_GUARD"] != "0")
        directory = dir
        permitsMirror = RoomPrint.permitsMirror(in: URL(fileURLWithPath: dir))
        geometry = projection
        tilt = projection.tilt; tiltNow = projection.tilt
        wallMetres = json?["wall"] as? Double

        if let k = json?["key"] as? Double { keyK = CGFloat(k) }
        if let k = json?["pan"] as? Double { pan = CGFloat(min(max(k, -1), 1)) }
        let dirURL = URL(fileURLWithPath: dir)
        guard let windowURL = RoomCatalog.plateURL(named: "bg_window", in: dirURL),
              let native = CIImage(contentsOf: windowURL) else { return nil }
        if realism.shadow || realism.veil,
           let spec = metadata["depth_map"] as? [String: Any] ?? metadata["depth"] as? [String: Any],
           spec["unit"] as? String == "meters", spec["file"] as? String == "depth.exr",
           let map = CIImage(contentsOf: dirURL.appendingPathComponent("depth.exr"), options: [.colorSpace: NSNull()]),
           abs(map.extent.width / map.extent.height - native.extent.width / native.extent.height) < 0.01 {
            metricDepth = map
        }
        let plateScales = RoomCatalog.plateScales(in: dirURL)
        let big = CGRect(origin: .zero, size: native.extent.size)
        plateStore = StagePlateStore(plateExtent: big)
        // Temporary pool for materializing active plates during init; flushed immediately on exit.
        let platePool = BufPool(Int(big.width), Int(big.height))
        defer { platePool.flush() }

        func rawPlate(_ n: String) -> (image: CIImage, source: StagePlateStore.Source)? {
            guard let url = RoomCatalog.plateURL(named: n, in: dirURL) else { return nil }
            let canonical = url.standardizedFileURL
            let gain = canonical.pathExtension.lowercased() == "heic" ? (plateScales[n] ?? 1.0) : 1.0
            guard let im = StagePlateStore.loadRaw(url: canonical, gain: gain) else { return nil }
            return (im, StagePlateStore.Source(url: canonical, gain: gain))
        }
        func load(_ n: String) -> CIImage? {
            autoreleasepool {
                guard let raw = rawPlate(n) else { return nil }
                let s = raw.image.transformed(by: CGAffineTransform(scaleX: big.width / raw.image.extent.width, y: big.height / raw.image.extent.height))
                return platePool.keep(s, big, space)
            }
        }
        func loadNativeAverage(_ n: String) -> [Float]? {
            autoreleasepool {
                guard let raw = rawPlate(n) else { return nil }
                return average(raw.image)
            }
        }

        var baseFgHasAlpha = false
        for n in Stage.names {
            guard let rawBg = rawPlate("bg_" + n),
                  let fa = loadNativeAverage("fg_" + n),
                  let px = loadNativeAverage("person_" + n) else {
                logLine("stage: missing passes for \(n)"); return nil
            }
            if fa[3] >= 1e-4 { baseFgHasAlpha = true }
            plateStore.append(source: rawBg.source)
            let l = CGFloat(0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2])
            mean.append(l / CGFloat(max(px[3], 1e-4)))
            col.append(l > 1e-6 ? [CGFloat(px[0]) / l, CGFloat(px[1]) / l, CGFloat(px[2]) / l] : [1, 1, 1])
            let rp = average(rawBg.image); room.append([CGFloat(rp[0]), CGFloat(rp[1]), CGFloat(rp[2])])
        }
        mean0 = zip(base, mean).map { $0 * $1 }.reduce(0, +)
        fgEmpty = !baseFgHasAlpha
        if !fgEmpty {
            fg = Stage.names.compactMap { load("fg_" + $0) }
        }
        if let suns = json?["suns"] as? [[String: Any]] {
            for (i, sn) in suns.enumerated() {
                guard let rawBg = rawPlate("bg_sun\(i)"),
                      let px = loadNativeAverage("person_sun\(i)"),
                      let h = sn["hour"] as? Double, let d = sn["dir"] as? [Double], d.count == 2 else { break }
                plateStore.append(source: rawBg.source); sunFree.append(load("bg_sun\(i)n"))
                let l = CGFloat(0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2])
                mean.append(l / CGFloat(max(px[3], 1e-4)))
                col.append(l > 1e-6 ? [CGFloat(px[0]) / l, CGFloat(px[1]) / l, CGFloat(px[2]) / l] : [1, 1, 1])
                let rp = average(rawBg.image); room.append([CGFloat(rp[0]), CGFloat(rp[1]), CGFloat(rp[2])])
                sunHours.append(CGFloat(h)); w.append(0); target.append(0); sunDirs.append(CGPoint(x: d[0], y: d[1])); lightNames.append("sun\(i)")
                depth.append(CGFloat(sn["depth"] as? Double ?? 0))
            }
        }
        x0 = bg.count
        for o in (json?["lights"] as? [[String: Any]]) ?? [] {
            guard let nm = o["name"] as? String, !nm.isEmpty, !lightNames.contains(nm) else { logLine("stage: extra light without a name of its own, left out (\(o["name"] ?? "?"))"); continue }
            guard let rawBg = rawPlate("bg_" + nm), let px = loadNativeAverage("person_" + nm) else { logLine("stage: extra light \(nm) left out, bg_\(nm).exr or person_\(nm).exr is missing"); continue }
            let l = CGFloat(0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2])
            mean.append(l / CGFloat(max(px[3], 1e-4)))
            col.append(l > 1e-6 ? [CGFloat(px[0]) / l, CGFloat(px[1]) / l, CGFloat(px[2]) / l] : [1, 1, 1])
            let rp = average(rawBg.image); room.append([CGFloat(rp[0]), CGFloat(rp[1]), CGFloat(rp[2])])
            let d = (o["dir"] as? [Double]).flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil } ?? .zero, lv = CGFloat(o["base"] as? Double ?? 0)
            extras.append(ExtraLight(name: nm, at: bg.count, base: lv, with: (o["role"] as? String).flatMap { Stage.names.firstIndex(of: $0) }, dir: d, depth: CGFloat(o["depth"] as? Double ?? 0), spec: o))
            plateStore.append(source: rawBg.source)
            let extraFg: CIImage? = (loadNativeAverage("fg_" + nm).map { $0[3] >= 1e-4 } ?? false) ? load("fg_" + nm) : nil
            fgMore.append(extraFg); w.append(lv); target.append(lv); lightNames.append(nm); depth.append(extras.last!.depth)
            mean0 += lv * mean.last!
        }
        // no foreground at all (nothing stands in front of the person in any light): that part of the mix is skipped
        if fgEmpty { fgEmpty = fgMore.allSatisfy { $0 == nil }; if !fgEmpty { fg = (0..<4).compactMap { load("fg_" + Stage.names[$0]) } } }
        // Fixtures (States.swift): every fixture is a pass with a level and a kelvin. Those the lists above already hold (the four, the suns)
        // keep their place; the others come after the extra lights. SET_STATES=0: none of this, the set as before.
        if let fxs = json?["fixtures"] as? [[String: Any]], ProcessInfo.processInfo.environment["SET_STATES"] != "0" {
            let l3 = json?["lights3d"] as? [String: Any], h3 = (l3?["head"] as? [Double]).flatMap { $0.count == 3 ? SIMD3($0[0], $0[1], $0[2]) : nil }
            func file(_ a: Any?, _ d: String) -> String {
                ((a as? String) ?? d)
                    .replacingOccurrences(of: ".exr", with: "")
                    .replacingOccurrences(of: ".heic", with: "")
            }
            var day: CGFloat = 0
            for f in fxs {
                guard let nm = f["name"] as? String, !nm.isEmpty else { continue }
                let spec = (json?["lights"] as? [[String: Any]])?.first { $0["name"] as? String == nm }
                let baseDir = (json?["dirs"] as? [[Double]]).flatMap { ds in
                    Stage.names.firstIndex(of: nm).flatMap { ds.indices.contains($0) ? ds[$0] : nil }
                }
                let declaredDir = f["dir"] as? [Double] ?? spec?["dir"] as? [Double] ?? baseDir
                let source = SeatSource.read(l3?[nm], head: h3) ?? declaredDir.flatMap { d in
                    d.count == 2 ? SeatSource(direction: CGPoint(x: d[0], y: d[1]), kind: f["type"] as? String ?? "area") : nil
                }
                var at = lightNames.firstIndex(of: nm)
                if at == nil {
                    guard let rawBg = rawPlate(file(f["pass"], "bg_" + nm)) else { logLine("stage: fixture \(nm) left out, its pass is missing"); continue }
                    if let px = (f["person"] as? String).flatMap({ loadNativeAverage(file($0, "")) }) {
                        let l = CGFloat(0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2])
                        mean.append(l / CGFloat(max(px[3], 1e-4))); col.append(l > 1e-6 ? [CGFloat(px[0]) / l, CGFloat(px[1]) / l, CGFloat(px[2]) / l] : [1, 1, 1])
                    } else {
                        if let declared = (f["person"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !declared.isEmpty {
                            logLine("stage: fixture \(nm) person pass \(declared) is missing")
                        }
                        mean.append(0); col.append([1, 1, 1]); sx.noPerson.insert(nm)
                    }          // it lights nothing at the seat (the view through the window)
                    let rp = average(rawBg.image); room.append([CGFloat(rp[0]), CGFloat(rp[1]), CGFloat(rp[2])])
                    at = bg.count; plateStore.append(source: rawBg.source); w.append(0); target.append(0); lightNames.append(nm)
                    sx.moreDirs.append(source?.direction ?? .zero)
                }
                guard let i = at else { continue }
                if i < 4 && fg.count == 4 {
                    if average(fg[i])[3] >= 1e-4 { sx.fg[i] = fg[i] }
                } else if let fa = loadNativeAverage("fg_" + nm), fa[3] >= 1e-4, let fgi = load("fg_" + nm) {
                    sx.fg[i] = fgi
                }
                let sun = nm.hasPrefix("sun") || source?.kind == "sun"
                if sun { if i >= 4, i < x0, let fr = sunFree[i - 4] { sx.free[i] = fr } else if let fr = load(file(f["pass"], "bg_" + nm) + "n") { sx.free[i] = fr } }
                let lv = CGFloat(f["level"] as? Double ?? 1), k = f["kelvin"] as? Double ?? PersonLight.neutralK, lit = f["on"] as? Bool ?? true
                // a plate that already has a colour says so: "3800 K in the plate"
                let baked = (f["plate"] as? String).flatMap { Double($0.prefix { $0.isNumber }) }.flatMap { $0 > 500 ? $0 : nil }
                sx.fixtures.append(StateMix.Fixture(name: nm, at: i, level: lv, mired: 1e6 / max(k, 500), baked: baked, sun: sun, lit: lit, source: source))
                w[i] = lit ? lv : 0; target[i] = w[i]; if i < 4 { base[i] = lv }
                day += w[i] * mean[i]
            }
            if sx.on {
                // Zero any legacy base slots (0..<4) not declared in set.json fixtures.
                let owned = Set(sx.fixtures.map(\.at))
                for i in 0..<min(4, w.count) where !owned.contains(i) { w[i] = 0; target[i] = 0 }
                mean0 = day; fgEmpty = sx.fg.isEmpty
            }
        }
        auto = !sunHours.isEmpty || sx.on
        // A static plant is already photographed in the room plates. Its separate
        // matte is needed only to animate leaves or protect them from moving shade.
        if !plantStill || !sx.free.isEmpty || sunFree.contains(where: { $0 != nil }) {
            plant = load("plant")
        }
        if let j = json {
            if let h = j["hot"] as? [Double], h.count == 2 { hot = CGPoint(x: h[0], y: h[1]) }
            if let ds = j["dirs"] as? [[Double]], ds.count == 4 { dirs = ds.map { CGPoint(x: $0[0], y: $0[1]) } }
            if let dp = j["depth"] as? [Double], dp.count == 4 { depth = dp.map { CGFloat($0) } }
        }
        readLights3(json)
        readPersonBank(dir: dir, json: json)
        dirs += sunDirs + extras.map { $0.dir } + sx.moreDirs
        readStates(json)
        if sx.recoverNightView, sx.segmentation == nil,
           let sky = sx.fixtures.first(where: { $0.name == "sky" }),
           let lamp = sx.fixtures.first(where: { $0.name == "lamp" }),
           let skySource = plateStore.sources[sky.at], let lampSource = plateStore.sources[lamp.at],
           let outside = StagePlateStore.loadRaw(url: skySource.url, gain: skySource.gain),
           let inside = StagePlateStore.loadRaw(url: lampSource.url, gain: lampSource.gain) {
            sx.segmentation = RoomRealism.splitGlass(sky: outside, lamp: inside, context: ciContext)
        }
        // Legacy rooms store the window in the first pass. Resolve once so a
        // recipe change cannot flip the stage in the middle of a call.
        authoredKeyX = sx.orientationKey(mean: mean) ?? Double(dirs[0].x)
        // Materialize only currently active background plates (deduplicated by file URL + gain).
        // Inactive plates stay unallocated until needed on demand by bgPlate(at:).
        for i in bg.indices where w[i] > 0.001 {
            _ = plateStore.materialize(at: i, space: space, pool: platePool, context: ciContext)
        }
        if sx.driven {
            // Meter inactive fixtures through a single reused scratch IOSurface, flushed on exit.
            var meterScratchPool: BufPool?
            defer { meterScratchPool?.flush() }
            surfaceMeter = RoomSurfaceMeter(
                directory: URL(fileURLWithPath: dir),
                geometry: geometry,
                cameraHeight: metadata["cam_z"] as? Double,
                fixtures: sx.fixtures,
                cameraOnly: sx.noPerson,
                plateSize: big.size,
                context: ciContext,
                plate: { index in
                    self.plateStore.meterPlate(at: index, space: space, scratchPool: {
                        if let existing = meterScratchPool { return existing }
                        let created = BufPool(Int(big.width), Int(big.height))
                        meterScratchPool = created
                        return created
                    }, context: ciContext)
                }
            )
        }
        logLine("stage: leaf shadows \(sunFree.filter { $0 != nil }.count) · \(sunHours.count) suns, plant \(plant != nil), foreground \(fgEmpty ? "empty" : "yes")")
        if !extras.isEmpty { logLine("stage: \(extras.count) extra lights: " + extras.map { String(format: "%@ (%@, level %.2f)", $0.name, $0.with.map { "with " + Stage.names[$0] } ?? "fill", $0.base) }.joined(separator: ", ")) }
        logLine("stage loaded: person brightness per light \(mean.map { String(format: "%.3f", $0) }) · light sides \(dirs.map { String(format: "%.2f", $0.x) })")
    }

    /// Return the linear IOSurface plate for `index`, lazily decoding and deduplicating by source URL.
    func bgPlate(at index: Int) -> CIImage {
        plateStore.plate(at: index, space: lin, context: ciContext)
    }

    /// Unique materialized background IOSurface plates currently held by this stage.
    var residentBackgroundPlateCount: Int {
        plateStore.residentUniqueCount
    }

    /// Flush excess IOSurfaces from held-room pools without evicting resident images.
    func flushHoldPools() {
        for pool in holdPools.values { pool.flush() }
    }

    /// Release re-materializable GPU surfaces (plates, held renders, pools, edge history) while keeping calibrated room state.
    func releaseIdleMemory() {
        #if LIGHT_METER
        lightMeter.reset()
        #endif
        plateStore.releaseIdlePlates()
        heldKey = ""
        heldB = nil
        heldGlow = nil
        heldPlant = nil
        heldSunFree = nil
        heldShade = nil
        heldOver = nil
        heldGradedB = nil
        heldGradedKey = nil
        lastSharp = nil
        tonePlate = nil
        referenceGlare = nil
        relief = nil
        normals = nil
        recentPeople = nil
        taps.removeAll()
        for pool in holdPools.values { pool.flush() }
        holdPools.removeAll()
        subjectEdge.releaseBuffers()
    }

    /// Keep a finished image on the GPU in a pooled half-float IOSurface.
    private func hold(_ im: CIImage, _ r: CGRect? = nil) -> CIImage? {
        let ext = r ?? self.ext
        let sizeKey = SIMD2(Int(ext.width), Int(ext.height))
        let pool = holdPools[sizeKey] ?? {
            let p = BufPool(sizeKey.x, sizeKey.y)
            holdPools[sizeKey] = p
            return p
        }()
        guard let pb = pool.make() else { return nil }
        // Pixel buffers start at (0, 0). Put the entire padded crop there before rendering, then restore its world origin.
        let local = im.cropped(to: ext).transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        ciContext.render(local, to: pb, bounds: CGRect(origin: .zero, size: ext.size), colorSpace: lin)
        let held = CIImage(cvPixelBuffer: pb, options: [.colorSpace: lin])
        return ext.origin == .zero ? held : held.transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))      // a padded area (setExt) starts below zero
    }
    func clockNow() {
        // 6. sunrise and sunset for today, where the Mac's time zone is. DATE=2026-06-21 fixes the day, for testing.
        let env = ProcessInfo.processInfo.environment, tz = TimeZone.current
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"; fmt.timeZone = tz; fmt.locale = Locale(identifier: "en_US_POSIX")
        let day = env["DATE"].flatMap { fmt.date(from: $0) }.map { $0.addingTimeInterval(12 * 3600) } ?? Date()
        let dayKey = fmt.string(from: day) + tz.identifier
        if dayKey != sunLogged {                    // once a day (and when the Mac changes time zone), not at every look at the clock
            sunLogged = dayKey
            let place = zonePlace(tz, at: day), sun = sunTimes(date: day, tz: tz, lat: place.lat, lon: place.lon)
            sunLat = place.lat; sunLon = place.lon; sunDay = day
            dayRise = CGFloat(sun.rise); daySet = CGFloat(sun.set)
            logLine(String(format: "sun: %@, latitude %.1f (%@): sunrise %02d:%02d, sunset %02d:%02d", fmt.string(from: day), place.lat, place.from, Int(sun.rise), Int((sun.rise - floor(sun.rise)) * 60), Int(sun.set), Int((sun.set - floor(sun.set)) * 60)))
        }
        if let h = env["HOUR"].flatMap(Double.init) { hour = CGFloat(h); return }      // HOUR=18.5 fixes the time, for testing
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date()); hour = CGFloat(c.hour ?? 12) + CGFloat(c.minute ?? 0) / 60 }
    /// 6. The wall clock as an hour of the set's own day: real sunrise falls on the set's dawn, real sunset on its dusk, the day in between is
    /// stretched to fit, and the night keeps its length. In June at 40 north the set is still in daylight at 21:00; in December it is dark at 18:00.
    func setHour(_ h: CGFloat) -> CGFloat {
        let r = dayRise, s = daySet; guard camSun, s - r > 1 else { return h }       // no day at all (polar night): the clock as it is
        if h < r { return CamLook.setDawn - (r - h) }
        if h > s { return CamLook.setDusk + (h - s) }
        return CamLook.setDawn + (h - r) / (s - r) * (CamLook.setDusk - CamLook.setDawn)
    }
    /// The four base lights by hand (keys D, N, 1-4): the clock stops driving them.
    func manual(_ v: [CGFloat], sun: Int? = nil) { auto = false; timelapse = false; for i in 0..<x0 { target[i] = i < 4 ? v[i] : (i - 4 == sun ? sunGain : 0) } }
    /// Lights for the time of day: sky, daylight fill and room light fade at dusk, and the sun passes from one rendered position to the next.
    func schedule() {
        func ss(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat { let t = min(max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t) }
        // The clock alone made the set go dusky at 17:48 behind a face in a 600 lux room. The measured room light wins while the sun can still be up.
        let h = setHour(hour), day = max(ss(6.5, 8.5, h) * (1 - ss(16.2, 19.5, h)), luxDay * ss(5.5, 6.5, h) * (1 - ss(19.5, 21, h))) * roomDay      // the room's own daylight goes down early, so the low sun stands out
        let ns = sunHours.count; dayNow = day
        target[0] = 0.04 + 0.96 * day; target[1] = 0.7 * keyK * follow * day; target[3] = 0.5 + 0.5 * day
        if camSun, ns > 0 {
            // 6. One sun, one patch. The rendered sun nearest in time is held; mixing two neighbours showed two patches on the wall at once.
            // At the change the old patch goes out first and the new one comes up after it, as when a cloud passes. The sun is weak for the
            // first hour after sunrise and the last before sunset.
            let near = (0..<ns).min { abs(sunHours[$0] - h) < abs(sunHours[$1] - h) }!
            let level = sunGain * ss(CamLook.setDawn, CamLook.setDawn + 1, h) * (1 - ss(CamLook.setDusk - 1, CamLook.setDusk, h))
            let alone = (0..<ns).allSatisfy { $0 == near || w[4 + $0] <= 0.02 }
            for i in 0..<ns { target[4 + i] = i != near ? 0 : (alone ? level : min(w[4 + i], level)) }
        } else {
            for i in 0..<ns {
                let a = i > 0 ? sunHours[i - 1] : sunHours[0] - 2, b = sunHours[i], c = i < ns - 1 ? sunHours[i + 1] : sunHours[ns - 1] + 1.2
                target[4 + i] = sunGain * (h > a && h <= b ? (h - a) / (b - a) : (h > b && h < c ? 1 - (h - b) / (c - b) : 0))
            }
        }
    }
    /// EXTRA=name:gain,name:gain: extra lights by hand (tests). An empty gain gives the light back to its own level.
    func setExtra(_ s: String) {
        for part in s.split(separator: ",") {
            let kv = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let nm = kv.first, extras.contains(where: { $0.name == nm }) else { logLine("extra light: this set has no light called \(part) (it has: \(extras.map { $0.name }.joined(separator: ", ")))"); continue }
            extra[nm] = kv.count > 1 ? Double(kv[1]).map { CGFloat(max($0, 0)) } : nil
        }
        logLine("extra lights by hand: \(extra.sorted { $0.key < $1.key }.map { String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: ", "))")
    }
    var extraText: String { let on = extras.filter { w[$0.at] > 0.001 }; return sx.text + (on.isEmpty ? "" : " · luces extra: " + on.map { String(format: "%@ %.2f", $0.name, w[$0.at]) }.joined(separator: ", ")) }
    var clockText: String { sunHours.isEmpty ? "" : String(format: " · %02d:%02d%@", Int(hour), Int((hour - floor(hour)) * 60), timelapse ? " (día rápido)" : (auto ? "" : " (manual)")) }

    /// Develop a reference plate with the current room transfer curve and gain.
    private func lensReference(_ image: CIImage, gain: Double? = nil, glare: CIImage? = nil) -> CIImage {
        let center = CIVector(x:W/2, y:H/2)
        let blank = CIImage(color:.black).cropped(to:ext)
        let params = CIVector(x:camCurve ? CamLook.shoulderStart : 1e6, y:camCurve ? roomWhitePoint : 2e6,
                              z:camCurve ? CamLook.whiteAt : 0, w:finish ? 0.14 : 0)
        let balance = roomBalance
        let balanced = scaled(image, [CGFloat(balance.x), CGFloat(balance.y), CGFloat(balance.z)])
        let gain = CGFloat(gain ?? Double(setGain))
        guard camCurve || glare != nil || !roomView.usesCameraCurve else { return scaled(balanced, [gain, gain, gain]) }
        return roomView.render(balanced, glare: glare ?? blank, sensor: params, center: center, gain: gain, extent: ext)
    }

    private func matchDisplayResponse(_ image: CIImage) -> CIImage {
        guard localNow != 0 || satNow != 1, let encKernel, let matchKernel,
              let encoded = encKernel.apply(extent: ext, arguments: [image]) else { return image }
        let quarter = CGAffineTransform(scaleX: 0.25,y: 0.25)
        let wide = localNow == 0 ? encoded : encoded.clampedToExtent().applyingGaussianBlur(sigma: 2)
            .transformed(by: quarter).applyingGaussianBlur(sigma: CamLook.localRadius/4)
            .transformed(by: quarter.inverted()).cropped(to: ext)
        return matchKernel.apply(extent: ext,arguments: [encoded,wide,CIVector(x: localNow,y: satNow)]) ?? image
    }

    private func updateSharpnessCeiling(_ sharp: CIImage, fittedCamera: CIImage, people: CIImage,
                                        covered cachedCoverage: [Float]? = nil,
                                        camLuma cachedCamLuma: [Float]? = nil) {
        guard ceilingDue else { return }
        let time = lastCaptureTime ?? 0
        let t = personTransform
        let covered = cachedCoverage ?? grid(people.transformed(by: t).cropped(to: ext))
        let face: CGRect? = lensFace.map { box in
            let pixels = box.applying(CGAffineTransform(scaleX: W, y: H)).applying(t)
            return pixels.applying(CGAffineTransform(scaleX: 1/W, y: 1/H))
        }
        let camLuma = cachedCamLuma ?? LensEdges.lumaMap(fittedCamera)
        let noise = Double(grainCalibration.rms)
        let width = Int(W), height = Int(H)
        guard let person = PersonSharpnessCeiling.measurePerson(
            luma: camLuma, width: width, height: height,
            coverage: covered, gridWidth: GW, gridHeight: GH,
            faceBox: face, noiseRMS: noise
        ) else {
            nextCeilingTime = time + 0.25
            return
        }

        let gain = Double(cameraGain)
        let floor = naturalLensFloor
        let resBlur = cameraResolutionBlur
        let dimBlur = lowLightBlur
        let baseline = CameraLensFit.combineBlur(dofFloor: floor, cameraResolutionSigma: resBlur, lowLightSigma: dimBlur)
        let profileKey = RoomSharpnessProfileKey(
            directory: directory,
            mirror: mirror,
            stateKey: dayKey,
            tintBuckets: sx.sharpnessKey,
            lightBucket: w.map { Int(($0 * 10).rounded()) },
            tiltBucket: Int((tiltNow / 5.0).rounded()),
            zoomBucket: Int((Double(roomCrop.a) * 20).rounded()),
            gainBucket: Int((log2(max(gain, 0.01)) * 4).rounded()),
            floorBucket: Int((baseline * 10).rounded()),
            camCurve: camCurve,
            finish: finish
        )
        let profile: PersonSharpnessCeiling.RoomProfile
        let roomSwitched: Bool
        if let cached = roomSharpnessProfile, cached.key == profileKey {
            profile = cached.profile
            roomSwitched = false
        } else {
            let previousKey = roomSharpnessProfile?.key
            let sigmas = PersonSharpnessCeiling.ladderSigmas(floor: baseline)
            let padded = sharp.clampedToExtent()
            var points = [PersonSharpnessCeiling.RoomPoint]()
            points.reserveCapacity(sigmas.count)
            for s in sigmas {
                let blurred = padded.applyingGaussianBlur(sigma: s).cropped(to: ext)
                var shown = lensReference(blurred, gain: gain)
                if tonePlate != nil { shown = tone.apply(shown) }
                let roomLuma = LensEdges.lumaMap(shown)
                if let stats = PersonSharpnessCeiling.measureRoom(
                    luma: roomLuma, width: width, height: height,
                    coverage: covered, gridWidth: GW, gridHeight: GH
                ) {
                    points.append(.init(blur: s, mean: stats.mean, rms: stats.rms))
                }
            }
            guard !points.isEmpty else {
                nextCeilingTime = time + 0.25
                return
            }
            profile = PersonSharpnessCeiling.RoomProfile(points: points)
            roomSharpnessProfile = (profileKey, profile)
            roomSwitched = previousKey.map { $0.directory != profileKey.directory || $0.mirror != profileKey.mirror } ?? false
        }

        let cold = !sharpnessCeiling.hasReading
        sharpnessCeiling.observe(person: person,
                                 profile: profile,
                                 baselineFloor: baseline,
                                 dofFloor: floor,
                                 cameraResolutionSigma: resBlur,
                                 lowLightSigma: dimBlur,
                                 addedGrainRMS: Double(grainCalibration.appliedRMS),
                                 roomChanged: roomSwitched && !cold)
        nextCeilingTime = time + (cold ? 0.25 : 0.5)
        if cold || roomSwitched {
            let headStr = person.headMean.map { String(format: "%.2f", $0) } ?? "none"
            logLine(String(format: "sharpness ceiling: person Sobel %.2f (head %@, ref %.2f) -> room ceiling %.2f px (effective %.2f px)",
                           person.fullMean, headStr, person.referenceMean, sharpnessCeiling.applied ?? 0, effectiveLensSoftness))
        }
    }

    private func fitLens(_ sharp: CIImage, fittedCamera: CIImage, people: CIImage, sharpKey: String? = nil) {
        guard lensDue, let box = lensFace else { return }
        let started = CACurrentMediaTime()
        defer { lastLensCost = CACurrentMediaTime()-started }
        let t = personTransform
        let covered = grid(people.transformed(by: t).cropped(to: ext))
        let pixels = box.applying(CGAffineTransform(scaleX: W, y: H)).applying(t)
        let face = pixels.applying(CGAffineTransform(scaleX: 1/W, y: 1/H))
        let noise = Double(grainCalibration.rms)
        let camLuma = LensEdges.lumaMap(fittedCamera)
        let camera = LensEdges(luminance: camLuma, coverage: covered, region: .presenter(face), noiseRMS: noise)
        let plate: LensEdges
        if let sharpKey, !sharpKey.isEmpty {
            let cacheKey = BareRoomKey(heldKey: sharpKey, balance: roomBalance, setGain: setGain,
                                       camCurve: camCurve, whitePoint: roomWhitePoint, finish: finish)
            if let cached = bareRoomLuma, cached.key == cacheKey {
                plate = LensEdges(luma: cached.luma, coverage: covered)
            } else {
                let luma = LensEdges.lumaMap(lensReference(sharp))
                bareRoomLuma = (cacheKey, luma)
                plate = LensEdges(luma: luma, coverage: covered)
            }
        } else {
            let bare = lensReference(sharp)
            plate = LensEdges(bare, coverage: covered, region: .renderedRoom)
        }
        let disk = capturePhoto.diskPixels(focalPixels: measuredFX.map { $0 * zoom.scale * layerFraming.person }, distance: wallMetres)
        let onPerson = camera.match(plate)
        let lensPixelScale = Double(pixelScale)
        // The real background can confirm shallow depth of field or provide the sharper edge.
        let checkBehind = disk != nil || (onPerson.map { reading in
            LensEdges.isResolvedPresenter(reading.camera, pixelScale: lensPixelScale)
                || CameraLensFit.required(target: reading.camera, source: reading.room, disk: nil, pixelScale: lensPixelScale)
        } ?? true)
        let behindEdges = checkBehind ? LensEdges(luminance: camLuma, coverage: covered, region: .renderedRoom, noiseRMS: noise) : nil
        let behind = behindEdges?.match(plate)
        if ceilingDue {
            updateSharpnessCeiling(sharp, fittedCamera: fittedCamera, people: people, covered: covered, camLuma: camLuma)
        }
        func text(_ v: Double?) -> String { v.map { String(format: "%.2f px", $0) } ?? "none" }
        if checkBehind {
            logLine("lens evidence: on the person \(text(onPerson?.camera)), real room behind \(text(behind?.camera))")
        }
        let floor = naturalLensFloor
        let resBlur = cameraResolutionBlur
        let dimBlur = lowLightBlur
        let baseline = CameraLensFit.combineBlur(dofFloor: floor, cameraResolutionSigma: resBlur, lowLightSigma: dimBlur)
        lastFitBaseline = baseline
        guard let observed = LensEdges.cameraResolution(onPerson: onPerson, behind: behind, pixelScale: lensPixelScale) else {
            lens.discardSamples() // Keep the confirmed fit on a weak reading; still honor physical baseline.
            nextLensTime = (lastCaptureTime ?? 0) + 3
            return
        }
        let referenceEdges = (onPerson != nil && observed.camera == onPerson!.camera) ? camera : (behindEdges ?? camera)
        let shallowBackground = LensEdges.isShallowBackground(onPerson: onPerson, behind: behind, pixelScale: lensPixelScale)
        let measuredIncludesWallDoF = disk != nil || shallowBackground
        // The per-axis sigma of a uniform defocus disk is one quarter of its diameter.
        // When both EXIF disk and a shallow-DoF real background exist, take the larger
        // wall target rather than summing both so real DSLR bokeh is never double-counted.
        let source = observed.room
        let additionalDisk = shallowBackground ? nil : disk
        var target: Double
        if shallowBackground, let disk, let onPerson {
            let diskTarget = CameraLensFit.targetWidth(presenter: onPerson.camera, disk: disk)
            target = max(diskTarget, observed.camera)
        } else {
            target = CameraLensFit.targetWidth(presenter: observed.camera, disk: additionalDisk)
        }
        let large = !shallowBackground && CameraLensFit.required(target: target, source: source, disk: disk, pixelScale: lensPixelScale)
        let time = lastCaptureTime ?? 0
        // Without focus metadata or shallow-DoF background, a subpixel fit cannot distinguish
        // optical blur from camera detail processing or texture in the sampled face.
        // Hold the physical baseline (wall DoF + resolution + low-light NR) instead of 0 px.
        guard disk != nil || shallowBackground || large else {
            let cold = !lens.hasReading
            lens.discardSamples()
            protectedWallBlur = nil
            lens.accept(radius: baseline)
            if cold { lens.softness = baseline }
            lens.detail = 0
            lens.hasReading = true
            nextLensTime = time + 15
            return
        }
        if large {
            guard let width = lens.confirmedWidth(observed.camera, at: time) else {
                nextLensTime = time + 0.25
                return
            }
            target = CameraLensFit.targetWidth(presenter: width, disk: additionalDisk)
        } else { lens.discardSamples() }
        let blurTarget = shallowBackground ? target : CameraLensFit.blurTarget(target: target, source: source, disk: disk,
                                                                                pixelScale: lensPixelScale)
        let sigma = CGFloat(blurTarget / sqrt(2 * Double.pi))
        var desiredBlur = CGFloat(sqrt(max(0,blurTarget*blurTarget-source*source)/(2 * .pi)))
        // The analytic width describes an ideal edge. Measure the actual response
        // after resampling the room and applying the camera curve.
        if desiredBlur > 0 {
            let trial = max(0.5, desiredBlur)
            let filtered = sharp.clampedToExtent().applyingGaussianBlur(sigma: trial).cropped(to: ext)
            let sample = LensEdges(lensReference(filtered), coverage: covered, region: .renderedRoom)
            if let width = referenceEdges.match(sample)?.room, width > source + 0.15 {
                desiredBlur = trial * sqrt((blurTarget*blurTarget-source*source)/(width*width-source*source))
            }
        }
        var desiredDetail: CGFloat = 0
        if source-target > 0.25 {
            let restored = LensEdges(lensReference(roomDetail(sharp,amount:1,sigma:sigma)),coverage:covered,region: .renderedRoom)
            if let strong = referenceEdges.match(restored)?.room, strong < source-0.15 {
                desiredDetail = min(1,CGFloat((source-target)/(source-strong)))
            }
        }
        let cold = !lens.hasReading
        // Small steps on subsequent readings avoid visible focus changes when someone moves.
        func move(_ current: CGFloat,_ desired: CGFloat) -> CGFloat {
            cold ? desired : current + min(0.18,max(-0.18,(desired-current)*0.4))
        }
        // Combine measured presenter softness in quadrature with room wall depth-of-field
        // (or take max when measuredBlur already reflects wall-plane bokeh).
        let measured = Double(min(desiredBlur, sigma))
        let totalBlur = CameraLensFit.combineBlur(dofFloor: floor,
                                                  cameraResolutionSigma: resBlur,
                                                  lowLightSigma: dimBlur,
                                                  measuredBlur: measured,
                                                  measuredIncludesWallDoF: measuredIncludesWallDoF)
        if totalBlur <= baseline + 0.01 { desiredDetail = 0 }
        protectedWallBlur = measuredIncludesWallDoF ? totalBlur : nil
        lens.accept(radius: totalBlur)
        if cold { lens.softness = totalBlur }
        lens.detail = move(lens.detail,desiredDetail)
        lens.sigma = move(lens.sigma,sigma)
        lens.hasReading = true
        // The confirmed radius already advances on every capture tick. Recheck
        // the optics occasionally; zoom and device changes request an immediate fit.
        nextLensTime = time + 3
        let diskText = disk.map { String(format: "%.2f px", $0) } ?? (large ? "unmeasured (stable presenter)" : "unmeasured (presenter)")
        logLine(String(format:"lens match: presenter %.2f px, wall defocus %@, target %.2f px, bare room %.2f px, blur %.2f (base %.2f, res %.2f, dim %.2f), detail %.2f, fit %.2f ms", observed.camera, diskText, target, source, effectiveLensSoftness, floor, resBlur, dimBlur, lens.detail, 1000*(CACurrentMediaTime()-started)))

    }

    func invalidateRoomMeter() {
        seatHold.invalidate(directory)
        roomMaterial = nil
        roomMaterialKey = nil
        bareRoomLuma = nil
        roomSharpnessProfile = nil
        nextCeilingTime = -.infinity
        heldGradedB = nil
        heldGradedKey = nil
        tone.startRoom(from: tone)
        nextToneTime = -.infinity
        authoredWallLuma.removeAll()
        nextSurfaceTime = -.infinity
    }

    private func authoredWall(_ name: String, meter: RoomSurfaceMeter) -> Float? {
        if let cached = authoredWallLuma[name] { return cached }
        guard let recipe = sx.states[name] else { return nil }
        let samples = meter.read(levels: recipe.level, colors: sx.roomColors(for: recipe),
                                 exposure: 1, balance: .init(repeating: 1)).wall
        guard !samples.isEmpty else { return nil }
        let luma = roomView.wallLuminances(patches: samples, gains: [1], whitePoint: roomWhitePoint, curve: camCurve)[0]
        authoredWallLuma[name] = luma
        return luma
    }

    private func sampleSurfaces(exposure: CGFloat) {
        activeWall.update(meter: surfaceMeter, levels: w, colors: sx.room, exposure: exposure,
                          balance: roomBalance, view: roomView, curve: camCurve, white: roomWhitePoint)
        nightReference = nil
        let nightShare = 1 - sx.daylightShare
        guard nightShare > 0, let meter = surfaceMeter, !sx.names.isEmpty else { return }
        let dayName = StateRule.recipe(for: "day", available: sx.names)
        guard !StateRule.dimRecipes.contains(dayName), let day = sx.states[dayName],
              let dayBase = authoredWall(dayName, meter: meter), dayBase > 0 else { return }
        // The room package owns the contrast. The active recipe can change with
        // the camera light, so measure the authored ratio separately.
        var ratio: Float = 0
        for (name, share) in sx.applied where StateRule.dimRecipes.contains(name) {
            guard let nightBase = authoredWall(name, meter: meter) else { return }
            ratio += Float(share / nightShare) * nightBase / dayBase
        }
        let colors = sx.roomColors(for: day)
        let power = zip(day.level, mean).reduce(CGFloat.zero) { $0 + $1.0 * $1.1 }
        let dayExpo = sx.seatOn ? m0 / max(1e-4, power) : 1
        let dayLight = meteredLight(levels: day.level, colors: colors, mired: day.mired, camera: day.cam,
                                    exposure: dayExpo, daylight: 1)
        referenceWall.update(meter: meter, levels: day.level, colors: colors, exposure: dayExpo,
                             balance: dayLight.balance, view: roomView, curve: camCurve, white: roomWhitePoint)
        nightReference = (dayLight.seat, ratio)
    }

    private func meterRoom(seat: Double, exposure: CGFloat, face: RoomMatch.Face) {
        let time = lastCaptureTime ?? 0
        if time >= nextSurfaceTime {
            sampleSurfaces(exposure: exposure)
            nextSurfaceTime = time + 1
        }
        func sceneLevel(_ display: Float) -> Double? {
            roomView.usesCameraCurve && !camCurve ? Double(display) : neutralResponse.sceneLevel(display)
        }
        let dayShare = sx.daylightShare, highlight = sceneLevel(0.95)
        func faceLevel(daylight: Double) -> Double? {
            face.exposureLevel(confirmedSide: sx.direction.accepted, daylight: daylight, sceneLevel: sceneLevel)
        }
        func preferredEV(_ response: RoomView.ExposureResponse?) -> Double {
            // Only lift a light/neutral surveyed wall (>= 0.22 linear display at 1x)
            // and bound the lift to +0.45 EV so dark-painted walls (e.g. Green Study)
            // are never washed out to cheek brightness.
            guard surfaceMeter?.surveyedWall == true, let response,
                  response.displayLevel(at: 1) >= 0.22,
                  let gain = response.sceneLevel(face.luminance), gain > 1 else { return 0 }
            return min(0.45, log2(gain))
        }
        roomExposure.meter(face: faceLevel(daylight: dayShare), seat: seat, peak: activeWall.peak, highlight: highlight,
                           preferredEV: dayShare * preferredEV(activeWall.response))
        let limitWindow = limitsGeneratedWindowLift && relight == 0
        if limitWindow { roomExposure.limitWindowLift(daylight: dayShare) }
        if dayShare == 1 {
            referenceExposure = roomExposure
        } else if let nightReference, let wall = activeWall.response, let reference = referenceWall.response {
            referenceExposure.meter(face: faceLevel(daylight: 1), seat: nightReference.seat, peak: referenceWall.peak,
                                    highlight: highlight, preferredEV: preferredEV(reference))
            if limitWindow { referenceExposure.limitWindowLift(daylight: 1) }
            let dayLuma = reference.displayLevel(at: exp2(referenceExposure.targetEV + roomExposure.appliedEV))
            roomExposure.limitNight(wall: wall, dayLuma: dayLuma, authoredRatio: nightReference.ratio, share: 1 - dayShare)
        }
    }

    private func average(_ im: CIImage) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        ciContext.render(im.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: im.extent.isInfinite ? ext : im.extent)]), toBitmap: &px, rowBytes: 16,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        return px
    }

    func submitEdgeHistory(meter: LiveFrameMeter?) {
        subjectEdge.submitHistory(meter:meter)
    }

    private func sharpRoom(exposure expo: CGFloat) -> (image: CIImage, cacheable: Bool) {
        let big = plateExtent, n = w.count
        let sensorPose = roomSensorTransform
        let roomTransform = sensorPose.concatenating(roomCrop)
        let rwb = sx.on ? [1, 1, 1] : wb
        let wv = CIVector(x: w[0]*expo, y: w[1]*expo, z: w[2]*expo, w: w[3]*expo)
        let live = useSplat ? splat : nil
        // The room for these lights. Splat: each light gets the factor its plate gets (gain x exposure), and the camera is already where it looks.
        var sm: CIImage, keep = true, drawn = false
        if let rm = live, let im = rm.render(gains: Dictionary(uniqueKeysWithValues: (0..<n).map { (lightNames[$0], w[$0] * expo) }), tilt: roomTiltNow, crop: roomTransform.concatenating(sensorPose.inverted())) { sm = im; drawn = true; keep = rm.settled && splatHold }
        else {
            keep = live == nil                    // the splat could not draw this frame: the plates show for it (counted in the status line), and it is tried again
            if let d = stateSum(big, expo) ?? daySum(big, expo) { sm = d } else {          // DAY_KELVIN: the daylight passes in the picture's white, the lamp in its own
            sm = sum4Kernel!.apply(extent: big, arguments: [bgPlate(at: 0), bgPlate(at: 1), bgPlate(at: 2), bgPlate(at: 3), wv])!
            for i in 4..<n where w[i] > 0.001 { sm = addKernel!.apply(extent: big, arguments: [sm, bgPlate(at: i), w[i] * expo])! }
            }
        }
        sm = sm.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: rwb[0], y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: rwb[1], z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: rwb[2], w: 0)])
        // the set is kept a little larger than the frame (setExt, Shake.swift): the camera shake moves it inside that pad, after the held room
        // Keep a low-resolution graph in authored coordinates. Manual zoom,
        // pan and the presenter mask must not change which materials set the range.
        // The overscan can contain unlit geometry outside the normal field
        // (the tall packages include several extra frame heights of ceiling).
        let nominal = big.insetBy(dx: big.width * (1 - 1 / over.width) / 2,
                                  dy: big.height * (1 - 1 / over.height) / 2)
        tonePlate = drawn ? nil : sm.cropped(to: nominal)
        #if LIGHT_METER
        lightMeter.unlit = drawn ? nil : view(sm, sensor: roomTransform).cropped(to: ext)
        #endif
        // Apply after metering the authored plate so metering cannot cancel
        // the bounce. The room's optics and the presenter's shadow follow.
        let ambient = SIMD3<Double>(tone.lampGain) - 1
        if !drawn, sx.photoRoom, auto, sx.forced == nil, !sx.lampOff,
           frontLight.applied.y > 0 || ambient != .zero,
           let lamp = sx.fixtures.first(where: { $0.name == "lamp" }),
           let window = sx.fixtures.first(where: { $0.name == "window" }),
           w[lamp.at] > 0, w[window.at] < 1 {
            let depth: CIImage
            if let metricDepth {
                depth = metricDepth.transformed(by: CGAffineTransform(
                    scaleX: big.width / metricDepth.extent.width, y: big.height / metricDepth.extent.height))
            } else {
                depth = fallbackDepth
            }
            let weight = min(1, w[lamp.at]) * (1 - w[window.at])
            sm = RoomRealism.frontBounce(sm, lamp: bgPlate(at: lamp.at),
                day: sx.fixtures.count == 2 ? bgPlate(at: window.at) : nil,
                depth: depth, light: frontLight.applied * weight, ambient: ambient)
        }
        let sharpWide = (drawn ? sm.transformed(by: sensorPose) : view(sm, sensor: roomTransform)).cropped(to: setExt)
        return (sharpWide, keep)
    }

    func compose(frame: CIImage, mask: CIImage, people: CIImage, exposure: CVPixelBuffer? = nil, nativeCamera: CVPixelBuffer? = nil, handSupport: CIImage? = nil, rejected: CIImage? = nil, hasOwnership: Bool = false, directMatte: CVPixelBuffer? = nil, directMatteFlipped: Bool = false) -> CIImage {
        calls += 1
        bandwidth.advance(seconds: captureInterval, at: lastCaptureTime ?? 0, valid: admitsBandwidth, settled: toneOpening.validFrame,
                          cameraGrain: realism.softness ? Double(grainCalibration.rms) : nil)
        sharpnessCeiling.advance(seconds: captureInterval)
        matchPlateResidual()
        if toneOpening.validFrame {
            let dim = CameraLensFit.lowLightSigma(grainRMS: Double(grainCalibration.rms), lux: sx.lux, iso: capturePhoto.iso)
            let current = lowLightBlur / pixelScale, limit = 0.05 * captureInterval
            acceptedLowLight = current + min(limit, max(-limit, dim-current))
            lens.softness = lens.advance(lens.softness, seconds: captureInterval)
        }

        if toneOpening.validFrame {
            captureResponse.step(seconds: captureInterval)
            cameraLight.step(seconds: captureInterval)
        }
        dayStep()
        let n = w.count
        if sx.driven {
            stateStep()
            if sx.photoRoom, sx.personOn, sx.forced == nil, auto {
                frontLight.step(face: toneOpening.admitsCheeks ? roomMatch.exposureFace : nil,
                                kelvin: sx.roomK, seconds: captureInterval, diffuse: diffuseFill)
            }
        }
        else if auto {
            if timelapse { hour += 1.0 / 40; if hour >= 24 { hour -= 24 } }       // an hour every 1.3 seconds
            else if calls % 600 == 1 { clockNow() }
            schedule()
        }
        if sx.on, !sx.driven { stateStep() }          // fixtures without states: the clock gives the levels, each pass keeps its own kelvin
        for x in extras where !sx.driven || !sx.fixtures.contains(where: { $0.at == x.at }) { target[x.at] = extra[x.name] ?? x.base * (x.with.map { target[$0] / base[$0] } ?? 1) }
        // Snap a driven mix together so a nearly dark pass cannot disappear
        // before the receiving pass has picked up its share of the seat light.
        let settled = sx.driven && zip(w, target).allSatisfy { abs($0 - $1) < 0.003 }
        if sx.driven {
            if sx.levelMid.count != n { sx.levelMid = w }
            if settled {
                for i in 0..<n where w[i] != target[i] || sx.levelMid[i] != target[i] {
                    w[i] = target[i]
                    sx.levelMid[i] = target[i]
                }
            } else {
                let fade = LightFade(seconds: captureInterval, windowLight: sx.windowLight != nil)
                for i in 0..<n {
                    w[i] = fade.advance(w[i], toward: target[i], midpoint: &sx.levelMid[i])
                }
            }
        } else {
            for i in 0..<n {
                w[i] += (target[i] - w[i]) * 0.10
                if abs(target[i] - w[i]) < 0.003 { w[i] = target[i] }
            }
        }
        let m = max(zip(w, mean).map { $0 * $1 }.reduce(0, +), 1e-4)
        // With the set's own lights at their own levels the room is shown as it was rendered and approved (exposure 1). Before, the room was exposed until
        // the grey stand-in read 0.20; the key light falls hard on the stand-in, so the whole room came out at half brightness: night in daylight.
        // A set with states: each state is shown at the exposure of its recipe, and the person stays as the camera gave them (the state
        // was chosen from them). STATE_SEAT=1: exposed until the seat is as bright as in the day state.
        let expo0 = sx.driven ? (sx.seatOn ? m0 / m : 1) : m0 / (0.6 * m + 0.4 * m0)                // away from those levels the camera re-exposes, but not completely
        let dim = sx.driven ? 1 : m * expo0 / m0             // so with less light the person gets darker too
        let expo = expo0

        let wv = CIVector(x: w[0] * expo, y: w[1] * expo, z: w[2] * expo, w: w[3] * expo)
        let tiltWas = tiltNow, rollWas = rollNow, roomWas = roomTiltNow
        // While the sensors say the camera moves, the set camera turns in the same frame as the real one, by the turn measured on the picture (Shake.follow). No easing: it trailed the person by a second.
        let (physicalPitch, physicalRoll) = shake.follow(aimTilt: tilt, aimRoll: roll, range: tiltRange)
        tiltNow = shake.follow ? roomPitch(physicalPitch) : physicalPitch
        rollNow = physicalRoll
        (tiltNow, rollNow) = reachable(tilt: tiltNow, roll: rollNow)      // a turn past the render stops at its edge; it never zooms the room
        shake.step(tiltWas: tiltWas, tiltNow: tiltNow, viewHalf: viewHalf, scale: size)      // the room moves with the real camera (Shake.swift)
        let live = useSplat ? splat : nil
        if let rm = live {
            roomTilt = rm.clamp(tilt: tilt0 + lidAngle - lidRef)
            let pitch = roomTilt + physicalPitch - tilt
            roomTiltNow = rm.clamp(tilt: shake.follow ? roomPitch(pitch, plate: false) : pitch)
        }
        // The webcam white-balances the real room, so the person arrives nearly neutral. A camera in the set would do the same to the set's light:
        // take out three quarters of the colour of the light that falls where the person sits (measured on the grey stand-in, per light).
        var il: [CGFloat] = [0, 0, 0]
        let pe = sx.person                             // a set with fixtures: the colour of each pass now (white plates, the kelvin is live)
        for i in 0..<n { for c in 0..<3 { il[c] += w[i] * mean[i] * col[i][c] * (sx.on ? pe[i][c] : 1) / m } }
        let g = il.map { pow(1 / max($0, 0.2), 0.75) }, gl = 0.2126 * g[0] + 0.7152 * g[1] + 0.0722 * g[2]
        // never more than a real camera would correct: a lamp that is almost pure red in the plates turned the whole room green
        wb = g.map { (min(max($0 / gl, 0.75), 1.4) * 50).rounded() / 50 }
        // the room of a set with fixtures has its camera's white balance in every pass already (the state's camera kelvin); wb then acts on the person only
        var seatY = 0.0
        if sx.driven {
            // The plate contains the baked lamp colour. sx.room also includes the recipe WB.
            let light = meteredLight(levels: w, colors: sx.room, mired: sx.mNow, camera: sx.camNow,
                                     exposure: expo, daylight: sx.daylightShare)
            seatY = light.seat
            roomBalance = light.balance
        }
        let big = plateExtent
        let sensorPose = roomSensorTransform
        let crop = roomCrop
        let roomTransform = sensorPose.concatenating(crop)
        let t = personTransform
        let fr = frame.cropped(to: ext).clampedToExtent()
        let source = nativeCamera.map { CIImage(cvPixelBuffer: $0) } ?? frame
        lastCameraSize = source.extent.size
        if lens.hasReading, let lastFitBaseline, abs(baselineLensSoftness - lastFitBaseline) >= 0.08 {
            nextLensTime = min(nextLensTime, lastCaptureTime ?? 0)
        }
        let cameraToMatte = CaptureLens.frameTransform(from: source.extent.size)
        let placement = cameraToMatte.concatenating(t)
        let fittedCamera = source.clampedToExtent().transformed(by: placement).cropped(to: ext)
        let still = tiltNow == tiltWas && rollNow == rollWas && zip(w, target).allSatisfy { $0 == $1 } && (live == nil || roomTiltNow == roomWas) && sx.still
        let harshBloom = Double((tone.value.harshness * 10).rounded() / 10)
        func makeRoomKey(_ softness: Double) -> String {
            still ? (w.map { String(format: "%.3f", $0) } + [String(format: "%.2f %.1f %.2f", tiltNow, viewHalf, rollNow), mirror ? "m" : "n", dayKey + sx.key + String(format: "%.3f", exteriorDaylight), String(format: "%.2f %.2f %.2f %.2f %.1f", softness, lens.detail, outputDetail, plateCleanup, harshBloom)]
                       + ["zoom \(crop.a) \(crop.tx) \(crop.ty)", "front \(frontLight.applied)", "lamp \(tone.lampGain)"]
                       + (live == nil ? [] : [String(format: "splat %.2f", roomTiltNow)])).joined(separator: ",") : ""
        }
        var key = makeRoomKey(effectiveLensSoftness)
        var B: CIImage, glow: CIImage, P: CIImage?
        var SF: CIImage?, SH: CIImage?, OV: CIImage?
        let s8 = CGAffineTransform(scaleX: 0.125, y: 0.125), small = CGRect(x: 0, y: 0, width: W / 8, height: H / 8)
        func projectedDepth() -> CIImage? {
            guard live == nil, let metricDepth else { return nil }
            return view(metricDepth, sensor: roomTransform).cropped(to: setExt)
        }
        var canHold = still && key == heldKey && heldB != nil && heldGlow != nil
        if canHold, let sharp = lastSharp {
            let prevSoft = effectiveLensSoftness, prevDetail = lens.detail
            if lensDue, toneOpening.validFrame {
                fitLens(sharp, fittedCamera: fittedCamera, people: people, sharpKey: heldKey)
            }
            if ceilingDue {
                updateSharpnessCeiling(sharp, fittedCamera: fittedCamera, people: people)
            }
            if abs(effectiveLensSoftness - prevSoft) >= 0.005 || lens.detail != prevDetail { canHold = false }
        }
        if canHold, let hb = heldB, let hg = heldGlow { B = hb; glow = hg; P = heldPlant; SF = heldSunFree; SH = heldShade; OV = heldOver; heldFrames += 1 }
        else {
            let (sharpWide, keep) = sharpRoom(exposure: expo)
            let sharpCropped = sharpWide.cropped(to: ext)
            lastSharp = sharpCropped
            if toneOpening.validFrame { fitLens(sharpCropped, fittedCamera: fittedCamera, people: people, sharpKey: still ? key : nil) }
            if ceilingDue { updateSharpnessCeiling(sharpCropped, fittedCamera: fittedCamera, people: people) }
            let appliedBlur = effectiveLensSoftness
            key = makeRoomKey(appliedBlur)
            let appliedLensDetail: CGFloat = sharpnessCeiling.isActive ? 0 : lens.detail
            B = roomDetail(sharpWide,amount:appliedLensDetail,sigma:lens.sigma).clampedToExtent().applyingGaussianBlur(sigma: appliedBlur).cropped(to: setExt)      // natural optical depth of field + real lens tracking
            if protectedWallBlur == nil {
                B = roomTexture(B, amount: outputDetail)
                B = roomTexture(B, amount: -plateCleanup)
            }
            glow = relight > 0 && !camBloom ? B.clampedToExtent().applyingGaussianBlur(sigma: 12).cropped(to: setExt) : B
            // the leaf shadows alone, for the suns that are up now
            let up = sunsUp()
            if sway, !up.isEmpty, up.allSatisfy({ leafless($0) != nil }), let rk = shadeRatioKernel {
                var a = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: big), f = a
                for i in up { a = addKernel!.apply(extent: big, arguments: [a, bgPlate(at: i), w[i] * expo])!; f = addKernel!.apply(extent: big, arguments: [f, leafless(i)!, w[i] * expo])! }
                func seen(_ im: CIImage) -> CIImage { view(im, sensor: roomTransform).cropped(to: setExt).clampedToExtent().applyingGaussianBlur(sigma: appliedBlur).cropped(to: setExt) }
                // the sun without leaf shadows in the sun's own colour (one sun is up at a time; during a change the brighter one gives the colour)
                SF = seen(sx.on ? scaled(f, sx.room[up.max { w[$0] < w[$1] }!]) : scaled(dayTint(f), wb))
                SH = seen(rk.apply(extent: big, arguments: [a, f])!)
            }
            if sway && (!plantStill || SH != nil) {
                P = plant.map { view($0, sensor: roomTransform).cropped(to: setExt).clampedToExtent()
                    .applyingGaussianBlur(sigma: 5).cropped(to: setExt) }
            }
            // 3. the light over range (linear, before any curve), at an eighth of the size: the source of the lens glare
            if camBloom { OV = overKernel?.apply(extent: ext, arguments: [B, CamLook.clip, CamLook.bloomCeiling])?.clampedToExtent().applyingGaussianBlur(sigma: 4).transformed(by: s8).cropped(to: small) }
            if realism.veil {
                B = RoomRealism.air(B, depth: projectedDepth())
            }
            if harshBloom >= 0.15, let over = overKernel, let add = addKernel,
               let bright = over.apply(extent: setExt, arguments: [B, 0.55, 1.4]) {
                let halo = bright.clampedToExtent().applyingGaussianBlur(sigma: 22).cropped(to: setExt)
                B = add.apply(extent: setExt, arguments: [B, halo, 0.28 * harshBloom]) ?? B
            }
            liveFrames += 1
            if still, keep, let hb = hold(B, setExt) { let hg = relight > 0 && !camBloom ? (hold(glow, setExt) ?? glow) : hb; heldOver = OV.flatMap { hold($0, small) } ?? OV; OV = heldOver; heldB = hb; heldGlow = hg; heldPlant = P.flatMap { hold($0, setExt) }; heldSunFree = SF.flatMap { hold($0, setExt) }; heldShade = SH.flatMap { hold($0, setExt) }; heldKey = key; B = hb; glow = hg; P = heldPlant ?? P; SF = heldSunFree ?? SF; SH = heldShade ?? SH }
            else { heldKey = "" }
        }
        if sway, !plantStill, let pl = P, let k = swayKernel {
            B = k.apply(extent: setExt, roiCallback: { i, r in i == 0 ? r.insetBy(dx: -6, dy: -6) : r }, arguments: [B.clampedToExtent(), pl, CACurrentMediaTime() - t0])?.cropped(to: setExt) ?? B
        }
        if sway, let sf = SF, let sh = SH, let k = leafShadeKernel {
            let pl = P ?? CIImage(color: .clear).cropped(to: setExt)
            B = k.apply(extent: setExt, roiCallback: { i, r in i == 2 ? r.insetBy(dx: -6, dy: -6) : r }, arguments: [B, sf, sh.clampedToExtent(), pl, CACurrentMediaTime() - t0])?.cropped(to: setExt) ?? B
        }
        var fsum = fgEmpty ? nil : (sx.on ? stateSum(big, expo, front: true) : (dayFront(big, expo) ?? sum4Kernel!.apply(extent: big, arguments: [fg[0], fg[1], fg[2], fg[3], wv])))
        if !sx.on, let f0 = fsum, let fk = fgAddKernel { for x in extras where w[x.at] > 0.001 { if let f = fgMore[x.at - x0] { fsum = fk.apply(extent: big, arguments: [fsum ?? f0, f, w[x.at] * expo]) ?? fsum } } }
        var F = fsum == nil ? CIImage(color: .clear).cropped(to: ext)
            : view(fsum!, sensor: roomTransform).cropped(to: setExt).applyingGaussianBlur(sigma: 2.5).cropped(to: setExt)      // close to the lens, so out of focus
        // the camera shake: the whole set moves inside its pad, then everything is the frame again (Shake.swift)
        let shift = shakeShift(cropScale: crop.a)
        let sv = CGAffineTransform(translationX: shift.tx * crop.a, y: shift.ty * crop.a)
        let heldBase: CIImage? = sv == .identity && B === heldB ? heldB : nil
        let castsShadow = realism.shadow && (metricDepth != nil || (wallMetres.map { $0 > 0 && $0 < 6 } ?? false))
        let roomToken: CIImage? = sparseOutputAvailable ? heldBase : nil
        B = B.transformed(by: sv).cropped(to: ext); glow = glow.transformed(by: sv).cropped(to: ext); F = F.transformed(by: sv).cropped(to: ext)
        if sv != .identity, let o = OV { OV = o.clampedToExtent().transformed(by: CGAffineTransform(translationX: sv.tx / 8, y: sv.ty / 8)).cropped(to: small) }
        checkCover()          // test bench only, every frame (held ones too): counts frames where the set leaves pixels uncovered
        shake.record(drawn: shake.drawn, scale: size)
        let sgn: CGFloat = mirror ? -1 : 1
        // Use the same fitted camera coordinates for the colour, matte and held objects.
        // the segmenter fades out in the last rows of the frame, and every blur here would pull in the nothing outside it:
        // both left a pale line where the body meets the bottom of the picture. Hold the matte and the frame out past the edges.
        let mk = mask.cropped(to: ext.insetBy(dx: 4, dy: 4)).clampedToExtent()
        // Fine edge (E): the mask follows the picture's own edges (hair, fingers, ears) instead of the segmenter's soft guess
        let fineM = fine ? mk.applyingFilter("CIGuidedFilter", parameters: ["inputGuideImage": fr, "inputRadius": 5.0, "inputEpsilon": 0.0004])
            .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 2, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 2, y: 0, z: 0, w: 0), "inputBVector": CIVector(x: 2, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: -0.5, y: -0.5, z: -0.5, w: 0)])
            .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)]).cropped(to: ext) : mk
        let cameraEdges = cleanEdge && !fine && relight == 0 && camNoShadow && !tapOn
        let edgePose = CGPoint(x: shake.trackedPitch ?? tiltNow, y: rollNow)
        let matteToCamera = cameraToMatte.inverted()
        var edgeMask = fineM.transformed(by:matteToCamera).cropped(to:source.extent)
        var pf = fittedCamera
        var pm = fineM.transformed(by:t).cropped(to:ext)
        if let handSupport {
            let probe = replayProbe.map { report in
                { (name: String, image: CIImage) in report(name, image.transformed(by:placement).cropped(to:self.ext)) }
            }
            edgeMask = subjectEdge.heldMatte(edgeMask, camera:source, support:handSupport.transformed(by:matteToCamera),
                                             pose:edgePose, cameraToMatte:cameraToMatte, frame:calls, probe:probe)
            pm = edgeMask.clampedToExtent().transformed(by:placement).cropped(to:ext)
        }
        let veto = rejected?.transformed(by:t)
        func visibleMatte() -> CIImage {
            guard let veto else { return pm }
            return Self.visibleCoverage?.apply(extent:ext,arguments:[pm,veto]) ?? pm
        }
        if let onReplayMatte { onReplayMatte(visibleMatte(), people.cropped(to: ext)) }
        // ---- The set through a camera (Camera.swift). Up to here B is rendered light: linear, as bright as the lights make it.
        // 3. Lens glare. What is over range and not behind the person spreads: a share in a halo round its source, a share over the whole frame.
        var glare: CIImage?
        if camBloom, let ov = OV, let ck = overCutKernel, let gk = glareKernel, let free = ck.apply(extent: small, arguments: [ov, pm.transformed(by: s8).cropped(to: small)]) {
            let halo = free.clampedToExtent().applyingGaussianBlur(sigma: CamLook.bloomRadius * W / 8).cropped(to: small)
            let all = free.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: small)]).clampedToExtent().cropped(to: small)
            glare = gk.apply(extent: small, arguments: [halo, all, CamLook.bloomShare, CamLook.veilShare])?.clampedToExtent().transformed(by: s8.inverted()).cropped(to: ext)
        }
        // 1. Sensor: the corners (as before, now ahead of the curve so a blown window stays white at the edge), the glare, bright colours to
        // white, the shoulder. With the curve off the two numbers sit far above any light and nothing bends.
        let knee: CGFloat = camCurve ? CamLook.shoulderStart : 1e6, white: CGFloat = camCurve ? CamLook.whitePoint : 2e6
        let camOn = camCurve || glare != nil || !roomView.usesCameraCurve, dark = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: ext), mid = CIVector(x: W / 2, y: H / 2)
        referenceGlare = glare
        referenceShift = sv
        let opticalRoom = B
        var shadow: RoomRealism.Shadow?
        if castsShadow {
            let side = Double(roomMatch.face?.side ?? 0)
            shadowSide += -expm1(-captureInterval / 1.5) * (min(1, max(-1, side)) - shadowSide)
            let depth: CIImage
            if live == nil, let metricDepth {
                depth = shadowDepth(metricDepth, sensor: roomTransform, shift: sv)
            } else {
                depth = fallbackDepth
            }
            shadow = RoomRealism.shadowField(depth: depth, matte: visibleMatte().cropped(to: ext), side: shadowSide, subject: Double(dist))
            if let shadow { B = RoomRealism.shade(B, shadow: shadow) }
        }
        let balance = roomBalance * SIMD3<Float>(sensorFit.white)
        let time = lastCaptureTime ?? 0
        if toneOpening.validFrame, seatHold.lightChanged(lux: sx.lux, faceLuminance: roomMatch.exposureFace.map { Double($0.luminance) }) {
            roomMaterial = nil
            roomMaterialKey = nil
            tone = RoomTone()
            captureResponse = CaptureResponse()
            roomMatch.clearExposureWindow()
            garment = DarkMaterial.Opening()
            presenterBlack = nil
            nextPresenterTime = -.infinity
            presenterMisses = 0
            nextToneTime = -.infinity
        }
        if toneOpening.validFrame, tone.cameraWhite == nil, time >= nextWhiteTime, tonePlate != nil {
            tone.observeCameraWhite(RoomTone.Range(image: RoomTone.Range.thumbnail(frame.cropped(to: ext)),
                                                   excluding: people.cropped(to: ext)))
            nextWhiteTime = time + 0.25
            if tone.cameraWhite != nil { nextToneTime = -.infinity }
        }
        if toneOpening.validFrame, lensFace == nil {
            tone.clearBlack()
            garment = DarkMaterial.Opening()
            presenterBlack = nil
            nextPresenterTime = -.infinity
            presenterMisses = 0
        } else if toneOpening.validFrame, time >= nextPresenterTime, tonePlate != nil {
            let measured = DarkMaterial.presenter(frame: frame.cropped(to: ext), mask: people, face: lensFace)
            garment.observe(measured)
            if tone.blackOffset > 0 || (garment.accepted == nil) != (presenterBlack == nil) { nextToneTime = -.infinity }
            presenterBlack = garment.accepted
            if presenterBlack != nil {
                presenterMisses = 0
                nextPresenterTime = time + 5
            } else if measured != nil {
                presenterMisses = 0
                nextPresenterTime = time + 0.25
            } else {
                presenterMisses = min(presenterMisses + 1, 16)
                nextPresenterTime = time + (presenterMisses >= 8 ? 2.5 : 0.25)
            }
        }
        let firstRoomFrame = enteringRoom
        var heldEV: Double? = sx.driven ? seatHold.cached(in: directory) : nil
        // AWB or motion can interrupt the cheek window during a switch.
        // Reuse the accepted reading, never the outgoing room's exposure.
        let switchingInterior = enteringRoom && toneOpening.settled && sx.daylightShare == 0
            && lensFace != nil && roomMatch.face != nil
        let currentFace = toneOpening.validFrame ? roomMatch.exposureFace : nil
        if sx.driven, let face = currentFace ?? (switchingInterior ? seatHold.meteredFace : nil) {
            meterRoom(seat: seatY, exposure: expo, face: face)
            // Directional daylight uses both cheeks. Do not lock an opening
            // estimate made before that measurement has qualified.
            let ready = sx.daylightShare == 0 || abs(Double(face.side)) <= StateRule.softSide || sx.direction.accepted != nil
            let hasHeadroom = roomExposure.targetEV <= 0 || activeWall.peak != nil
            let measured = ready && seatY > 0 && hasHeadroom ? roomExposure.targetEV : nil
            heldEV = seatHold.exposure(in: directory, measuredEV: measured, face: face)
            if let heldEV, abs((roomExposure.heldTarget ?? log2(roomExposure.seatGain)) - heldEV) > 0.000001 {
                tone.clearBlack()
                nextToneTime = -.infinity
            }
        }
        if toneOpening.settled {
            roomExposure.step(seconds: captureInterval, enteringRoom: enteringRoom && heldEV != nil, heldEV: heldEV ?? roomExposure.heldTarget ?? log2(roomExposure.seatGain))
        }
        if !enteringRoom || heldEV != nil || calls > 2 { enteringRoom = false }
        if followEV != 0, tone.blackOffset > 0 {
            tone.observeBlack(presenter: nil, material: nil)
        }
        let sensor = CIVector(x: knee, y: camCurve ? roomWhitePoint : white, z: camCurve ? CamLook.whiteAt : 0, w: finish && camOn ? 0.14 : 0)
        if camOn || cameraGain != 1 {
            if !firstRoomFrame, toneOpening.validFrame, !sx.driven || heldEV != nil, time >= nextToneTime, let tonePlate {
                if tone.needsRoomWhite {
                    let grid = RoomTone.Range.grid
                    let tile = RoomTone.Range.thumbnail(tonePlate)
                    let lit = scaled(tile, [CGFloat(balance.x), CGFloat(balance.y), CGFloat(balance.z)])
                    let reference = roomView.render(lit, glare: dark,
                        sensor: CIVector(x: sensor.x, y: sensor.y, z: sensor.z, w: 0),
                        center: CIVector(x: grid.midX, y: grid.midY), gain: setGain, extent: grid)
                    tone.observeWhite(room: RoomTone.Range(image: reference))
                }
                // Exposure gain already follows a corroborated camera change.
                if followEV == 0 {
                    let matKey = RoomMaterialKey(plate: ObjectIdentifier(tonePlate), balance: balance,
                                                 setGain: setGain, camCurve: camCurve, whitePoint: roomWhitePoint)
                    if roomMaterial == nil || roomMaterialKey != matKey {
                        // Meter the same authored room rays on every camera start.
                        // Apply its view at native resolution before sampling; a
                        // thumbnail would average away narrow dark surfaces.
                        let nominal = tonePlate.extent
                        let plate = scaled(tonePlate, [CGFloat(balance.x), CGFloat(balance.y), CGFloat(balance.z)])
                        let shown = roomView.render(plate, glare: dark, sensor: CIVector(x: sensor.x, y: sensor.y, z: sensor.z, w: 0),
                                                    center: CIVector(x: nominal.midX, y: nominal.midY), gain: setGain, extent: nominal)
                        roomMaterial = DarkMaterial.room(shown)
                        roomMaterialKey = matKey
                    }
                    // A missed fabric sample with a continuously visible face
                    // cannot change a previously measured darkening into a lift.
                    if presenterBlack != nil || tone.blackOffset > 0 || lensFace == nil {
                        tone.observeBlack(presenter: presenterBlack, material: roomMaterial)
                    }
                }
                nextToneTime = time + 5
            }
        }
        tone.step(captureInterval, daylight: sx.daylightShare, validFrame: toneOpening.validFrame,
                  indoorShare: photoInteriorShare)
        let stableCheeks = roomMatch.exposureFace != nil
        let canFit = toneOpening.validFrame && sx.driven && tonePlate != nil && time >= retryBackgroundFit
        let hasFace = lensFace != nil && roomMatch.face != nil
        let fitDaylight = canFit && (hasFace || sx.photoRoom) && sx.daylightShare > 0
            && tone.needsDaylight(stableCheeks: stableCheeks, hasFace: hasFace)
        let seatEV = heldEV ?? 0
        // A stable mask and exposure suffice for a photo interior. Looking
        // down at a laptop can hide the cheeks for the entire call.
        let fitInterior = ((canFit && (sx.photoRoom || hasFace)) || (switchingInterior && tone.interiorCamera != nil))
            && sx.driven && tonePlate != nil && sx.daylightShare < 1 && tone.needsInterior(seatEV: seatEV)
        let local = camMatch && matchLocal ? localWant : 0, sat = camMatch && matchSat ? satWant : CGFloat(captureResponse.saturation)
        let nextLocal: CGFloat, nextSat: CGFloat
        if toneOpening.validFrame {
            let l = localNow + (local - localNow) * 0.03
            let s = satNow + (sat - satNow) * 0.03
            nextLocal = abs(local - l) < 0.002 ? local : l
            nextSat = abs(sat - s) < 0.002 ? sat : s
        } else {
            nextLocal = abs(local - localNow) < 0.002 ? local : localNow
            nextSat = abs(sat - satNow) < 0.002 ? sat : satNow
        }
        let willUseRoomFinish = sparseOutputAvailable && glare == nil && exposure != nil && nextLocal == 0 && nextSat == 1 && finish && cameraEdges
        let canCacheGraded = !fitDaylight && !fitInterior && !castsShadow && !willUseRoomFinish && !camMatch && heldBase != nil && glare == nil && replayProbe == nil && fgEmpty
        let gradedKey = heldBase.map {
            GradedRoomKey(base: ObjectIdentifier($0), balance: balance, camOn: camOn, camCurve: camCurve,
                          knee: knee, white: white, whitePoint: roomWhitePoint, finish: finish,
                          cameraGain: cameraGain, hasTonePlate: tonePlate != nil, tone: tone.value,
                          localNow: nextLocal, satNow: nextSat)
        }
        if canCacheGraded, let gradedKey, gradedKey == heldGradedKey, let cached = heldGradedB {
            localNow = nextLocal
            satNow = nextSat
            B = cached
        } else {
            if balance != SIMD3(repeating: 1) {
                let gains = [CGFloat(balance.x), CGFloat(balance.y), CGFloat(balance.z)]
                B = scaled(B, gains)
                if !fgEmpty { F = scaled(F, [CGFloat(roomBalance.x), CGFloat(roomBalance.y), CGFloat(roomBalance.z)]) }
                glare = glare.map { scaled($0, gains) }
            }
            replayProbe?("plates", B)
            // Meter visible room pixels once for a mixed day/interior fit.
            // When a close-up hides the room, avoid retrying GPU reads every frame.
            let meterCamera = fitDaylight || (fitInterior && tone.interiorCamera == nil)
            let cameraReading = meterCamera ? RoomTone.Daylight(image: frame.cropped(to: ext), face: lensFace,
                                                                excluding: people.cropped(to: ext)) : nil
            let visible = (fitDaylight || fitInterior) ? visibleMatte().cropped(to: ext) : nil
            if fitInterior {
                // Meter at the final seat gain, independent of its easing,
                // user trim and transient camera exposure. A late cheek
                // reading replaces the provisional 1x measurement once.
                let reference = roomView.render(B, glare: glare ?? dark, sensor: sensor, center: mid,
                                                gain: CGFloat(exp2(seatEV)), extent: ext)
                let camera = tone.interiorCamera ?? cameraReading
                let room = RoomTone.Daylight(image: reference, excluding: visible)
                if camera == nil || room == nil { retryBackgroundFit = time + 0.25 }
                tone.observeInterior(camera: camera, room: room, seatEV: seatEV, photoRoom: sx.photoRoom,
                                     separateSky: sx.photoRoom && sx.fixtures.contains { $0.name == "sky" })
            }
            if camOn || cameraGain != 1 {
                // Replay probes only: "optics" is the set after gain, corner darkening and glare (the lens), before the room's
                // view transform. The camera kernel with the curve parked far above any light. The output is unchanged.
                if let probe = replayProbe, let k = cameraKernel {
                    probe("optics", k.apply(extent: ext, arguments: [B, glare ?? dark, CIVector(x: 1e6, y: 2e6, z: 0, w: sensor.w), mid, setGain]) ?? B)
                }
                B = roomView.render(B, glare: glare ?? dark, sensor: sensor, center: mid, gain: cameraGain, extent: ext)
                if !fgEmpty {
                    let frontSensor = CIVector(x: sensor.x, y: sensor.y, z: sensor.z, w: 0)
                    F = roomView.render(F, glare: glare ?? dark, sensor: frontSensor, center: mid, gain: cameraGain, extent: ext)
                }
            } else {
                replayProbe?("optics", B)
            }
            // Meter what the camera sees, including the room view transform
            // and current framing. A missing wall survey must not veto this fit.
            if fitDaylight {
                let room = RoomTone.Daylight(image: B.cropped(to: ext), excluding: visible)
                if cameraReading == nil || room == nil { retryBackgroundFit = time + 0.25 }
                tone.observeDaylight(camera: cameraReading, room: room, stableCheeks: stableCheeks,
                                     hasFace: hasFace, photoRoom: sx.photoRoom)
            }
            if tonePlate != nil {
                B = tone.apply(B)
                if !fgEmpty { F = tone.apply(F) }
            }
            // "response": the set after its view transform (the camera curve by default).
            replayProbe?("response", B)
            replayProbe?("fitted-camera", pf)
            replayProbe?("selected", mk.transformed(by:t).cropped(to:ext))
            replayProbe?("matte", visibleMatte())
            // 5. The camera maker's processing, read off the person's pixels: at calibration and then every 5 seconds, eased so nothing pumps.
            if toneOpening.validFrame, camMatch, matchLocal || matchSat, calls % 150 == 20 || lookDue { lookDue = false; measureLook(person: fittedCamera, matte:pm, set:B) }
            let local2 = camMatch && matchLocal ? localWant : 0, sat2 = camMatch && matchSat ? satWant : CGFloat(captureResponse.saturation)
            if toneOpening.validFrame {
                localNow += (local2-localNow)*0.03; satNow += (sat2-satNow)*0.03
            }
            if abs(local2-localNow)<0.002 { localNow=local2 }; if abs(sat2-satNow)<0.002 { satNow=sat2 }
            B = matchDisplayResponse(B)
            if canCacheGraded, let gradedKey, let cached = hold(B, ext) {
                heldGradedB = cached
                heldGradedKey = gradedKey
                B = cached
            }
        }
        if finish {
            let protectToe = !roomView.usesCameraCurve || tone.value.source != .zero
            let limits: SIMD3<Double>?
            if let reference = plateReference, let camera = bandwidth.camera.median {
                let effectiveCamera = camera.clamped(toMeasured: grainCalibration.measuredSensorBands)
                limits = reference.grainLimits(at: effectiveLensSoftness, detail: outputDetail,
                                               cleanup: plateCleanup, camera: effectiveCamera)
            } else {
                limits = nil
            }
            // Measure grain on the unscaled, unclamped camera frame so border
            // smearing and manual zoom scaling never attenuate or bias noise estimates.
            B = grainCalibration.apply(to:B,camera:frame.cropped(to:ext),people:people.cropped(to:ext),frame:calls,vignette:camOn ? 0 : 0.14,
                                     protectToe: protectToe,
                                     valid: (toneOpening.validFrame && lensFace != nil) || (grainCalibration.needsFirstPair && toneOpening.admitsStartupPair), reportedGain: toneOpening.gain, seconds: captureInterval,
                                     captureAtlas:sparseOutputAvailable, settled:toneOpening.validFrame && lensFace != nil,
                                     targetAmplitude: bandwidth.amplitude,
                                     provisionalBackground: toneOpening.admitsBackgroundGrain
                                         || toneOpening.reason == "exposure" || toneOpening.reason == "AWB",
                                     bandLimits: limits, shadowRestoreTau: 0.08)
            if !fgEmpty {
                F = grainCalibration.applyOnly(to: F, vignette: 0, protectToe: protectToe, foreground: true)
            }
        }
        if let line = toneLog.update(at: time, line: toneStateDescription) { logLine(line) }
        replayProbe?("finished-room", B)
        #if LIGHT_METER
        if let raw = lightMeter.unlit, let sharp = lastSharp, let pts = lastCaptureTime {
            lightMeter.sample(pts: pts, state: toneOpening.reason) {
                func exposed(_ image: CIImage) -> CIImage {
                    let adjusted = scaled(image, [CGFloat(balance.x), CGFloat(balance.y), CGFloat(balance.z)])
                    return roomView.render(adjusted, glare: dark, sensor: sensor, center: mid, gain: cameraGain, extent: ext)
                }
                let lit = exposed(sharp)
                return [visibleMatte().cropped(to: ext), fittedCamera, exposed(raw), lit, tone.apply(lit)]
            }
        }
        #endif
        if let veto, let front = Self.rejectedRoom?.apply(extent:ext,arguments:[F,B,veto]) {
            F = front
        }
        if relight > 0, calls % 30 == 2 {
            let l = average(B.cropped(to: CGRect(x: 0, y: 0, width: W * 0.35, height: H))), r = average(B.cropped(to: CGRect(x: W * 0.65, y: 0, width: W * 0.35, height: H)))
            let ll = max(0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2], 1e-4), rl = max(0.2126 * r[0] + 0.7152 * r[1] + 0.0722 * r[2], 1e-4)
            for c in 0..<3 { let v = min(max(0.5 * CGFloat(r[c] / rl - l[c] / ll), -0.3), 0.3); bounce[c] += (v - bounce[c]) * 0.3 }
        }
        if fine, let k1 = insideKernel, let k2 = rimKernel {
            // at the rim the camera pixel is part person, part old room: take the colour from just inside instead
            let inside = k1.apply(extent: ext, arguments: [pf, pm])!.clampedToExtent().applyingGaussianBlur(sigma: 4).cropped(to: ext)
            pf = k2.apply(extent: ext, arguments: [pf, pm, inside]) ?? pf
        } else if cleanEdge, !cameraEdges, let k1 = solidKernel, let k2 = cleanKernel {
            // the person's own colour at the outline, in place of the camera pixel that still holds some of the real room (see cleanKernel).
            // The spread colour is smooth, so it is worked out at half the size.
            let raw = mk.transformed(by: t).applyingGaussianBlur(sigma: 1.5).cropped(to: ext), h = CGAffineTransform(scaleX: 0.5, y: 0.5)
            let own = k1.apply(extent: ext, arguments: [pf, raw])!.transformed(by: h).clampedToExtent().applyingGaussianBlur(sigma: 2).transformed(by: h.inverted()).cropped(to: ext)
            pf = k2.apply(extent: ext, arguments: [pf, raw, own]) ?? pf
        }
        setX = 0.6 * sgn * (0..<n).map { w[$0] * mean[$0] * dirs[$0].x }.reduce(0, +) / m
        if relight == 0, camNoShadow, !tapOn {
            realX = CGFloat(roomMatch.face?.side ?? 0)
            let person = glare.flatMap { glarePersonKernel?.apply(extent: ext, arguments: [pf, $0, knee, white]) } ?? pf
            // Only the camera-domain estimate is resampled. The room and front objects
            // retain the native projection and grain evaluated for this output pixel.
            let edgePhoto = glare.flatMap { glarePersonKernel?.apply(extent:source.extent, arguments:[
                source,$0.clampedToExtent().transformed(by:placement.inverted()),knee,white]) } ?? source
            if cameraEdges, let edge = subjectEdge.compose(room:B,person:edgePhoto,native:edgeMask,foreground:F,
                    frame:calls,pose:edgePose,cameraToMatte:cameraToMatte,
                    hasOwnership:hasOwnership,useMetal:sparseOutputAvailable,placement:placement,
                    cameraHalf: shake.trackedPitch == nil ? nil : cameraHalf) {
                if sparseOutputAvailable {
                    subjectEdge.metalInputs?.sensorFace = lensFace.map {
                        $0.applying(CGAffineTransform(scaleX: W, y: H)).applying(matteToCamera)
                    }
                    subjectEdge.metalInputs?.foregroundEmpty = fgEmpty && veto == nil
                    if handSupport == nil, !fine, let directMatte {
                        subjectEdge.metalInputs?.directMask = directMatte
                        subjectEdge.metalInputs?.directMaskFlipped = directMatteFlipped
                        subjectEdge.metalInputs?.directMaskInset = 4.5
                    }
                }
                if sparseOutputAvailable, MetalCameraInput.requested, glare == nil, let nativeCamera {
                    subjectEdge.metalInputs?.camera = nativeCamera
                }
                if sparseOutputAvailable, glare == nil, exposure != nil, localNow == 0, satNow == 1, finish,
                   let atlas = grainCalibration.atlas {
                    let safeWhite = (camCurve ? roomWhitePoint : white).isFinite ? Float(camCurve ? roomWhitePoint : white) : 1e6
                    subjectEdge.metalInputs?.recipe = RoomFinish(image:opticalRoom, token:roomToken, atlas:atlas, shadow:shadow,
                        curve:SIMD4(Float(knee),safeWhite,Float(camCurve ? CamLook.whiteAt:0),Float(camOn ? 0.14:0)),
                        gain:Float(cameraGain), balance:balance, tone:tonePlate == nil ? .neutral : tone.value, view:roomView.metalMode)
                }
                return edge
            }
            return stageKernel!.apply(extent: ext, arguments: [B, person, pm, F])!
        }
        // Side light. The set says where its light comes from; the camera shows where the real light comes from.
        // Only the difference is added, so when both agree the person is left as the camera saw them.
        // the very soft silhouette is worked out at a quarter of the size: same result, a sixteenth of the pixels
        let q = CGAffineTransform(scaleX: 0.25, y: 0.25)
        let soft = pm.transformed(by: q).clampedToExtent().applyingGaussianBlur(sigma: 10).transformed(by: q.inverted()).cropped(to: ext)
        let N = facingKernel!.apply(extent: ext, roiCallback: { _, r in r.insetBy(dx: -24, dy: -24) }, arguments: [soft, 20.0, 2.5])!
        // the same "which way does this surface face" from measured depth: nose, cheeks, brow, arms. Only well inside the person, where depth is theirs
        var NL = N
        if needsDepthShape, let r = relief, let mk = shapeKernel {
            let mv = follow3 ? HeadPose.move(from: reliefPose, to: pose) : (t: CGAffineTransform.identity, far: 0)
            shapeK += (1 - smooth(0.5, 1.4, mv.far) - shapeK) * 0.5
            let rw = r.transformed(by: mv.t).transformed(by: t).clampedToExtent()
            let Nd = facingKernel!.apply(extent: ext, roiCallback: { _, r in r.insetBy(dx: -8, dy: -8) }, arguments: [rw, 5.0, -50.0])!
            NL = mk.apply(extent: ext, arguments: [N, Nd, soft, follow3 ? rw : CIImage(color: CIColor(red: 0, green: 1, blue: 0)), follow3 ? shapeK : 1]) ?? N
        }
        if calls % 6 == 1 {
            let r = average(sideMeanKernel!.apply(extent: ext, arguments: [pf, N, pm, 1.0])!), l = average(sideMeanKernel!.apply(extent: ext, arguments: [pf, N, pm, -1.0])!)
            let R = CGFloat(r[0] / max(r[1], 1e-5)), L = CGFloat(l[0] / max(l[1], 1e-5))
            if R + L > 1e-4 { realX += ((R - L) / (R + L) - realX) * 0.25 }
            // measured light: the side comes from the skin of the face and its real shape, so clothes and hair no longer count as light
            if measured, look3D, probe.conf > 0.5 { realX += (CGFloat(probe.side) - realX) * 0.5 }
        }
        // colour: the light that falls on the person, and half of it the colour the room itself bounces back
        var tint: [CGFloat] = [0, 0, 0], grad: [CGFloat] = [0, 0, 0], amb: [CGFloat] = [0, 0, 0]
        for i in 0..<n { for c in 0..<3 {
            let e: CGFloat = sx.on ? pe[i][c] : 1, er: CGFloat = sx.on ? sx.room[i][c] : 1
            tint[c] += w[i] * mean[i] * col[i][c] * e / m
            grad[c] += 0.6 * sgn * w[i] * mean[i] * col[i][c] * e * dirs[i].x / m        // each light colours the side it comes from
            amb[c] += w[i] * room[i][c] * er
        } }
        let al = max(0.2126 * amb[0] + 0.7152 * amb[1] + 0.0722 * amb[2], 1e-5)
        for c in 0..<3 { tint[c] = (1 + 0.7 * ((0.5 * tint[c] + 0.5 * amb[c] / al) - 1)) * realTint[c] * wb[c]; grad[c] = relight * (grad[c] - 0.5 * realX) + 0.35 * bounce[c] }
        if tapOn { taps = ["shape": NL, "matte": pm, "person": pf, "rawmatte": mk.transformed(by: t).cropped(to: ext)] }
        var lit = personLit(pf, NL, tint: tint, m: m, gain: dim)          // PERSON_LIGHT: each light of the set where it lands on the person
            ?? sideKernel!.apply(extent: ext, arguments: [pf, NL, CIVector(x: grad[0], y: grad[1], z: grad[2]), CIVector(x: tint[0], y: tint[1], z: tint[2]), dim])!
        if look3D {
            // the set's lights in 3D on the measured surface. What stays of the old side light: the real room's own side light is still taken out, and the set's bounce
            var nm: CIImage?
            if let nr = normals {
                let mv = HeadPose.move(from: normalsPose, to: pose)
                normK += (1 - smooth(0.5, 1.4, mv.far) - normK) * 0.5
                nm = nr.transformed(by: mv.t).transformed(by: t)
            }
            var side3 = (0..<3).map { -0.5 * relight * realX + 0.35 * bounce[$0] }
            if tapOn, let nm { taps["normals"] = nm.composited(over: CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: ext)) }
            // measured light: the real room's light is taken off each pixel by the direction that pixel faces (all directions and colours,
            // not half of a left/right slope), as far as the measurement is sure. Then the set's lights fall on an evenly lit person.
            var src = pf
            let sure = CGFloat(min(max(probe.conf, 0), 1)) * 0.8 * relight
            if measured, sure > 0.04, let rk = shMapKernel, let uk = unlightKernel,
               let R = rk.apply(extent: ext, arguments: [N, nm ?? CIImage(color: .clear), normK] + probe.vectors), let u = uk.apply(extent: ext, arguments: [pf, R, sure]) {
                src = u; side3 = (0..<3).map { 0.35 * bounce[$0] }
                if tapOn { taps["reallight"] = R.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.5, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.5, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0.5, w: 0)]) }
            }
            lit = light3D(person: src, facing: N, normals: nm, tint: tint, side: side3, m: m, gain: dim, k: normK) ?? lit
        }
        let person: CIImage
        if camBloom {
            // 3. Light wrap is lens glare: it is the same glare the set got, laid over the person too, and only as bright as what is behind
            // them is over range. Before: a fifth of the blurred set mixed into the outline always, also in front of a dark wall.
            person = glare.flatMap { glarePersonKernel?.apply(extent: ext, arguments: [lit, $0, knee, white]) } ?? lit
        } else {
            let edge = pm.clampedToExtent().applyingGaussianBlur(sigma: 4).cropped(to: ext)
            person = wrapKernel!.apply(extent: ext, arguments: [lit, pm, edge, glow, 0.35 * relight])!
        }
        // 4. No shadow of the person on the room. The wall is 2.9 m behind the chair and the light comes from the side: no shadow that can be
        // read reaches it (audit row 54), and this one moved up to a fifth of the frame sideways. The set has no surface near the person
        // (the desk is under the frame), so nothing of it is kept. What the room gives back to the person (bounce) is not touched.
        var Bs = B
        if !camNoShadow {
            // your shadow: the soft silhouette, pushed away from the set's main light and a little down (the lights are above you). Stronger the more one-sided the light is
            let sh = soft.transformed(by: CGAffineTransform(translationX: -setX * 0.22 * W * roomCamera.framing.scale, y: -0.03 * H * roomCamera.framing.scale)).cropped(to: ext)
            Bs = shadowKernel!.apply(extent: ext, arguments: [B, sh, pm, min(0.08 + 0.45 * abs(setX), 0.30)]) ?? B
        }
        return stageKernel!.apply(extent: ext, arguments: [Bs, person, pm, F])!
    }

    // ---------- 5. reading the camera off the person's pixels (the numbers are worked out in Camera.swift)
    private func bitmap(_ im: CIImage, _ r: CGRect, _ space: CGColorSpace?) -> [Float] {
        var px = [Float](repeating: 0, count: Int(r.width) * Int(r.height) * 4)
        ciContext.render(im, toBitmap: &px, rowBytes: Int(r.width) * 16, bounds: r, format: .RGBAf, colorSpace: space)
        return px
    }
    /// Saturation and local contrast of the person and of the set, on small copies. The set goes half of the way towards the person, within limits.
    func measureLook(person: CIImage, matte: CIImage, set: CIImage) {
        let s8 = CGAffineTransform(scaleX: 0.125, y: 0.125), r = CGRect(x: 0, y: 0, width: W / 8, height: H / 8), w = Int(r.width), h = Int(r.height)
        func small(_ im: CIImage, _ space: CGColorSpace?) -> [Float] { bitmap(im.clampedToExtent().applyingGaussianBlur(sigma: 3).transformed(by: s8).cropped(to: r), r, space) }
        let p = lookStats(small(person, linearSpace), weight: small(matte, nil), w: w, h: h), s = lookStats(small(set, linearSpace), weight: nil, w: w, h: h)
        guard p.n > 200, s.n > 200, p.sat > 1e-3, s.sat > 1e-3, p.local > 1e-4, s.local > 1e-4 else { return }
        let a = lookSeen == 0 ? 1.0 : 0.25          // the first reading as it is, then a slow average: a hand in the picture for a moment changes little
        lookPerson.sat += (p.sat - lookPerson.sat) * a; lookPerson.local += (p.local - lookPerson.local) * a
        lookSet.sat += (s.sat - lookSet.sat) * a; lookSet.local += (s.local - lookSet.local) * a
        satWant = CGFloat(min(max(pow(lookPerson.sat / lookSet.sat, CamLook.matchHalf), 1 / CamLook.satLimit), CamLook.satLimit))
        localWant = CGFloat(min(max(pow(lookPerson.local / lookSet.local, CamLook.matchHalf) - 1, -CamLook.localLimit), CamLook.localLimit))
        if lookSeen % 12 == 0 { logLine(String(format: "camera match: saturation person %.3f, set %.3f -> x%.2f · local contrast person %.4f, set %.4f -> %+.2f", lookPerson.sat, lookSet.sat, satWant, lookPerson.local, lookSet.local, localWant)) }
        lookSeen += 1
    }
}

// Person relief: move each pixel sideways by k * relief, so near and far parts of the person shift differently
// when the virtual camera orbits. (String kernels are deprecated but still compile; move to a Metal kernel for a product.)
let warpKernel = CIKernel(source: "kernel vec4 warp(sampler src, sampler rel, float k) { vec2 d = destCoord(); float r = sample(rel, samplerTransform(rel, d)).r; return sample(src, samplerTransform(src, d - vec2(r * k, 0.0))); }")
func warp(_ im: CIImage, _ rel: CIImage, _ k: CGFloat) -> CIImage {
    guard let kern = warpKernel else { return im }
    return kern.apply(extent: im.extent, roiCallback: { i, r in i == 0 ? r.insetBy(dx: -90 * pixelScale, dy: 0) : r }, arguments: [im, rel, k]) ?? im
}

/// Depth of the live frame (Depth Anything V2 small, Core ML), a few times per second.
/// Output `relief` = 1 - d / dPerson (d is nearness): negative in front of the person's mean depth, positive behind.
final class LiveDepth {
    let request: VNCoreMLRequest
    let q = DispatchQueue(label: "depth")
    var ms = 0.0
    private var busy = false
    private let lock = NSLock(), pool = BufPool(Int(W / 2), Int(H / 2))
    private var last: (im: CIImage, pose: HeadPose?)?        // the result before, for smoothing over time
    var follow = true
    init?() {
        guard DepthMode.current != .off else { return nil }
        guard let url = Bundle.main.url(forResource: "DepthAnythingV2SmallF16", withExtension: "mlmodelc"),
              let m = try? MLModel(contentsOf: url, configuration: MLModelConfiguration()),
              let vm = try? VNCoreMLModel(for: m) else { return nil }
        request = VNCoreMLRequest(model: vm); request.imageCropAndScaleOption = .scaleFill
    }
    private func mean(_ im: CIImage, _ ext: CGRect) -> Float {
        var px = [Float](repeating: 0, count: 4)
        let a = im.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: ext)])
        ciContext.render(a, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        return px[0]
    }
    /// pose: where the head is in this frame. It comes back with the result, so the result can be moved to where the head is by then.
    /// mask must own its pixels (a pooled buffer): it is read here, on another queue, some frames later.
    func update(pb: CVPixelBuffer, mask: CIImage, pose: HeadPose? = nil, done: @escaping (CIImage, HeadPose?) -> Void) {
        lock.lock(); let was = busy; busy = true; lock.unlock()
        if was { return }
        q.async {
            defer { self.lock.lock(); self.busy = false; self.lock.unlock() }
            let t0 = CACurrentMediaTime()
            try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([self.request])
            guard let obs = self.request.results?.first as? VNPixelBufferObservation else { return }
            let ext = mask.extent
            var d = CIImage(cvPixelBuffer: obs.pixelBuffer, options: [.colorSpace: NSNull()])
            d = d.transformed(by: CGAffineTransform(scaleX: ext.width / d.extent.width, y: ext.height / d.extent.height))
            let k = CIVector(x: 1 / 0.35, y: 0, z: 0, w: 0), bias = CIVector(x: -0.30 / 0.35, y: -0.30 / 0.35, z: -0.30 / 0.35, w: 0)
            let m = mask.applyingFilter("CIColorMatrix", parameters: ["inputRVector": k, "inputGVector": k, "inputBVector": k, "inputBiasVector": bias])
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let dm = d.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]).cropped(to: ext)
            let den = self.mean(m, ext); guard den > 0.02 else { return }
            let dp = CGFloat(self.mean(dm, ext) / den); guard dp > 1e-4 else { return }
            // Extend the person's depth outward, so the warp does not tear at the silhouette.
            // Far from the person the relief is 0 (no shift): otherwise the wall around them samples their edge and draws a ghost.
            let big = CIVector(x: 1e4, y: 0, z: 0, w: 0)
            let grown0 = dm.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 40 * pixelScale]).cropped(to: ext)
            let near = grown0.applyingFilter("CIColorMatrix", parameters: ["inputRVector": big, "inputGVector": big, "inputBVector": big])
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let flat = CIImage(color: CIColor(red: dp, green: dp, blue: dp, colorSpace: linearSpace)!).cropped(to: ext)
            let grown = grown0.applyingFilter("CIBlendWithRedMask", parameters: [kCIInputBackgroundImageKey: flat, kCIInputMaskImageKey: near])
            let dExt = d.applyingFilter("CIBlendWithRedMask", parameters: [kCIInputBackgroundImageKey: grown, kCIInputMaskImageKey: m])
                .clampedToExtent().applyingGaussianBlur(sigma: 5 * pixelScale).cropped(to: ext)
            var rel = dExt.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: -1 / dp, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: 1, y: 0, z: 0, w: 1)])
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: -0.35, y: 0, z: 0, w: 1), "inputMaxComponents": CIVector(x: 0.35, y: 0, z: 0, w: 1)])
                .transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
            let half = CGRect(x: 0, y: 0, width: W / 2, height: H / 2)
            // green: how deep inside the person each spot is in THIS frame (the matte, blurred like the soft silhouette the shading uses)
            let q4 = CGAffineTransform(scaleX: 0.25, y: 0.25)
            let inside = m.cropped(to: ext).transformed(by: q4).clampedToExtent().applyingGaussianBlur(sigma: 10 * pixelScale).transformed(by: CGAffineTransform(scaleX: 2, y: 2)).cropped(to: half)
            rel = packKernel?.apply(extent: half, arguments: [rel, inside]) ?? rel
            if let l = self.last {          // smooth over time: depth flickers frame to frame
                // the result before belongs to where the head was then: bring it to where the head is in this frame before mixing.
                // The further the head went, the less of the old result is kept (smoothing is for a still face).
                let mv = self.follow ? HeadPose.move(from: l.pose, to: pose) : (t: CGAffineTransform.identity, far: 0)
                let a = CGAffineTransform(scaleX: 0.5, y: 0.5), prev = l.im.transformed(by: a.inverted().concatenating(mv.t).concatenating(a)).clampedToExtent()
                rel = rel.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": prev, "inputTime": 0.6 * Double(1 - smooth(0.08, 0.5, mv.far))]).cropped(to: half)
            }
            guard let kept = self.pool.keep(rel, half, nil) else { return }
            self.last = (kept, pose)
            let out = kept.transformed(by: CGAffineTransform(scaleX: 2, y: 2))
            self.ms = (CACurrentMediaTime() - t0) * 1000
            done(out, pose)
        }
    }
}

// ---------- The Mac's other built-in sensors (same family as the lid sensor; not public API, so not for the App Store as is).
// Light sensor: how bright the real room is, in lux, and the colour of its light.
@_silgen_name("IOHIDEventSystemClientCreate") private func hidClientCreate(_ a: CFAllocator?) -> AnyObject?
@_silgen_name("IOHIDEventSystemClientSetMatching") private func hidClientMatch(_ c: AnyObject, _ m: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices") private func hidClientServices(_ c: AnyObject) -> CFArray?
@_silgen_name("IOHIDServiceClientCopyEvent") private func hidServiceEvent(_ s: AnyObject, _ type: Int64, _ o: Int32, _ t: Int64) -> AnyObject?
@_silgen_name("IOHIDEventGetFloatValue") private func hidEventFloat(_ e: AnyObject, _ f: Int32) -> Double
final class RoomSensors {
    private var lightClient: AnyObject?, light: AnyObject?
    var kelvin: Double?, white: [Double]?        // the real room's light: colour temperature, and its colour as linear sRGB (green-weighted brightness 1)
    /// Light sensor, about once a second: lux, and the light's colour as X Y Z (Apple calibrates it; True Tone runs on the same numbers).
    func readLight() {
        if let r = clipReplay { r.light(into: self); return }      // replay of a recorded clip: the room light as it was then (Clips.swift)
        guard let s = light, let e = hidServiceEvent(s, 12, 0, 0) else { lux=nil; kelvin=nil; white=nil; return }
        let f = { (i: Int32) in hidEventFloat(e, 12 << 16 | i) }
        let lx = f(0), X = f(7), Y = f(8), Z = f(9), k = f(10)
        lux = lx.isFinite && lx >= 0 ? lx : nil
        guard X.isFinite, Y.isFinite, Z.isFinite, Y > 1e-3, k > 1000, k < 20000 else { kelvin=nil; white=nil; return }
        kelvin = k
        let x = X / Y, z = Z / Y
        white = [3.2406 * x - 1.5372 - 0.4986 * z, -0.9689 * x + 1.8758 + 0.0415 * z, 0.0557 * x - 0.2040 + 1.0570 * z]
    }
    var lux: Double?
    init() {
        if let c = hidClientCreate(kCFAllocatorDefault) {
            lightClient = c; _ = hidClientMatch(c, ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 4] as CFDictionary)
            light = (hidClientServices(c) as? [AnyObject])?.first
        }
    }
}

// ---------- The laptop's own lid angle sensor (MacBooks from 2019 on). The webcam sits in the lid, so lid angle - 90 is how far the camera looks up.
final class LidSensor {
    private var dev: IOHIDDevice?
    private let m = IOHIDManagerCreate(kCFAllocatorDefault, 0)      // must stay alive: releasing the manager closes its devices
    private let reads = DispatchQueue(label: "lid angle")
    private let lock = NSLock()
    private var latest: Double?
    private var pending = false
    private var lastRead = -Double.infinity
    init() {
        guard clipReplay == nil else { return }
        IOHIDManagerSetDeviceMatching(m, ["VendorID": 0x05AC, "ProductID": 0x8104, "UsagePage": 0x20, "Usage": 0x8A] as CFDictionary)
        let mo = IOHIDManagerOpen(m, 0), all = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>) ?? []
        for d in all {
            let o = IOHIDDeviceOpen(d, 0)
            dev = d
            if let a = Self.read(d) { latest = a; lastRead = CACurrentMediaTime(); logLine(String(format: "lid sensor: %.0f degrees", a)); return }
            dev = nil
            if o != kIOReturnSuccess { logLine(String(format: "lid sensor: device open failed %08x", UInt32(bitPattern: o))) }
        }
        logLine(String(format: "lid sensor: none (manager %08x, %d devices)", UInt32(bitPattern: mo), all.count))
    }
    /// Degrees between keyboard and screen, or nil when this Mac has no sensor.
    func angle() -> Double? {
        if let r = clipReplay { return r.v("lid") }      // replay of a recorded clip: the lid as it was then (Clips.swift)
        guard let d = dev else { clipLidSeen = nil; return nil }
        lock.lock()
        let value = CACurrentMediaTime()-lastRead < 1 ? latest : nil
        let start = !pending
        pending = true
        lock.unlock()
        if start {
            reads.async {
                let next = Self.read(d)
                self.lock.lock()
                self.latest = next
                self.lastRead = CACurrentMediaTime()
                self.pending = false
                self.lock.unlock()
            }
        }
        clipLidSeen = value
        return value
    }
    private static func read(_ d: IOHIDDevice) -> Double? {
        var rep = [UInt8](repeating: 0, count: 8); var len = rep.count
        guard IOHIDDeviceGetReport(d, kIOHIDReportTypeFeature, 1, &rep, &len) == kIOReturnSuccess, len >= 3 else { return nil }
        let a = Double(Int(rep[1]) | Int(rep[2]) << 8)
        return a > 20 && a < 180 ? a : nil
    }
}

// ---------- Calibration: what the app worked out about the real scene, and the little map that shows it
struct Calib {
    var lensTangent = tan(CaptureLens.nominalHalf * .pi / 180), principalX = 0.5
    var found = false, progress = 0.0
    var dist = 0.85, tilt = 8.0                  // metres from the camera to the face; degrees the camera looks up (estimate)
    var side = 0.0                               // real light: + from the right of the picture, - from the left
    var tone: [Double] = [1, 1, 1]               // colour cast of the real picture
    var fx = 0.5, fy = 0.33, fw = 0.16           // face in the frame (0-1, y from the top) and its width
    var mirrored = false
    var lid: Double? = nil                       // the lid angle sensor, when the Mac has one: then tilt is measured, not estimated
    var moves = false, setTilt = 8.0             // the set was rendered wide, so its camera turns to the real one; where it is now
    var w: [Double] = [1, 0.7, 0.9, 1], dirs: [Double] = [0.9, 0.76, -0.59, 0], depth: [Double] = [0.3, -0.6, 0.8, 0]
    var extra: [(i: Int, name: String)] = []     // the set's extra lights: where each one is in w, dirs and depth
}

final class MapView: NSView {
    var c = Calib() { didSet {
        if oldValue.progress < 1 && c.progress >= 1 { doneAt = CACurrentMediaTime() }
        if c.progress < 1 { doneAt = 0 }
        needsDisplay = true
        // while it calibrates, and for a moment after, the map moves by itself
        let moving = c.progress < 1 || CACurrentMediaTime() - doneAt < 1.6
        if moving && timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.needsDisplay = true } }
        if !moving { timer?.invalidate(); timer = nil }
    } }
    var saved = false
    private var timer: Timer?
    var doneAt = 0.0, savedCal = false
    override var isFlipped: Bool { true }
    private func text(_ t: String, _ p: CGPoint, _ size: CGFloat, _ color: NSColor = .white, bold: Bool = false, center: Bool = false) {
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: color]
        let n = t as NSString, sz = n.size(withAttributes: a)
        n.draw(at: CGPoint(x: center ? p.x - sz.width / 2 : p.x, y: p.y), withAttributes: a)
    }
    private func dashed(_ a: CGPoint, _ b: CGPoint, _ color: NSColor, _ width: CGFloat) {
        let p = NSBezierPath(); p.move(to: a); p.line(to: b); p.lineWidth = width; p.setLineDash([5, 4], count: 2, phase: 0); color.setStroke(); p.stroke()
        let d = CGPoint(x: b.x - a.x, y: b.y - a.y), l = max(hypot(d.x, d.y), 1), ux = d.x / l, uy = d.y / l, h = 7 + width
        let tip = NSBezierPath(); tip.move(to: b); tip.line(to: CGPoint(x: b.x - ux * h - uy * h * 0.5, y: b.y - uy * h + ux * h * 0.5))
        tip.line(to: CGPoint(x: b.x - ux * h + uy * h * 0.5, y: b.y - uy * h - ux * h * 0.5)); tip.close(); color.setFill(); tip.fill()
    }
    private func num(_ v: Double, _ f: String) -> String { String(format: f, v).replacingOccurrences(of: ".", with: ",") }
    private var shown = 0.0          // the progress the drawing has reached: it runs after the measured one, smoothly
    override func draw(_ r: NSRect) {
        let b = bounds, u = b.width / 420, now = CACurrentMediaTime()
        NSColor(white: 0.06, alpha: 0.82).setFill(); NSBezierPath(roundedRect: b, xRadius: 16 * u, yRadius: 16 * u).fill()
        let done = c.progress >= 1
        if doneAt == 0 && done { shown = 1 } else { shown += ((done ? 1.0 : c.progress) - shown) * 0.14; if shown > 0.997 { shown = 1 } }
        // each part comes in on its own stretch of the calibration: 0 = not yet, 1 = in place
        func stage(_ from: Double, _ len: Double) -> CGFloat { let t = min(max((shown - from) / len, 0), 1); return CGFloat(1 - pow(1 - t, 3)) }
        let fade = CGFloat(done && doneAt > 0 ? max(1 - (now - doneAt - 0.5) / 0.8, 0) : (done ? 0 : 1))       // what only shows while it calibrates
        let teal = NSColor(calibratedRed: 0.25, green: 0.85, blue: 0.75, alpha: 1), amber = NSColor(calibratedRed: 1, green: 0.85, blue: 0.35, alpha: 1)
        text(shown >= 1 ? "Tu escena" : "Calibrando", CGPoint(x: 18 * u, y: 12 * u), 15 * u, .white, bold: true)
        if shown < 1 { text("\(Int(shown * 100)) %", CGPoint(x: b.width - 58 * u, y: 14 * u), 12 * u, NSColor(white: 1, alpha: 0.6)) }

        // plan view, seen from above and from behind you: the laptop on top, you below it, your left is the map's left
        let ppm = 165 * u, cam = CGPoint(x: b.midX, y: 54 * u), d = min(max(c.dist, 0.45), 1.25)
        let me = CGPoint(x: cam.x - CGFloat(c.fx - c.principalX) * CGFloat(2*c.lensTangent) * CGFloat(d) * ppm, y: cam.y + CGFloat(d) * ppm)
        let cone = NSBezierPath(); cone.move(to: cam); let L = 1.55 * ppm, lensTangent = CGFloat(c.lensTangent)
        cone.line(to: CGPoint(x: cam.x - L * lensTangent * CGFloat(2*(1-c.principalX)), y: cam.y + L)); cone.line(to: CGPoint(x: cam.x + L * lensTangent * CGFloat(2*c.principalX), y: cam.y + L)); cone.close()
        NSColor(white: 1, alpha: 0.05).setFill(); cone.fill(); NSColor(white: 1, alpha: 0.14).setStroke(); cone.lineWidth = 1; cone.stroke()

        // 1. distance: the line runs from the camera to you
        let s1 = stage(0.0, 0.3)
        let a0 = CGPoint(x: cam.x, y: cam.y + 50 * u), a1 = CGPoint(x: me.x, y: me.y - 34 * u)
        let ln = NSBezierPath(); ln.move(to: a0); ln.line(to: CGPoint(x: a0.x + (a1.x - a0.x) * s1, y: a0.y + (a1.y - a0.y) * s1)); ln.lineWidth = 1; ln.setLineDash([2, 3], count: 2, phase: 0)
        NSColor(white: 1, alpha: 0.5).setStroke(); ln.stroke()
        text(c.found ? num(c.dist, "%.2f m") : "buscando tu cara…", CGPoint(x: (cam.x + me.x) / 2 + 8 * u, y: (cam.y + me.y) / 2 + 14 * u), 11 * u, NSColor(white: 1, alpha: 0.85 * s1))

        // 4. the set's lights come in last, one after the other: each line draws itself towards you
        // the window, the main light and the lamp always; an extra light of the set only while it is on
        let names = ["ventana", "luz principal", "lámpara"]
        let drawn = (0..<3).map { ($0, names[$0]) } + c.extra.filter { $0.i < min(c.w.count, c.dirs.count, c.depth.count) && c.w[$0.i] >= 0.05 }.map { ($0.i, $0.name) }
        for (k, (i, label)) in drawn.enumerated() {
            let s4 = stage(0.62 + 0.09 * Double(min(k, 2)), 0.2); if s4 <= 0 { continue }
            let x = CGFloat(c.dirs[i]) * (c.mirrored ? -1 : 1), z = CGFloat(c.depth[i]), n = max(hypot(x, z), 0.2), R = 0.95 * ppm
            let p = CGPoint(x: me.x - x / n * R, y: me.y + z / n * R * 0.8), a = CGFloat(0.25 + 0.75 * min(c.w[i], 1)) * s4
            let k = 1 - 0.68 * s4
            dashed(p, CGPoint(x: me.x + (p.x - me.x) * k, y: me.y + (p.y - me.y) * k), teal.withAlphaComponent(a), 1.2 * u)
            let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 8 * u, y: p.y - 8 * u, width: 16 * u, height: 16 * u))
            teal.withAlphaComponent(a * 0.22).setFill(); dot.fill(); teal.withAlphaComponent(a).setStroke(); dot.lineWidth = 1.2 * u; dot.stroke()
            text(label + (c.w[i] < 0.05 ? " (apagada)" : ""), CGPoint(x: p.x, y: p.y + 10 * u), 10 * u, teal.withAlphaComponent(a), center: true)
        }
        // 3. your real light: the softbox swings round from the front to the side it comes from
        let s3 = stage(0.36, 0.34)
        if abs(c.side) > 0.06, s3 > 0 {
            let th = CGFloat(min(max(c.side / 0.7, -1), 1)) * 75 * .pi / 180 * s3, R = 0.62 * ppm
            let p = CGPoint(x: me.x - sin(th) * R, y: me.y - cos(th) * R * 0.45)
            let warm = NSColor(calibratedRed: CGFloat(min(c.tone[0], 1)), green: CGFloat(min(c.tone[1], 1)), blue: CGFloat(min(c.tone[2], 1)), alpha: s3)
            dashed(p, CGPoint(x: me.x + (p.x - me.x) * 0.36, y: me.y + (p.y - me.y) * 0.36), amber.withAlphaComponent(0.95 * s3), CGFloat(1.5 + 2.5 * min(abs(c.side), 1)) * u)
            NSGraphicsContext.saveGraphicsState()
            let tr = NSAffineTransform(); tr.translateX(by: p.x, yBy: p.y); tr.rotate(byRadians: atan2(me.y - p.y, me.x - p.x) + .pi / 2); tr.concat()
            let box = NSBezierPath(roundedRect: NSRect(x: -24 * u, y: -6 * u, width: 48 * u, height: 12 * u), xRadius: 3 * u, yRadius: 3 * u)
            warm.setFill(); box.fill(); amber.withAlphaComponent(s3).setStroke(); box.lineWidth = 1.5 * u; box.stroke()
            NSGraphicsContext.restoreGraphicsState()
            text("tu luz", CGPoint(x: p.x, y: p.y + 30 * u), 11 * u, amber.withAlphaComponent(s3), bold: true, center: true)
        }
        // the laptop, seen from your chair: the lid (with the camera) is the far edge, the keyboard comes towards you
        NSColor(white: 0.55, alpha: 1).setFill(); NSBezierPath(roundedRect: NSRect(x: cam.x - 36 * u, y: cam.y + 3 * u, width: 72 * u, height: 44 * u), xRadius: 5 * u, yRadius: 5 * u).fill()
        NSColor(white: 0.25, alpha: 1).setFill(); NSBezierPath(roundedRect: NSRect(x: cam.x - 28 * u, y: cam.y + 9 * u, width: 56 * u, height: 20 * u), xRadius: 2 * u, yRadius: 2 * u).fill()
        NSColor(white: 0.9, alpha: 1).setFill(); NSBezierPath(roundedRect: NSRect(x: cam.x - 38 * u, y: cam.y - 3 * u, width: 76 * u, height: 6 * u), xRadius: 3 * u, yRadius: 3 * u).fill()
        teal.setFill(); NSBezierPath(ovalIn: NSRect(x: cam.x - 3 * u, y: cam.y - 3 * u, width: 6 * u, height: 6 * u)).fill()
        // 2. the lid, seen from the side: it opens to the angle the sensor reads
        let s2 = stage(0.18, 0.3)
        if let la = c.lid, s2 > 0 {
            let hg = CGPoint(x: cam.x + 66 * u, y: cam.y + 30 * u), LL = 22 * u, ang = (90 + (CGFloat(la) - 90) * s2) * .pi / 180
            let g = NSBezierPath(); g.move(to: CGPoint(x: hg.x + LL, y: hg.y)); g.line(to: hg); g.line(to: CGPoint(x: hg.x - cos(.pi - ang) * LL, y: hg.y - sin(.pi - ang) * LL))
            g.lineWidth = 2 * u; g.lineCapStyle = .round; g.lineJoinStyle = .round; NSColor(white: 0.85, alpha: s2).setStroke(); g.stroke()
            text(num(Double(90 + (CGFloat(la) - 90) * s2), "%.0f°"), CGPoint(x: hg.x + 4 * u, y: hg.y - 22 * u), 11 * u, NSColor(white: 1, alpha: 0.85 * s2))
        }
        // a fine ring round you closes as it measures, then goes
        if fade > 0.01 {
            let rr = 50 * u
            let full = NSBezierPath(ovalIn: NSRect(x: me.x - rr, y: me.y - 8 * u - rr, width: rr * 2, height: rr * 2)); full.lineWidth = 1 * u
            NSColor(white: 1, alpha: 0.10 * fade).setStroke(); full.stroke()
            let arc = NSBezierPath(); arc.appendArc(withCenter: CGPoint(x: me.x, y: me.y - 8 * u), radius: rr, startAngle: -90, endAngle: -90 + CGFloat(shown) * 360, clockwise: false)
            arc.lineWidth = 1.5 * u; arc.lineCapStyle = .round; teal.withAlphaComponent(fade).setStroke(); arc.stroke()
        }
        // you: a little buddy, lit on the side the real light comes from (once that is known)
        let pa = stage(0.0, 0.2), lit = c.side >= 0 ? CGFloat(180) : 0
        let dk = NSColor(calibratedRed: 0.10, green: 0.42, blue: 0.72, alpha: pa), lt0 = NSColor(calibratedRed: 0.55, green: 0.90, blue: 0.98, alpha: pa), edge = NSColor(calibratedRed: 0.05, green: 0.25, blue: 0.48, alpha: pa)
        let lt = dk.blended(withFraction: 0.35 + 0.65 * s3, of: lt0) ?? lt0
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: me.x - 40 * u, y: me.y - 10 * u, width: 80 * u, height: 40 * u)).addClip()        // the body: the top of a big oval, cut flat like a bust
        let body = NSBezierPath(ovalIn: NSRect(x: me.x - 27 * u, y: me.y - 4 * u, width: 54 * u, height: 76 * u))
        NSGradient(colors: [dk, lt])?.draw(in: body, angle: lit); edge.setStroke(); body.lineWidth = 1.2 * u; body.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let hd = NSBezierPath(ovalIn: NSRect(x: me.x - 15 * u, y: me.y - 30 * u, width: 30 * u, height: 30 * u))
        NSGradient(colors: [dk.blended(withFraction: 0.25, of: lt) ?? dk, lt])?.draw(in: hd, angle: lit); edge.setStroke(); hd.lineWidth = 1.2 * u; hd.stroke()
        NSColor(white: 1, alpha: 0.45 * pa * s3).setFill()
        NSBezierPath(ovalIn: NSRect(x: me.x + (c.side >= 0 ? -10 : 2) * u, y: me.y - 27 * u, width: 8 * u, height: 6 * u)).fill()      // the shine

        // read-out: each line appears when its part is measured
        let sideTxt = abs(c.side) < 0.06 ? "de frente" : ((c.side > 0 ? "desde tu izquierda" : "desde tu derecha") + (abs(c.side) > 0.4 ? ", fuerte" : ", suave"))
        let rb = c.tone[0] / max(c.tone[2], 1e-3), toneTxt = rb > 1.18 ? "cálida" : (rb < 0.85 ? "fría" : "neutra")
        let rows: [(String, String, CGFloat)] = [
            ("distancia", c.found ? num(c.dist, "%.2f m") : "Sin datos", s1),
            ("cámara", c.lid != nil ? num(c.lid!, "tapa a %.0f°") + num(c.tilt, " · mira %.0f° arriba") : (c.found ? num(c.moves && c.progress >= 1 ? c.setTilt : c.tilt, "mira ~%.0f° hacia arriba") : "Sin datos"), s2),
            ("tu luz", sideTxt + " · " + toneTxt, s3),
            ("set", c.moves ? "giró a tu cámara" + num(Double(c.w[1]), " · luz lateral %.1f") + (c.mirrored ? " · espejado" : "") : (c.mirrored ? "espejado" : "sin espejar"), stage(0.8, 0.2))]
        for (i, row) in rows.enumerated() {
            let y = b.height - 84 * u + CGFloat(i) * 18 * u
            text(row.0, CGPoint(x: 18 * u, y: y), 11 * u, NSColor(white: 1, alpha: 0.55)); text(row.1, CGPoint(x: 92 * u, y: y), 11 * u, NSColor(white: 1, alpha: 0.15 + 0.85 * row.2), bold: true)
        }
    }
}

final class Engine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private static let overlapDepthWithBackground = ProcessInfo.processInfo.environment["LS_DEPTH_OVERLAP_BACKGROUND"] == "1"
    private static let traceSceneStalls = ProcessInfo.processInfo.arguments.contains("--headless")
        && ProcessInfo.processInfo.environment["LS_TRACE_SERIE23_SCENE"] == "1"
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "frames")
    var presenter = PresenterMatte()
    let foregroundRescue = ForegroundRescue()
    // Offline frame comparisons must be repeatable. Live input, including
    // paced clip playback, keeps processing while the depth model loads.
    var deterministicReplay = false
    private var backgroundEvidence = BackgroundEvidence()
    /// The owner's choice (Adjust). Off: everyone the camera cuts out stays in the picture, as in a call for two.
    static let hideOthersKey = "hidePeopleBehind"
    var hidesOthers = UserDefaults.standard.object(forKey: Engine.hideOthersKey) as? Bool ?? true {
        didSet { if hidesOthers != oldValue { presenter = PresenterMatte(); logLine("people behind: " + (hidesOthers ? "hidden" : "shown")) } }
    }
    /// The middle of the head in the uncropped picture (0-1, y from the top), for the zoom to aim at. Vision's face rectangle is
    /// about as tall as it is wide in pixels and does not include the hair, so the head's middle is above the rectangle's. Frames queue.
    var headInPicture: CGPoint? {
        guard calib.found, let st = stage else { return nil }
        // 0.12 of the rectangle above its middle: between the eyes (0.23, measured 29 Nov 2026) and the nose (0).
        let eyeY = calib.fy - 0.12 * calib.fw * Double(W / H)
        let x = (st.size * CGFloat(calib.fx) * W + W * (1 - st.size) / 2 + st.dx) / W
        let fromBottom = (st.size * H * CGFloat(1 - eyeY) + H * (1 - st.size) + st.dy) / H
        return CGPoint(x: min(1, max(0, x)), y: min(1, max(0, 1 - fromBottom)))
    }
    /// The owner asks for a fresh start (Adjust > Recalibrate): everything the camera taught us about this room is read again,
    /// as on the first frame after opening. Frames queue.
    /// Told once, on the main thread, when a reading the owner asked for is complete.
    var onCalibrated: (() -> Void)?
    var calibrationAsked = false
    func recalibrate() {
        calibrationAsked = true
        logLine("recalibrate: asked by the owner, readings start again")
        lightAtPause = nil
        discardFrameHistory()
        stage?.roomMatch = RoomMatch()
        calN = 0
        calibrating = true
    }
    private var frameSequence = VNSequenceRequestHandler()
    private var fineSeg = Engine.visionRequest(.accurate)
    private var nextQualityCheck = -Double.infinity
    private var matteLabel = "Apple accurate" // presentation queue
    var segMs = 0.0

    private static func visionRequest(_ quality: VNGeneratePersonSegmentationRequest.QualityLevel) -> VNGeneratePersonSegmentationRequest {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = quality
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }

    private static var preferredVisionQuality: VNGeneratePersonSegmentationRequest.QualityLevel {
        UserDefaults.standard.string(forKey: "MatteQuality") == "balanced" ? .balanced : .accurate
    }

    /// Test whether Vision shares initialization across requests. Never seed
    /// the capture request or its temporal history with synthetic pixels.
    static func prewarmVision(startedAt: CFTimeInterval) {
        guard ProcessInfo.processInfo.environment["LS_VISION_PREWARM"] == "1" else { return }
        let quality = preferredVisionQuality, width = Int(W), height = Int(H)
        DispatchQueue.global(qos: .userInitiated).async {
            autoreleasepool {
                let started = CACurrentMediaTime()
                var buffer: CVPixelBuffer?
                let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
                guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer) == kCVReturnSuccess,
                      let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                    logLine("Vision prewarm: buffer unavailable")
                    return
                }
                let bytes = CVPixelBufferGetBaseAddress(buffer)
                if let bytes { memset(bytes, 255, CVPixelBufferGetDataSize(buffer)) }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard bytes != nil else { return }
                do {
                    try VNSequenceRequestHandler().perform([visionRequest(quality)], on: buffer)
                    let ended = CACurrentMediaTime()
                    logLine(String(format: "Vision prewarm: %.1f ms, finished %.1f ms after startup",
                                   (ended - started) * 1000, (ended - startedAt) * 1000))
                } catch {
                    logLine("Vision prewarm failed: \(error)")
                }
            }
        }
    }

    private var matteGeneration: UInt64?

    private func replacementMatte(at now: Double, generation: UInt64?) -> VNGeneratePersonSegmentationRequest? {
        guard generation != matteGeneration || now >= nextQualityCheck else { return nil }
        matteGeneration = generation
        nextQualityCheck = now + 1
        // Only an explicit balanced preference trades detail for throughput.
        let quality = Self.preferredVisionQuality
        return quality == fineSeg.qualityLevel ? nil : Self.visionRequest(quality)
    }

    var steady = true, lastMatte: CIImage?, lastSmall: CIImage?
    var lastMatteBuffer: CVPixelBuffer?, lastSmallBuffer: CVPixelBuffer?, lastMatteBottomUp = false
    let mattePool = BufPool(Int(W), Int(H)), smallPool = BufPool(Int(W / 2), Int(H / 2))
    let matteR16Pool = BufPool(Int(W), Int(H), kCVPixelFormatType_OneComponent16Half)
    private var metalMatteStorage: MetalMatteHistory?
    private var metalMatteInitialized = false
    private var metalMatte: MetalMatteHistory? {
        if !metalMatteInitialized {
            metalMatteInitialized = true
            metalMatteStorage = MetalMatteHistory()
        }
        return metalMatteStorage
    }
    private var loadedMetalMatte: MetalMatteHistory? {
        metalMatteInitialized ? metalMatteStorage : nil
    }
    let tracker = HeadTracker()
    /// The matte, held steady against the frame before (see steadyKernel). Keeps its result and a half-size copy of the frame for next time.
    func steadyMatte(_ m: CIImage, _ frame: CIImage, cameraPB: CVPixelBuffer? = nil, maskPB: CVPixelBuffer? = nil, rescuePB: CVPixelBuffer? = nil, rescueVersion: UInt64 = 0, rescueNeedsWarp: Bool = false, wait: Bool = true) -> CIImage {
        let ext = CGRect(x: 0, y: 0, width: W, height: H), half = CGRect(x: 0, y: 0, width: W / 2, height: H / 2), lin = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        // each result in its own pooled buffer: the depth queue reads this matte some frames later, so it must not be drawn over meanwhile
        guard let k = steadyKernel else { lastMatteBuffer = nil; lastSmallBuffer = nil; return m }
        if MetalRoomOutput.requested, MetalMatteHistory.requested,
           let camPB = cameraPB, let rawMaskPB = maskPB,
           let (kept, now, mattePB, smallPB) = metalMatte?.keepMetal(
               camera: camPB, rawMask: rawMaskPB,
               rescueMask: rescuePB,
               rescueVersion: rescueVersion,
               rescueNeedsWarp: rescueNeedsWarp,
               previousMatte: lastMatteBottomUp ? lastMatteBuffer : nil,
               previousGuide: lastMatteBottomUp ? lastSmallBuffer : nil,
               guidePool: smallPool, mattePool: matteR16Pool, wait: wait) {
            lastMatte = kept; lastSmall = now
            lastMatteBuffer = mattePB; lastSmallBuffer = smallPB; lastMatteBottomUp = true
            return kept
        }
        let fusedM: CIImage
        if let rescuePB {
            let rImg = CIImage(cvPixelBuffer: rescuePB, options: [.colorSpace: NSNull()])
            let rScaled = rImg.transformed(by: CGAffineTransform(scaleX: ext.width / rImg.extent.width, y: ext.height / rImg.extent.height))
            fusedM = m.cropped(to: ext).applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: rScaled.cropped(to: ext)])
        } else {
            fusedM = m
        }
        let small = frame.cropped(to: ext).clampedToExtent().applyingGaussianBlur(sigma: 2 * pixelScale).transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)).cropped(to: half)
        func stabilized(_ now: CIImage) -> CIImage {
            let native = fusedM.cropped(to: ext)
            guard let previous = lastMatte, let guide = lastSmall else { return native }
            let up = CGAffineTransform(scaleX: 2, y: 2)
            return k.apply(extent: ext, arguments: [native, previous, now.transformed(by: up), guide.transformed(by: up)]) ?? native
        }
        if MetalRoomOutput.requested, MetalMatteHistory.requested,
           let (kept, now, mattePB, smallPB) = metalMatte?.keep(guide: small, guidePool: smallPool, mattePool: mattePool,
                                                                sample: { _, _ in }, mask: stabilized) {
            lastMatte = kept; lastSmall = now
            lastMatteBuffer = mattePB; lastSmallBuffer = smallPB; lastMatteBottomUp = true
            return kept
        }
        guard let smallPB = smallPool.make(), let mattePB = mattePool.make() else {
            lastMatteBuffer = nil; lastSmallBuffer = nil
            return m
        }
        ciContext.render(small, to: smallPB, bounds: half, colorSpace: lin)
        let nowSmall = CIImage(cvPixelBuffer: smallPB, options: [.colorSpace: lin])
        ciContext.render(stabilized(nowSmall), to: mattePB, bounds: ext, colorSpace: lin)
        let kept = CIImage(cvPixelBuffer: mattePB, options: [.colorSpace: lin])
        lastMatte = kept; lastSmall = nowSmall
        lastMatteBuffer = mattePB; lastSmallBuffer = smallPB; lastMatteBottomUp = false
        return kept
    }
    let camQueue = DispatchQueue(label: "camera")
    let roomCameraPhoto: RoomCameraPhoto

    override init() {
        roomCameraPhoto = RoomCameraPhoto(queue: camQueue)
        super.init()
    }

    private let pendingLock = NSCondition()
    private var pending = 0
    private lazy var segmentation = Engine.visionRequest(.accurate)
    var plates: [Plate] = []
    var plateIndex = 0
    var onControlsChange: (() -> Void)?
    private var wasRenderingRoom = false  // frames queue
    private var roomEnabled = true
    var matched: Bool {
        get { pendingLock.lock(); defer { pendingLock.unlock() }; return roomEnabled }
        set {
            pendingLock.lock()
            let changed = roomEnabled != newValue
            roomEnabled = newValue
            pendingLock.unlock()
            if changed { onControlsChange?() }
        }
    }
    var adaptive = true         // false = plate without light matching (the v1 behaviour)
    var wrap: CGFloat = 0       // light wrap strength; W toggles it (off by default: it haloes)
    var lens = 0                // 0 webcam · 1 phone portrait · 2 85mm
    let lensNames = ["webcam", "retrato", "85mm"]
    var previewRenderer: AVSampleBufferVideoRenderer?
    weak var hud: NSTextField?
    var onNotice: ((Notice?) -> Void)?
    var noticeHold = NoticeHold(), faceNotice: String?
    var roomOrientation = RoomOrientation()
    var yawSlow = 0.0, faceYaw: Double? = nil, faceSeen = false
    weak var map: MapView?
    var calib = Calib(), calN = 0
    private var calibratingValue = true
    var calibrating: Bool {
        get { pendingLock.lock(); defer { pendingLock.unlock() }; return calibratingValue }
        set { pendingLock.lock(); calibratingValue = newValue; pendingLock.unlock() }
    }
    // Synchronized via pendingLock so capture stop/reset and buildFrame stay phase-locked.
    private var acceptedOrdinalValue: Int?
    private var acceptedOrdinal: Int? {
        get { pendingLock.withLock { acceptedOrdinalValue } }
        set { pendingLock.withLock { acceptedOrdinalValue = newValue } }
    }
    private let faceQueue = DispatchQueue(label: "same frame face detection")
    let lid = LidSensor()
    let vcam = VirtualCam()
    let sensors = RoomSensors()
    let tiltSensor = TiltSensor(); var lidRaw = 0.0, lidLogged = 0.0
    var lidMoving = 0, rollMoving = 0
    var rollSign = Double(ProcessInfo.processInfo.environment["ROLL_SIGN"] ?? "1") ?? 1
    var useSensors = true      // SENSORS=0: the light sensor and the lid sensor are not read (test bench: the same result in any room)
    var lidHeld = 0.0

    /// Read face distance and lighting from the camera image.
    /// Measure the presenter and lens softness. Room geometry is configured when the camera opens.
    private final class FaceReading {
        private static let context = CIContext(options: [.workingColorSpace: linearSpace, .cacheIntermediates: false])
        static func clearCaches() { context.clearCaches() }
        var faces: [VNFaceObservation] = []
        var humans: [VNHumanObservation] = []
        var faceY = Double.nan
        var frameRGB: [Float] = []
        let ready = DispatchGroup()

        init(_ pb: CVPixelBuffer, queue: DispatchQueue, meter: LiveFrameMeter?, detectHumans: Bool = false) {
            queue.async(group: ready) {
                let started = meter?.threadSystemTime()
                defer { meter?.finish("face worker", since:started) }
                let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
                let request = VNDetectFaceRectanglesRequest()
                var requests: [VNRequest] = [request]
                let humanRequest: VNDetectHumanRectanglesRequest?
                if detectHumans {
                    let h = VNDetectHumanRectanglesRequest()
                    h.upperBodyOnly = true
                    humanRequest = h
                    requests.append(h)
                } else {
                    humanRequest = nil
                }
                try? handler.perform(requests)
                self.faces = request.results ?? []
                self.humans = (humanRequest?.results ?? []).filter {
                    $0.confidence >= 0.45 && $0.boundingBox.width >= 0.03 && $0.boundingBox.height >= 0.06
                }
                let raw = CIImage(cvPixelBuffer: pb)
                let frame = raw.transformed(by:CGAffineTransform(scaleX:W/raw.extent.width,y:H/raw.extent.height))
                func average(_ rect: CGRect) -> [Float] {
                    var px = [Float](repeating:0,count:4)
                    let image = frame.applyingFilter("CIAreaAverage", parameters:[kCIInputExtentKey:CIVector(cgRect:rect)])
                    Self.context.render(image,toBitmap:&px,rowBytes:16,bounds:CGRect(x:0,y:0,width:1,height:1),format:.RGBAf,colorSpace:nil)
                    return px
                }
                if let b = self.faces.max(by:{ $0.boundingBox.width < $1.boundingBox.width })?.boundingBox {
                    let box = CGRect(x:b.minX*W,y:b.minY*H,width:b.width*W,height:b.height*H)
                    let fp = average(box.insetBy(dx:b.width*W*0.2,dy:b.height*H*0.2))
                    self.faceY = Double(0.2126*fp[0]+0.7152*fp[1]+0.0722*fp[2])
                }
                self.frameRGB = average(frame.extent)
            }
        }
    }

    private func calibrate(frame: CIImage, mask: CIImage, st: Stage, reading: FaceReading) {
        reading.ready.wait()
        let seenFaces = reading.faces.map { result in
            let b = result.boundingBox
            return CGRect(x: b.minX, y: 1-b.maxY, width: b.width, height: b.height)
        }
        let seenHumans = reading.humans.map { result in
            let b = result.boundingBox
            return CGRect(x: b.minX, y: 1-b.maxY, width: b.width, height: b.height)
        }
        if st.toneOpening.validFrame, st.sx.driven, !(st.toneOpening.hasHardwareCCT && st.sx.roomK != nil) {
            st.captureResponse.observe(.init(frame: frame, people: mask))
        }
        presenter.observe(seenFaces, humans: seenHumans, frame: frameCount)
        faceSeen = false
        if let f = reading.faces.max(by: { $0.boundingBox.width < $1.boundingBox.width }) {
            faceSeen = true; faceYaw = f.yaw?.doubleValue
            let b = f.boundingBox, a = calib.found ? 0.3 : 1.0
            calib.fx += (Double(b.midX) - calib.fx) * a; calib.fy += (Double(1 - b.midY) - calib.fy) * a; calib.fw += (Double(b.width) - calib.fw) * a
            calib.found = true
            // how bright the camera made the face: the middle of the face box, in linear light
            let measured = reading.faceY
            if st.toneOpening.validFrame, measured.isFinite, measured >= 0 {
                st.faceLum = st.faceLum.map { $0 + (measured - $0) * (calibrating ? 0.5 : 0.15) } ?? measured
            } else { st.faceLum = nil }
            st.lensFace = b
            if st.toneOpening.admitsCheeks, st.sx.on, let time = st.lastCaptureTime {
                let sample = reading.faces.count == 1 ? RoomMatch.sample(frame, mask: mask, face: b, yaw: faceYaw) : nil
                st.roomMatch.observe(sample, at: time)
                if st.sx.test["STATE_SIDE"] == nil {
                    let cameraSide = (st.roomMatch.exposureFace ?? sample)?.sideForDirection(yaw: faceYaw)
                    // Vision samples every 4 or 15 accepted frames. Allow that
                    // interval on lower-frame-rate cameras, plus one capture tick.
                    let gap = max(1, st.captureInterval * Double(calibrating ? 5 : 16))
                    if let cameraSide {
                        roomOrientation.observe(cameraSide, at: time, maximumGap: gap)
                    } else {
                        roomOrientation.pause(at: time)
                    }
                    st.sx.direction.observe(cameraSide.map { st.mirror ? -$0 : $0 }, at: time, maximumGap: gap,
                                            stableOpening: st.sx.photoRoom && st.roomMatch.exposureFace != nil)
                }
            }
            calib.lensTangent = tan(lensHalf * Double.pi / 180); calib.principalX = 0.5 + st.framing.dx
            calib.dist = 0.155 / (calib.fw * 2 * calib.lensTangent)
            st.dist = CGFloat(calib.dist); st.distCal = st.dist
            if let p = st.pose, p.ok { st.headCal = p.w; st.headBand = p.band } else { st.headCal = 0 }
        }
        if !faceSeen {
            if st.toneOpening.admitsCheeks, st.sx.test["STATE_SIDE"] == nil, let time = st.lastCaptureTime {
                roomOrientation.pause(at: time)
                st.sx.direction.observe(nil, at: time)
            }
            st.faceLum = nil
            st.lensFace = nil
            if st.toneOpening.admitsCheeks { st.roomMatch.observe(nil, at: st.lastCaptureTime ?? 0) }
        }
        let px = reading.frameRGB
        measureFaceNotice(yaw: faceSeen ? faceYaw : nil, faceFound: faceSeen, faceLum: st.faceLum, frameLum: Double(0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2]))
        if st.toneOpening.validFrame {
            let mx = Double(max(px[0], px[1], px[2], 1e-4))
            calib.tone = [Double(px[0]) / mx, Double(px[1]) / mx, Double(px[2]) / mx]
        }
        calib.side = Double(st.realX); calib.w = st.w.map { Double($0) }; calib.dirs = st.dirs.map { Double($0.x) }; calib.depth = st.depth.map { Double($0) }; calib.extra = st.extras.map { ($0.at, $0.name) }
        calib.lid = camOnLid && lidHeld > 0 ? lidHeld : nil
        calib.tilt = Double(st.tilt)
        if calibrating {
            if faceSeen { calN += 1 }
            calib.progress = min(Double(calN) / 24, 0.99)
            if calN >= 24 {
                calibrating = false; calN = 0
                if calibrationAsked { calibrationAsked = false; let done = onCalibrated; DispatchQueue.main.async { done?() } }
                logLine(String(format: "calibrated: face at %.2f m, light %+.2f · fixed orientation, pitch %.1f (%@)", calib.dist, calib.side, st.tiltNow, calib.lid == nil ? "set" : "lid"))
            }
        } else { calib.progress = 1 }
        calib.mirrored = st.mirror; calib.moves = st.moves; calib.setTilt = Double(st.tilt)
        guard !productUI else { return }
        let c = calib
        DispatchQueue.main.async { [weak self] in
            guard let m = self?.map, let sup = m.superview else { return }
            let big = c.progress < 1, side: CGFloat = big ? min(sup.bounds.height * 0.8, 420) : 210
            m.frame = big ? NSRect(x: sup.bounds.midX - side / 2, y: sup.bounds.midY - side / 2, width: side, height: side)
                          : NSRect(x: 12, y: sup.bounds.height - side - 12, width: side, height: side)
            m.c = c
            if c.progress > 0.6, c.progress < 1, !m.savedCal, let rep = m.bitmapImageRepForCachingDisplay(in: m.bounds) {      // and one while it calibrates
                m.cacheDisplay(in: m.bounds, to: rep); m.savedCal = true
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("map-cal.png"))
            }
            if c.progress >= 1, CACurrentMediaTime() - m.doneAt > 1.7, !m.saved, let rep = m.bitmapImageRepForCachingDisplay(in: m.bounds) {      // keep a picture of the map as proof
                m.cacheDisplay(in: m.bounds, to: rep); m.saved = true
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("map.png"))
            }
        }
    }
    var pool: CVPixelBufferPool?
    private var nv12Pool: CVPixelBufferPool?
    private var nv12Format: CMVideoFormatDescription?
    private var nv12FormatSize = SIMD2<Int>.zero
    private var replayBGRAConverter: VirtualCam.BGRAConverter?
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    // Test hooks (Synth.swift feeds made-up frames and reads these). All nil in the normal app.
    var onReplayVision: ((Double, CVPixelBuffer, String) -> Void)?
    var onReplayGPU: ((Double) -> Void)?
    var onReplayOptics: ((Stage, Double) -> Void)?
    var onPresent: ((CVPixelBuffer, CMTime) -> Void)?
    var onTiming: ((_ segMs: Double, _ processMs: Double, _ totalMs: Double) -> Void)?
    var onTaps: ((CMTime, [String: CIImage]) -> Void)?
    var dropped = 0
    /// Launch options from the environment (the same for the app and the test bench).
    func configure(_ env: [String: String]) {
        // test switches, to show what each part does: SHAPE=0 no depth shading · FOLLOW=0 depth laid over the frame as it is (as before the fix)
        if env["SHAPE"] == "0" { stage?.shape = false }
        if env["STEADY"] == "0" { steady = false }
        // FINISH=0 no vignette, black lift or (random) grain on the set · SWAY=0 leaves and leaf shadows stand still: two runs can then be compared pixel by pixel
        if env["FINISH"] == "0" { stage?.finish = false }
        if env["SWAY"] == "0" { stage?.sway = false }
        if env["SENSORS"] == "0" { useSensors = false }
        if env["FOLLOW"] == "0" { stage?.follow3 = false; liveDepth?.follow = false; moge.follow = false }
        // LIGHTS=0.15,0.7,0.9,1 fixes the four lights (window, key, lamp, ambient) · MOGE_EVERY=3 how often the model runs · MOGE_K=1 strength of the 3D light
        if let l = env["LIGHTS"]?.split(separator: ",").compactMap({ Double($0) }), l.count == 4 { stage?.manual(l.map { CGFloat($0) }); lampTarget = l[2] > 0 ? 1 : 0 }
        if let e = env["EXTRA"] { stage?.setExtra(e) }           // EXTRA=fill_l:0.8,ceiling:0.3 extra lights of the set by hand
        if let n = env["MOGE_EVERY"].flatMap({ Int($0) }), n >= 1 { mogeEvery = n }
        if let k = env["MOGE_K"].flatMap({ Double($0) }) { stage?.strength3 = CGFloat(k) }
        if env["MOGE"] == "1" || flags.contains("--moge") { setLook3D(true, wait: env["MOGE_WAIT"] == "1") { logLine($0) } }
        if env["PROBE"] == "1" || flags.contains("--probe") { setMeasured(true, wait: env["MOGE_WAIT"] == "1") { logLine($0) } }
        cadence.configure(env: env)
        syncCadencePacing(at: CACurrentMediaTime(), applyDevice: false)
    }
    var modeText: String { stage?.look3D == true ? "3D light, MoGe-2 normals every \(mogeEvery) frames (\(moge.state), \(Int(moge.ms)) ms)"
        : (stage?.needsDepthShape == true ? "depth shape" : "no depth shape") + (stage?.follow3 == false ? ", not following the head" : "") }

    /// Show a frame without leaving the GPU: Core Image renders into an IOSurface-backed buffer
    /// and the display layer presents it. A camera extension would consume the same buffer.
    private let frameMeter = UserDefaults.standard.bool(forKey: "LogFrameCost") ? LiveFrameMeter() : nil

    let cadence = ThermalCadenceController()
    private var cadenceObservers: [NSObjectProtocol] = []
    private var appliedDeviceCadence: (cameraID: String, fps: Double)?

    deinit {
        for observer in cadenceObservers { NotificationCenter.default.removeObserver(observer) }
    }

    var clockedOutput = false {
        didSet {
            cadence.setLiveCapture(clockedOutput)
            syncCadencePacing(at: CACurrentMediaTime(), applyDevice: false, refreshInput: true)
        }
    }

    private func watchCadenceConditions() {
        guard cadenceObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            ProcessInfo.thermalStateDidChangeNotification,
            .NSProcessInfoPowerStateDidChange,
        ]
        cadenceObservers = names.map { name in
            nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in
                    self?.syncCadencePacing(at: CACurrentMediaTime(), applyDevice: true)
                }
            }
        }
    }

    private func applyDeviceCadence(_ fps: Double) {
        guard let cam = selectedCamera else { return }
        if let applied = appliedDeviceCadence, applied.cameraID == cam.uniqueID, abs(applied.fps - fps) <= 1e-6 {
            return
        }
        let native = ThermalCadenceController.applyDeviceMinFrameDuration(to: cam, targetFPS: fps)
        appliedDeviceCadence = (cam.uniqueID, fps)
        if fps < ThermalCadenceController.fullFPS {
            logLine(String(format: "cadence device: %@ %.0f fps (%@)", cam.localizedName, fps, native ? "native" : "pts-gate"))
        }
    }

    private func syncCadencePacing(at now: Double, applyDevice: Bool, refreshInput: Bool = false) {
        let eval = cadence.evaluateProcessInfo(at: now)
        if eval.changed || applyDevice || refreshInput {
            // A 60 Hz camera otherwise runs Vision twice per delivered frame.
            let bypass = !clockedOutput && eval.fps == FrameCadencePacer.fullFPS
            cameraInbox.setTargetFPS(bypass ? 0 : eval.fps)
            playout.setTargetFPS(eval.fps)
            frameMeter?.paceFPS = eval.fps
        }
        if eval.changed {
            let info = ProcessInfo.processInfo
            logLine(String(format: "cadence: paceFps %.0f (tier %d, thermal %ld, lowPower %d)",
                           eval.fps, eval.tier.rawValue, info.thermalState.rawValue, info.isLowPowerModeEnabled ? 1 : 0))
        }
        if applyDevice {
            applyDeviceCadence(eval.fps)
        } else if eval.changed {
            // Preview visibility can change while the camera queue is busy.
            queue.async { [weak self] in
                guard let self else { return }
                self.applyDeviceCadence(self.cadence.currentFPS)
            }
        }
    }
    lazy var playout = FramePlayout(metered: frameMeter != nil) { [weak self] buffer, preview, reader in
        guard let self else { return (false, false) }
        let previewEnqueued = preview && self.previewRenderer?.enqueuePreview(buffer) == true
        let readerAccepted = !reader || !self.vcam.unlocked || self.vcam.send(buffer)
        return (previewEnqueued, readerAccepted)
    }

    private var metalOutput: MetalRoomOutput?
    let awaitingOutput = DispatchGroup()
    private var renderGeneration: UInt64?
    private var pendingGPU = false
    private var submittedOutput = 0, nextOutput = 0
    private var readyOutputs = [Int: () -> Void]()
    private func outputReady(_ index:Int, _ deliver:@escaping ()->Void) {
        readyOutputs[index] = deliver
        while let next = readyOutputs.removeValue(forKey:nextOutput) {
            nextOutput += 1
            next()
            finishPendingFrame()
            awaitingOutput.leave()
        }
    }
    private var metalFailed = false
    private var announcedMetal = false

    private func makeBGRABuffer() -> CVPixelBuffer? {
        if pool == nil {
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: Int(W),
                                          kCVPixelBufferHeightKey: Int(H), kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess else { return nil }
        return out
    }

    private func makeNV12Buffer() -> CVPixelBuffer? {
        if nv12Pool == nil {
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                          kCVPixelBufferWidthKey: Int(W), kCVPixelBufferHeightKey: Int(H),
                                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &nv12Pool)
        }
        var out: CVPixelBuffer?
        guard let nv12Pool, CVPixelBufferPoolCreatePixelBuffer(nil, nv12Pool, &out) == kCVReturnSuccess else { return nil }
        return out
    }

    func present(_ image: CIImage, like source: CMSampleBuffer, composited: Bool = false) {
        let useMetal = MetalRoomOutput.requested
        let boundaryInputs = useMetal && !metalFailed && metalOutput != nil ? stage?.takeBoundaryInputs() : nil
        let liveOutput = previewRenderer != nil || clockedOutput
        let useDirectNV12 = liveOutput && MetalRoomOutput.directNV12Requested && boundaryInputs != nil && Int(W) % 2 == 0 && Int(H) % 2 == 0
        guard let pb = useDirectNV12 ? makeNV12Buffer() : makeBGRABuffer() else { return }
        frameMeter?.outputBegins(pts: CMSampleBufferGetPresentationTimeStamp(source).seconds)
        let index = submittedOutput
        if useMetal {
            submittedOutput += 1
            pendingGPU = true
            awaitingOutput.enter()
        }
        if let inputs = boundaryInputs, let metalOutput {
            let generation = renderGeneration
            let pendingMatteCB = loadedMetalMatte?.takePendingCommandBuffer()
            var gpuObserver = onReplayGPU
            #if LIGHT_METER
            if gpuObserver == nil { gpuObserver = stage?.lightMeter.recordMetal }
            #endif
            let timing: ((Double) -> Void)? = gpuObserver.map { record in
                { ms in self.queue.async { if ms > 0 { record(ms) } } }
            }
            let submitted = metalOutput.submit(inputs, into: pb, existingCommandBuffer: pendingMatteCB, gpuTime: timing) { ok, history in
                self.queue.async {
                    self.outputReady(index) {
                        if let generation, !self.cameraInbox.isCurrent(generation) { return }
                        if ok, let history { inputs.record?.completed(history) }
                        var delivered = pb
                        if !ok {
                            self.metalFailed = true
                            logLine("Metal command failed; using the reference renderer")
                            let fallback = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA ? pb : self.makeBGRABuffer()
                            guard let fallback else { return }
                            ciContext.render(image, to: fallback, bounds: CGRect(x: 0, y: 0, width: W, height: H), colorSpace: self.sRGB)
                            delivered = fallback
                        }
                        self.publish(delivered, source, composited: composited)
                    }
                }
            }
            if submitted {
                if !announcedMetal {
                    announcedMetal = true
                    logLine(useDirectNV12 ? "MetalPipeline: sparse boundary to direct 420v NV12 surface"
                                          : "MetalPipeline: sparse boundary to output surface")
                }
                return
            }
            metalFailed = true
            logLine("Metal submission unavailable; using the reference renderer")
        }
        let fallbackPB: CVPixelBuffer
        if CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA {
            fallbackPB = pb
        } else {
            guard let bgra = makeBGRABuffer() else {
                if useMetal { outputReady(index) {} }
                return
            }
            fallbackPB = bgra
        }
        let startRender = frameMeter?.threadSystemTime()
        ciContext.render(image, to: fallbackPB, bounds: CGRect(x: 0, y: 0, width: W, height: H), colorSpace: sRGB)
        frameMeter?.finish("CI output", since: startRender)
        if useMetal {
            outputReady(index) { self.publish(fallbackPB, source, composited: composited) }
        } else {
            publish(fallbackPB, source, composited: composited)
        }
    }
    private func publish(_ pb: CVPixelBuffer, _ source: CMSampleBuffer, composited: Bool) {
        let isNV12 = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var fmt: CMVideoFormatDescription?
        if isNV12 {
            VirtualCam.tagNV12Rec709(pb)
            let size = SIMD2(CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
            if nv12Format == nil || nv12FormatSize != size {
                nv12Format = VirtualCam.makeNV12FormatDescription(width: size.x, height: size.y)
                nv12FormatSize = size
            }
            fmt = nv12Format
        } else {
            // say what these numbers are: without the tag the screen takes them as its own wide colour and skin comes out too saturated
            CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, sRGB, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
        }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard let f = fmt, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: f, sampleTiming: &timing, sampleBufferOut: &sb) == noErr, let buf = sb else { return }
        frameMeter?.surfaceReady(pts: timing.presentationTimeStamp.seconds)
        if let onPresent {
            let presentPB: CVPixelBuffer
            if isNV12, previewRenderer == nil {
                let converter = replayBGRAConverter ?? {
                    let c = VirtualCam.BGRAConverter()
                    replayBGRAConverter = c
                    return c
                }()
                presentPB = converter.convert(pb) ?? pb
            } else {
                presentPB = pb
            }
            onPresent(presentPB, timing.presentationTimeStamp)
        }
        if clockedOutput {
            playout.offer(buf, composited: composited, nextFit: wasRenderingRoom ? stage?.nextLensTime ?? .infinity : .infinity,
                          fitCost: stage?.lastLensCost ?? 0)
        }
        else { previewRenderer?.enqueuePreview(buf) }
        frameMeter?.presented(pts: timing.presentationTimeStamp.seconds)
        #if LIGHT_METER
        stage?.lightMeter.delivered(pb, pts: timing.presentationTimeStamp.seconds)
        #endif
    }

    // smoothed state
    var wall: [Float]? = nil                       // real wall, linear RGB
    var coef: [[Double]] = Array(repeating: [1, 0, 0, 0, 0, 0], count: 3)
    var frameCount = 0, fpsCount = 0
    var fps = 0.0, lastFps = CACurrentMediaTime(), lastSnap = 0.0
    var wallCells = 0, people = 0.0
    var toured = 0
    // 3D sets
    var scenes: [String: Scene3D] = [:]
    var use3D = true, cam = CGPoint.zero, fStop: CGFloat = 2.0
    var bg3D: CIImage? = nil, bg3DKey = "", wantKey = "", rendering = false, renderMs = 0.0
    let renderQueue = DispatchQueue(label: "scene"), snapQueue = DispatchQueue(label: "proof", qos: .utility)
    var splats: [String: SplatScene] = [:]
    private var activeStage: Stage?
    var stage: Stage? {
        get { pendingLock.withLock { activeStage } }
        set { pendingLock.withLock { activeStage = newValue } }
    }
    let roomLoadQueue = DispatchQueue(label: "room loading", qos: .userInitiated)
    var roomLoading = false             // frames queue
    var activeSetDirectory: String { stage?.directory ?? platesDir }
    var camZ: CGFloat = 0, yaw: CGFloat = 0, pitch: CGFloat = 0
    // Orbit: the virtual camera swings around the person; the person moves as a relief, the world as 3D.
    lazy var liveDepth = LiveDepth()
    let moge = MogeNormals()
    var mogeEvery = 5
    /// N, --moge or MOGE=1: the 3D look on or off. The model is loaded the first time it is asked for. Call on the frames queue.
    func setLook3D(_ on: Bool, wait: Bool = false, say: ((String) -> Void)? = nil) {
        guard let st = stage else { return }
        if !on { st.look3D = false; st.normals = nil; say?("luz 3D: NO (como antes)"); return }
        st.look3D = true
        if moge.ready { say?("luz 3D: SÍ (normales MoGe-2)"); return }
        say?("luz 3D: SÍ, cargando el modelo…")
        moge.load(wait: wait) { ok in say?(ok ? "luz 3D: SÍ (normales MoGe-2)" : "luz 3D: SÍ, sin modelo (\(self.moge.state)): usa la silueta") }
    }
    /// U, --probe or PROBE=1: the real light measured as a light map. It needs the normals, so it turns the 3D look on with it.
    func setMeasured(_ on: Bool, wait: Bool = false, say: ((String) -> Void)? = nil) {
        guard let st = stage else { return }
        st.measured = on
        if on, !st.look3D { setLook3D(true, wait: wait, say: say) }
        say?(on ? "luz medida: SÍ (mapa de luz en la cara)" : "luz medida: NO (un número izquierda/derecha, como antes)")
    }
    var relief: CIImage? = nil
    var orbit = true, orbitDeg: CGFloat = 5, theta: CGFloat = 0, reliefGain: CGFloat = 1, personDist: CGFloat = 1.0
    let hands: VNDetectHumanHandPoseRequest = { let r = VNDetectHumanHandPoseRequest(); r.maximumHandCount = 2; return r }()
    var handNear = false, lastToggle = 0.0, tip: CGPoint? = nil
    var luxSlow = 0.0
    var luxPast: [Double] = []
    var lampK: CGFloat = 1
    var lampTarget: CGFloat = 1 {
        didSet { if (lampTarget > 0.5) != (oldValue > 0.5) { onControlsChange?() } }
    }
    var cameraID = "" { didSet { if oldValue != cameraID { onControlsChange?() } } }
    var cameraName = ""
    var cameraRefocuses = false
    var cameraType = AVCaptureDevice.DeviceType.builtInWideAngleCamera
    private let framingReference = FramingReference()
    var baseLensHalf = CaptureLens.nominalHalf
    var lensHalf: Double { (stage?.framing ?? .neutral).halfAngle(baseLensHalf) }
    var camOnLid = true                // its lens (half the angle it sees across, degrees) and whether it sits in the Mac's lid
    var lensV: Double { 2 * atan(tan(lensHalf * Double.pi / 180) * 9 / 16) * 180 / Double.pi }      // the angle it sees top to bottom

    var previewVisible = true
    private var trackingDemand = false
    var virtualReaders: Bool?
    let idleReclaim = IdleReclaimCoordinator()
    var hasMetalOutput: Bool { metalOutput != nil }

    private var isCaptureNeeded: Bool {
        let callReads = virtualReaders != false && vcam.unlocked
        return previewVisible || callReads || clipTap != nil
    }

    private func cancelIdleReclaim() {
        idleReclaim.cancel()
    }

    /// Flush GPU texture caches and Core Image caches on room switch to prevent cross-room bloat.
    func flushRoomSwitchCaches() {
        metalOutput?.flushRoomSwitchCaches()
        loadedMetalMatte?.flushCaches()
        ciContext.clearCaches()
        FaceReading.clearCaches()
    }

    private func flushTransientCachesAfterStop(generation: UInt64) {
        awaitingOutput.notify(queue: queue) { [weak self] in
            guard let self, self.idleReclaim.isCurrent(generation), !self.session.isRunning else { return }
            if let p = self.pool { CVPixelBufferPoolFlush(p, .excessBuffers) }
            if let p = self.nv12Pool { CVPixelBufferPoolFlush(p, .excessBuffers) }
            self.mattePool.flush()
            self.smallPool.flush()
            self.matteR16Pool.flush()
            self.stage?.flushHoldPools()
            self.loadedMetalMatte?.flushCaches()
            self.metalOutput?.flushRoomSwitchCaches()
            self.foregroundRescue.flushPools()
            self.playout.queue.async { [weak self] in
                guard let self, self.idleReclaim.isCurrent(generation) else { return }
                self.vcam.releaseTransferBuffers()
            }
            ciContext.clearCaches()
            FaceReading.clearCaches()
        }
    }

    private func scheduleIdleReclaim() {
        idleReclaim.schedule(
            on: queue,
            immediateFlush: { [weak self] generation in
                self?.flushTransientCachesAfterStop(generation: generation)
            },
            delayedReclaim: { [weak self] generation in
                guard let self, !self.session.isRunning, !self.isCaptureNeeded else { return }
                self.reclaimIdleMemory(generation: generation)
            }
        )
    }

    /// Reclaim GPU textures, IOSurface pools, room plates, CoreML depth model, and Vision buffers while idle.
    /// Every resource rebuilds transparently on the first resumed frame with identical output.
    func reclaimIdleMemory(generation: UInt64? = nil, completion: (() -> Void)? = nil) {
        let gen = generation ?? idleReclaim.advanceGeneration()
        awaitingOutput.notify(queue: queue) { [weak self] in
            guard let self else { completion?(); return }
            if generation != nil {
                guard self.idleReclaim.isCurrent(gen), !self.session.isRunning, !self.isCaptureNeeded else {
                    completion?()
                    return
                }
            }
            self.metalOutput?.releaseIdleResources()
            self.metalOutput = nil
            self.loadedMetalMatte?.releaseTransientResources()
            if let p = self.pool {
                CVPixelBufferPoolFlush(p, .excessBuffers)
                self.pool = nil
            }
            if let p = self.nv12Pool {
                CVPixelBufferPoolFlush(p, .excessBuffers)
                self.nv12Pool = nil
            }
            self.nv12Format = nil
            self.nv12FormatSize = .zero
            self.replayBGRAConverter?.releaseBuffers()
            self.replayBGRAConverter = nil
            self.mattePool.flush()
            self.smallPool.flush()
            self.matteR16Pool.flush()
            self.stage?.releaseIdleMemory()
            self.foregroundRescue.releaseIdleMemory()
            self.playout.queue.async { [weak self] in
                guard let self, self.idleReclaim.isCurrent(gen) else { return }
                self.vcam.releaseTransferBuffers()
            }
            self.cameraInbox.performWhenInactive { [weak self] in
                guard let self, self.idleReclaim.isCurrent(gen) else { return }
                self.releaseCropPool()
                let quality = self.fineSeg.qualityLevel
                self.frameSequence = VNSequenceRequestHandler()
                self.fineSeg = Engine.visionRequest(quality)
                self.matteGeneration = nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.idleReclaim.isCurrent(gen) else { return }
                self.previewRenderer?.flush(removingDisplayedImage: true, completionHandler: nil)
            }
            ciContext.clearCaches()
            FaceReading.clearCaches()
            logLine("idle memory: reclaimed GPU, plate, pool, depth, and Vision caches")
            completion?()
        }
    }

    // All changes to session state happen on the frames queue.
    func updateCaptureDemand() {
        cadence.setPreviewVisible(previewVisible)
        guard trackingDemand, !session.inputs.isEmpty else { return }
        syncCadencePacing(at: CACurrentMediaTime(), applyDevice: true)
        // A call reading the virtual camera counts only when this Mac may send to it. Not bought, a call app that opens the camera
        // must not wake the physical camera for nothing: no frame would go out, and the extension shows its own card.
        let callReads = virtualReaders != false && vcam.unlocked
        playout.consumers(preview: previewVisible, reader: callReads)
        let needed = previewVisible || callReads || clipTap != nil
        tiltSensor.setActive(needed && camOnLid && useSensors)
        if needed {
            cancelIdleReclaim()
            if !session.isRunning {
                cameraInbox.setActive(true)
                if !UIShot.active { foregroundRescue.warmUpAsync() }
                logLine("capture demand: starting, preview \(previewVisible), virtual readers \(String(describing:virtualReaders)), call camera \(vcam.unlocked ? "unlocked" : "locked"), recording \(clipTap != nil)")
                session.startRunning()
            }
        } else if session.isRunning {
            logLine("capture demand: stopping, preview hidden, no call reading an unlocked camera, no recording")
            cameraInbox.setActive(false)
            session.stopRunning(); pauseFrameHistory()
            scheduleIdleReclaim()
        }
    }
    func start() {
        // the real camera, never our own virtual one
        guard let cam = preferredCamera(), let input = try? AVCaptureDeviceInput(device: cam) else {
            logLine("ERROR no camera"); return
        }
        session.addInput(input)
        selectCapturePreset()
        cameraID = cam.uniqueID; cameraName = cam.localizedName; setLens(cam)
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: camQueue)
        session.addOutput(out)
        SystemEffects.shared.attach(session)      // Center Stage off while capturing; read-only effects watched (SystemEffects.swift)
        trackingDemand = productUI
        clockedOutput = true
        cadence.setPreviewVisible(previewVisible)
        watchCadenceConditions()
        syncCadencePacing(at: CACurrentMediaTime(), applyDevice: true)
        let clock = playout
        if trackingDemand {
            clock.queue.async {
                self.vcam.watchReaders(on: clock.queue) { [weak self] readers in
                    self?.queue.async { [weak self] in
                        guard let self else { return }
                        if readers == true {
                            self.roomOrientation.lock()
                            self.stage?.applyOrientation(self.roomOrientation)
                        }
                        self.virtualReaders = readers
                        self.updateCaptureDemand()
                    }
                }
            }
        } else {
            clock.consumers(preview: true, reader: true)
            cameraInbox.setActive(true)
            session.startRunning()
        }
        logLine("camera: \(cam.localizedName) (\(Engine.kind(cam)), \(Engine.cameras().count) to choose from) plates: \(plates.map { $0.name })")
    }

    // Light of the place when its sets were generated (from <place>/_ref.png). With it, a set is shown
    // as generated and only the CHANGE of light since then is applied. Without it (old plates), the
    // plate's wall is forced to the real wall, which only works when the set is the same room.
    var refWall: [Float]? = nil
    var refCoef: [[Double]]? = nil

    /// Dominant background surface of a frame: its colour and a smooth map of its light falloff.
    func analyse(_ f: [Float], _ m: [Float]?) -> (cells: Int, persons: Int, now: [Float]?, sol: [[Double]]?) {
        var cells: [(x: Double, y: Double, rgb: [Float], l: Float)] = []
        var personCells = 0
        for y in 0..<GH { for x in 0..<GW {
            let i = (y * GW + x) * 4
            if let m = m {
                // a cell counts as background only if it and its neighbours hold no person
                var person = false
                for dy in -1...1 { for dx in -1...1 {
                    let xx = min(max(x + dx, 0), GW - 1), yy = min(max(y + dy, 0), GH - 1)
                    if m[(yy * GW + xx) * 4] > 0.03 { person = true }
                } }
                if m[i] > 0.5 { personCells += 1 }
                if person { continue }
            }
            let l = 0.2126 * f[i] + 0.7152 * f[i+1] + 0.0722 * f[i+2]
            if l < 0.02 || l > 0.80 { continue }      // skip black frames and blown windows
            cells.append((Double(x) / Double(GW), Double(y) / Double(GH), [f[i], f[i+1], f[i+2]], l))
        } }
        let med = median(cells.map { $0.l })
        let wallSet = cells.filter { abs($0.l - med) < 0.45 * med }   // keep the dominant surface
        guard wallSet.count >= 60 else { return (wallSet.count, personCells, nil, nil) }
        let now = (0..<3).map { c in median(wallSet.map { $0.rgb[c] }) }
        var sol: [[Double]] = []
        for c in 0..<3 {
            var ata = Array(repeating: Array(repeating: 0.0, count: 6), count: 6), atb = Array(repeating: 0.0, count: 6)
            for cell in wallSet {
                let bs = basis(cell.x, cell.y), v = Double(cell.rgb[c] / max(now[c], 1e-4))
                for i in 0..<6 { atb[i] += bs[i] * v; for j in 0..<6 { ata[i][j] += bs[i] * bs[j] } }
            }
            for i in 0..<6 { ata[i][i] += 0.5 }       // ridge: stay smooth when samples are few
            sol.append(solve(ata, atb) ?? [1, 0, 0, 0, 0, 0])
        }
        return (wallSet.count, personCells, now, sol)
    }

    func setReference(_ image: CIImage) {
        let r = analyse(grid(image), nil)
        refWall = r.now; refCoef = r.sol
        logLine("reference wall: \(r.now ?? []) cells \(r.cells)")
    }

    /// Measure the real light from the pixels Vision says are NOT a person.
    func measure(frame: CIImage, mask: CIImage) {
        let r = analyse(grid(frame), grid(mask))
        people = Double(r.persons) / Double(GW * GH)
        wallCells = r.cells
        // Not enough clean wall (people fill the frame, camera covered): keep the last good values.
        guard let now = r.now, let sol = r.sol else { return }
        let a: Float = wall == nil ? 1 : 0.12
        wall = (0..<3).map { c in (wall?[c] ?? now[c]) * (1 - a) + now[c] * a }
        for c in 0..<3 { for i in 0..<6 { coef[c][i] = coef[c][i] * Double(1 - a) + sol[c][i] * Double(a) } }
    }

    /// Small float image: per-pixel multiplier that turns the plate's light into the room's light.
    func gainMap(for plate: Plate, absolute: Bool = false) -> CIImage {
        let gw = 32, gh = 18
        var buf = [Float](repeating: 1, count: gw * gh * 4)
        let w = wall ?? plate.wall
        for y in 0..<gh { for x in 0..<gw {
            let bs = basis((Double(x) + 0.5) / Double(gw), (Double(y) + 0.5) / Double(gh))
            for c in 0..<3 {
                var lm = 0.0; for i in 0..<6 { lm += coef[c][i] * bs[i] }
                let light = Float(min(max(lm, 0.6), 1.5)) * w[c]
                if !absolute, let rw = refWall, let rc = refCoef {
                    var rl = 0.0; for i in 0..<6 { rl += rc[c][i] * bs[i] }
                    let ref = Float(min(max(rl, 0.6), 1.5)) * rw[c]
                    buf[(y * gw + x) * 4 + c] = min(max(light / max(ref, 1e-4), 0.85), 1.2)   // follow small light changes only; a big change means a new capture
                } else {
                    buf[(y * gw + x) * 4 + c] = light / max(plate.wall[c], 1e-4)
                }
            }
        } }
        let data = buf.withUnsafeBufferPointer { Data(buffer: $0) }
        let im = CIImage(bitmapData: data, bytesPerRow: gw * 16, size: CGSize(width: gw, height: gh), format: .RGBAf, colorSpace: linearSpace)
        return im.clampedToExtent().transformed(by: CGAffineTransform(scaleX: W / CGFloat(gw), y: H / CGFloat(gh))).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    }

    lazy var cameraInbox = CameraInbox(waitForSpace: { [weak self] in self?.waitForReplaySlot() }) { [weak self] frame in
        self?.buildFrame(frame.sample, arrival: frame.arrival, generation: frame.generation)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let device = (connection.inputPorts.first?.input as? AVCaptureDeviceInput)?.device
        if let device { framingReference.stamp(sampleBuffer,from:device) }
        roomCameraPhoto.offer(sampleBuffer.imageBuffer)
        receiveCameraFrame(sampleBuffer, device:device)
    }

    @discardableResult func receiveCameraFrame(_ sample: CMSampleBuffer, device: AVCaptureDevice? = nil) -> CMTime? {
        let arrival = CACurrentMediaTime()
        syncCadencePacing(at: arrival, applyDevice: false)
        observeCapture(sample, device: device)
        switch cameraInbox.offerPaced(sample, at: arrival) {
        case .accepted(let displaced):
            frameMeter?.captureEvent(sample, arrival: arrival, displaced: displaced)
            return displaced
        case .paced:
            frameMeter?.captureEvent(sample, arrival: arrival, reason: "paced")
            return sample.presentationTimeStamp
        case .inactive:
            frameMeter?.captureEvent(sample, arrival: arrival)
            return nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = CACurrentMediaTime()
        if clockedOutput { playout.capture(sampleBuffer.presentationTimeStamp) }
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil) as? String ?? "unknown"
        frameMeter?.captureEvent(sampleBuffer, arrival: arrival, reason: reason)
    }

    private func observeCapture(_ original: CMSampleBuffer, device: AVCaptureDevice? = nil) {
        if clockedOutput { playout.capture(original.presentationTimeStamp) }
        clipTap?.add(original,device:device)
    }

    private var cropPoolStorage: BufPool?
    private func activeCropPool() -> BufPool {
        if let existing = cropPoolStorage { return existing }
        let created = BufPool(Int(W), Int(H), kCVPixelFormatType_32BGRA)
        cropPoolStorage = created
        return created
    }
    private func releaseCropPool() {
        cropPoolStorage?.flush()
        cropPoolStorage = nil
    }
    /// A file can feed every image synchronously, with backpressure at the decoder.
    func ingest(_ original: CMSampleBuffer) {
        let arrival = frameMeter.map { _ in CACurrentMediaTime() }
        observeCapture(original)
        buildFrame(original, arrival: arrival, generation: nil)
    }

    private func buildFrame(_ original: CMSampleBuffer, arrival: Double?, generation: UInt64?) {
        pendingLock.lock()
        guard pending < 2 else { dropped += 1; pendingLock.unlock(); return }
        pending += 1
        let renderRoom = roomEnabled, captureStage = activeStage
        pendingLock.unlock()
        var queued = false
        defer { if !queued { finishPendingFrame() } }
        let startNormalize=frameMeter?.threadSystemTime()
        guard captureStage != nil || !plates.isEmpty, let sampleBuffer = CaptureLens.normalized(original, pool:activeCropPool()),
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameMeter?.finish("capture normalize",since:startNormalize)
        let tIn = CACurrentMediaTime()
        let framing = CameraFraming.read(original)?.0 ?? .neutral
        let conditions = frameMeter?.conditions.sample(raw: original, input: pb, at: tIn)
        let (first, ordinal, isCalibrating): (Bool, Int, Bool) = pendingLock.withLock {
            let first = acceptedOrdinalValue == nil
            let ordinal = (acceptedOrdinalValue ?? frameCount) + 1
            return (first, ordinal, calibratingValue)
        }
        let needsReading = renderRoom && captureStage != nil && (first || ordinal % (isCalibrating ? 4 : 15) == 0)
        // Read the original sample before any geometry conversion drops vendor or EXIF attachments.
        let exposure = CameraExposure(original, diagnostics: conditions != nil)
        let photometry = CapturePhotometry(original)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let faceReading = needsReading ? FaceReading(pb,queue:faceQueue,meter:frameMeter,detectHumans:hidesOthers) : nil
        var matte: CVPixelBuffer?
        var requestSeconds = 0.0
        func performMatte(_ request: VNGeneratePersonSegmentationRequest) throws {
            let before = frameMeter != nil || onReplayVision != nil ? CACurrentMediaTime() : nil
            try frameSequence.perform([request], on: pb)
            if let before { requestSeconds += CACurrentMediaTime() - before }
        }
        var depthTask: ForegroundRescue.DepthTask?
        if renderRoom, stage != nil {
            if !UIShot.active { depthTask = foregroundRescue.startDepth(camera: pb, at: pts, frame: ordinal, waitForLoad: deterministicReplay) }
            let startVision = frameMeter?.threadSystemTime()
            defer { frameMeter?.finish("Vision caller", since:startVision) }
            // Change ownership only after the new request returns this camera frame's mask.
            if let next = replacementMatte(at: tIn, generation: generation) {
                do {
                    try performMatte(next)
                    if let first = next.results?.first {
                        fineSeg = next
                        matte = first.pixelBuffer
                        let name = next.qualityLevel == .balanced ? "balanced" : "accurate"
                        logLine("matte: Apple Vision " + name)
                    }
                } catch { logLine("matte: quality change failed; keeping current request") }
            }
            if matte == nil {
                do { try performMatte(fineSeg) } catch {
                    usage.recordError(code: "vision_matte_failed", detail: "\(error)", camera: selectedCamera?.localizedName)
                    return
                }
                guard let result = fineSeg.results?.first else { return }
                matte = result.pixelBuffer
            }
        }
        let label = fineSeg.qualityLevel == .balanced ? "Apple balanced" : "Apple accurate"
        let tSeg = CACurrentMediaTime()
        if let generation, !cameraInbox.isCurrent(generation) { return }
        acceptedOrdinal = ordinal
        queued = true
        queue.async {
            self.pendingGPU = false
            defer { if !self.pendingGPU { self.finishPendingFrame() } }
            if let generation, !self.cameraInbox.isCurrent(generation) { return }
            self.renderGeneration = generation
            let tP = CACurrentMediaTime()
            if let arrival {
                if let conditions {
                    self.frameMeter?.conditions.report(conditions, device: self.selectedCamera,
                                                       preview: self.previewVisible && self.previewRenderer != nil, readers: self.virtualReaders)
                }
                self.frameMeter?.begin(pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds,
                                       arrival: arrival, visionStart: tIn, visionEnd: tSeg, dequeue: tP, request: requestSeconds)
            }
            self.stage?.zoom.advance(at: CACurrentMediaTime())
            if renderRoom {
                self.wasRenderingRoom = true
                self.matteLabel = label
                if let matte { self.onReplayVision?(requestSeconds * 1000, matte, label) }
                self.segMs += ((tSeg - tIn) * 1000 - self.segMs) * 0.1
                self.frameMeter?.lastMatteMS = (tSeg-tIn)*1000
                self.process(sampleBuffer, nativeCamera: original.imageBuffer, framing:framing, exposure:exposure, photometry:photometry, fine: matte, faceReading:faceReading, depthTask: depthTask)
            } else {
                if self.wasRenderingRoom { self.discardFrameHistory() }
                self.wasRenderingRoom = false
                self.frameCount += 1
                self.fpsCount += 1
                let now = CACurrentMediaTime()
                if now - self.lastFps >= 1 {
                    self.fps = Double(self.fpsCount) / (now - self.lastFps)
                    self.fpsCount = 0
                    self.lastFps = now
                }
                let raw = CIImage(cvPixelBuffer: original.imageBuffer ?? pb)
                let normalize = CaptureLens.frameTransform(from: raw.extent.size)
                let crop = self.stage?.zoom.transform(width: W) ?? .identity
                self.present(raw.transformed(by: normalize.concatenating(crop)), like: sampleBuffer)
            }
            if conditions != nil {
                logLine(exposure.log(at: pts, lux: self.useSensors ? self.sensors.lux : nil,
                                     face: renderRoom ? self.stage?.faceLum : nil, shown: self.noticeHold.shown == "dark"))
            }
            let tE = CACurrentMediaTime(); self.onTiming?((tSeg - tIn) * 1000, (tE - tP) * 1000, (tE - tIn) * 1000)
        }
    }
    /// Our own stop: frame-to-frame history goes, what the camera taught us about the room stays.
    /// The real room's light when our own stop began. The first frames back are compared with it.
    var lightAtPause: (lux: Double, until: Double?)?
    /// The readings are kept through our own stop because the room is most likely the same. The Mac's light sensor
    /// says when it is not (another room, a lamp switched): one stop of difference, and the readings start again.
    private func roomChangedDuringPause(at pts: Double) -> Bool {
        guard let held = lightAtPause else { return false }
        let until = held.until ?? pts + 2
        if let lux = sensors.lux, abs(log2(max(lux, 4) / max(held.lux, 4))) > 1 {
            logLine(String(format: "capture demand: the room changed while stopped (%.0f lx, now %.0f lx), readings start again", held.lux, lux))
            lightAtPause = nil
            return true
        }
        lightAtPause = pts >= until ? nil : (held.lux, until)
        return false
    }
    private func pauseFrameHistory() {
        acceptedOrdinal = nil
        resetNotice()
        if frameMeter != nil { foregroundRescue.logTelemetrySummary() }
        frameMeter?.pause()
        lightAtPause = sensors.lux.map { ($0, nil) }
        lastMatte = nil
        lastSmall = nil
        lastMatteBuffer = nil
        lastSmallBuffer = nil
        presenter = PresenterMatte()
        foregroundRescue.reset()
        backgroundEvidence = BackgroundEvidence()
        loadedMetalMatte?.resetRescueHistory()
        stage?.shake.clearDeferred()
        stage?.pauseCaptureReadings()
    }
    /// A replay of a joined clip stops the camera where the recording did.
    func replayCameraStop() { logLine("capture demand: stopping (replay)"); pauseFrameHistory() }
    private func discardFrameHistory() {
        acceptedOrdinal = nil
        resetNotice()
        if virtualReaders != true {
            roomOrientation = RoomOrientation()
        }
        lastMatte = nil
        lastSmall = nil
        lastMatteBuffer = nil
        lastSmallBuffer = nil
        presenter = PresenterMatte()
        foregroundRescue.reset()
        backgroundEvidence = BackgroundEvidence()
        loadedMetalMatte?.resetRescueHistory()
        stage?.shake.clearDeferred()
        stage?.lastCaptureTime = nil
        stage?.discardCaptureReadings()
    }
    /// The decoder or Vision worker may wait here. AVCapture’s delegate never waits.
    func waitForReplaySlot() {
        pendingLock.lock()
        while pending >= 2 { pendingLock.wait() }
        pendingLock.unlock()
    }
    private func finishPendingFrame() {
        pendingLock.lock()
        pending -= 1
        pendingLock.signal()
        pendingLock.unlock()
    }
    private func process(_ sampleBuffer: CMSampleBuffer, nativeCamera: CVPixelBuffer?, framing:CameraFraming, exposure:CameraExposure, photometry:CapturePhotometry, fine: CVPixelBuffer?, faceReading:FaceReading?, depthTask: ForegroundRescue.DepthTask? = nil) {
        defer { loadedMetalMatte?.flushPending() }
        let startFrame=frameMeter?.threadSystemTime()
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        if let st = stage, pts.isFinite {
            st.roomCamera.observe(framing)
            if framing != st.framing {
                // Bring the previous filtered face measurement into THIS image's coordinates
                // before Vision's next face rectangle. Its angular size and distance are unchanged.
                let old = st.framing, ratio = framing.scale / old.scale
                if calib.found {
                    calib.fx = 0.5 + framing.dx + (calib.fx-0.5-old.dx)*ratio
                    calib.fy = 0.5 - framing.dy + (calib.fy-0.5+old.dy)*ratio
                    calib.fw *= ratio
                }
                st.headCal *= ratio
                st.measuredFX = st.measuredFX.map { $0 * ratio }
                st.framing = framing
                st.cameraHalf = CGFloat(lensHalf)
                calib.lensTangent = tan(lensHalf * Double.pi / 180); calib.principalX = 0.5 + framing.dx
            }
            if let previous = st.lastCaptureTime {
                if pts < previous {
                    // Restarted camera PTS clock (e.g. Continuity / USB restart): reset all PTS-gated timers.
                    st.nextMetadataTime = -.infinity; st.nextLightTime = -.infinity
                    st.sx.clearTimers(); st.roomMatch.resetTimers()
                    st.captureInterval = 0
                } else {
                    st.captureInterval = min(0.5, pts - previous)
                }
            }
            st.lastCaptureTime = pts
            st.applyOrientation(roomOrientation)
            if pts >= st.nextMetadataTime {
                let first = !st.nextMetadataTime.isFinite
                st.nextMetadataTime = pts+0.5
                if let half = CaptureLens.halfAngle(sampleBuffer) {
                    baseLensHalf = framing.scale == 1 ? half : atan(tan(half * .pi / 180)*framing.scale)*180 / .pi; st.cameraHalf=CGFloat(half)
                    st.measuredFX=Double(W)/2/tan(half*Double.pi/180)
                }
                if let tl=clipReplay {
                    st.capturePhoto.seconds=tl.v("exposureSeconds");st.capturePhoto.iso=tl.v("iso")
                    st.capturePhoto.aperture=tl.v("fNumber");st.capturePhoto.focalMM=tl.v("focalMM")
                    st.capturePhoto.subjectMetres=tl.v("subjectMetres")
                    if let fx=tl.v("focalPx720") { st.measuredFX=fx * pixelScale }
                } else { st.capturePhoto = photometry }
                if first { logLine("capture metadata: focus distance " + (st.capturePhoto.subjectMetres == nil ? "unavailable" : "available")) }
            }
        }
        frameCount += 1; fpsCount += 1
        let raw = CIImage(cvPixelBuffer: pb)
        var frame = raw.transformed(by: CGAffineTransform(scaleX: W / raw.extent.width, y: H / raw.extent.height))
        // The original sample retains exposure metadata that a geometry conversion can drop.
        var maskPB = fine
        if maskPB == nil {
            try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([segmentation])
            maskPB = segmentation.results?.first?.pixelBuffer
        }
        guard let maskPB else { return }
        // Vision returns coverage. Applying a display transfer function erases translucent fingers.
        var mask = CIImage(cvPixelBuffer: maskPB, options: [.colorSpace: NSNull()])
        mask = mask.transformed(by: CGAffineTransform(scaleX: frame.extent.width / mask.extent.width, y: frame.extent.height / mask.extent.height))
        if lightAtPause != nil, useSensors { sensors.readLight() }
        if roomChangedDuringPause(at: pts) { discardFrameHistory() }
        if let st = stage {
            st.lastCameraExposure = exposure
            let measureColor = frameCount.isMultiple(of: 15) && st.photoInteriorShare > 0
            st.observeToneOpening(.init(camera: pb, people: maskPB, measureColor: measureColor),
                                  metadata: exposure.values, at: pts)
            if !st.toneOpening.admitsCheeks { roomOrientation.pause(at: pts) }
        }
        let cameraPeople = mask
        let calibrationDue = faceReading != nil || stage?.calls == 0
        stage?.replayProbe?("apple",cameraPeople)
        let matteStart = frameMeter.map { _ in CACurrentMediaTime() }
        // Rescue over-ear headphones and held objects (phones, mugs, newspapers, books, bottles)
        // BEFORE PresenterMatte connectivity so wide held objects bridge split shoulders/arms
        // instead of letting PresenterMatte drop the presenter's shoulder as a detached island.
        let bystanderActive = hidesOthers && presenter.hasActiveBystander(at: frameCount)
        let rescueState: ForegroundRescue.MaskState?
        let beforeDepthAndBackground = Self.traceSceneStalls ? CACurrentMediaTime() : 0
        var depthMap = fine == nil || Self.overlapDepthWithBackground ? nil : depthTask?.wait()
        let background = fine == nil || bystanderActive ? nil
            : backgroundEvidence.observe(camera: pb, matte: maskPB, frame: frameCount)
        if Self.overlapDepthWithBackground, fine != nil { depthMap = depthTask?.wait() }
        let afterDepthAndBackground = Self.traceSceneStalls ? CACurrentMediaTime() : 0
        let trackDepthUncertainty = foregroundRescue.depthMode == .gated
        if let st = stage, fine != nil, !bystanderActive, !UIShot.active {
            let syncTrigger = foregroundRescue.submit(
                camera: pb, personMask: maskPB, faceBox: st.lensFace,
                rejectedFaces: [], background: background, hasCurrentDepth: depthMap != nil,
                at: pts, frame: frameCount, waitForGatedReplay: deterministicReplay
            )
            if depthMap == nil, let syncTrigger, trackDepthUncertainty {
                depthMap = foregroundRescue.wakeAndPredictSync(
                    reason: syncTrigger, camera: pb, at: pts, frame: frameCount,
                    waitForLoad: deterministicReplay
                )
            }
            if let depthMap {
                rescueState = foregroundRescue.composeSync(personMask: maskPB, depth: depthMap, background: background,
                                                           faceBox: st.lensFace, at: pts, frame: frameCount)
            } else {
                rescueState = foregroundRescue.currentMaskState(at: pts)
            }
        } else {
            rescueState = nil
        }
        let rescuePB = rescueState?.buffer
        if let probe = stage?.replayProbe {
            let rescue = rescuePB.map { CIImage(cvPixelBuffer: $0, options: [.colorSpace: NSNull()]) }
            probe("rescue", rescue ?? CIImage.black.cropped(to: mask.extent))
        }
        var wokeInPresenter = false
        let selection = hidesOthers ? fine.flatMap {
            presenter.selection(
                in: $0, rescue: rescuePB, depth: depthMap, camera: pb, frame: frameCount,
                background: background, trackUncertainty: trackDepthUncertainty,
                onDemandDepth: trackDepthUncertainty && depthMap == nil ? { reason in
                    wokeInPresenter = true
                    return self.foregroundRescue.wakeAndPredictSync(
                        reason: reason, camera: pb, at: pts, frame: self.frameCount,
                        waitForLoad: self.deterministicReplay
                    )
                } : nil
            )
        } : nil
        if trackDepthUncertainty, !wokeInPresenter, let trigger = presenter.depthTrigger {
            foregroundRescue.noteGateTrigger(trigger, at: pts, frame: frameCount)
        }
        // Stabilize native coverage only. Ownership is a current-frame decision:
        // remembering it briefly brings the rear person's hair and shirt back after a crossing.
        if let st = stage, fine != nil, steady {
            let waitForMatte = st.shake.enabled || st.shake.trace != nil || st.framing != .neutral
                || cameraRefocuses || st.needsDepthShape || st.look3D || st.tapOn || st.fine || !st.cleanEdge
                || st.onReplayMatte != nil || st.replayProbe != nil
                || selection != nil || presenter.handSupport != nil || !MetalRoomOutput.requested || metalFailed
            let rescueVersion = rescueState?.version ?? 0
            let rescueNeedsWarp = rescueState.map { (pts - $0.submitTime) > 0.005 } ?? false
            mask = steadyMatte(mask, frame, cameraPB: pb, maskPB: maskPB, rescuePB: rescuePB,
                               rescueVersion: rescueVersion, rescueNeedsWarp: rescueNeedsWarp, wait: waitForMatte)
        } else {
            lastMatte = nil; lastMatteBuffer = nil; lastSmallBuffer = nil
            loadedMetalMatte?.resetRescueHistory()
            if let rescuePB {
                let rImg = CIImage(cvPixelBuffer: rescuePB, options: [.colorSpace: NSNull()])
                let rScaled = rImg.transformed(by: CGAffineTransform(scaleX: frame.extent.width / rImg.extent.width, y: frame.extent.height / rImg.extent.height))
                mask = mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: rScaled])
            }
        }
        if let matteStart { frameMeter?.matteFinished(pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds, since:matteStart) }
        var rejected: CIImage?
        if let selection {
            mask = mask.applyingFilter("CIMultiplyCompositing", parameters:[kCIInputBackgroundImageKey:selection.people])
            if let ownership=selection.ownership { mask=ownership.apply(to:mask,native:cameraPeople,rejected:&rejected) }
            if let shoulder = selection.rejectedShoulder {
                rejected = rejected.map {
                    shoulder.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0])
                } ?? shoulder
            }
            if let guardImage = selection.rearGuard {
                mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: guardImage])
            }
        }

        if stage == nil, frameCount % 6 == 0 { measure(frame: frame, mask: mask) }      // about 5 times per second
        // Touch the set's light with a fingertip to switch it.
        if frameCount % 3 == 0, stage == nil, let hot = plates[plateIndex % plates.count].hot {      // not in a 3D set: there the keys switch the lights
            try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([hands])
            var near = false; tip = nil
            for h in hands.results ?? [] {
                for j in [VNHumanHandPoseObservation.JointName.indexTip, .middleTip] {
                    guard let pt = try? h.recognizedPoint(j), pt.confidence > 0.4 else { continue }
                    var q = CGPoint(x: pt.location.x, y: 1 - pt.location.y)
                    if let st = stage { q = CGPoint(x: 0.5 + (q.x - 0.5) * st.size + st.dx / W, y: q.y * st.size - st.dy / H) }   // where the hand is drawn
                    if tip == nil { tip = q }
                    if hypot((q.x - hot.x) * 16 / 9, q.y - hot.y) < 0.16 { near = true; tip = q }
                }
            }
            let now = CACurrentMediaTime()
            if near && !handNear && now - lastToggle > 1.0 { lampTarget = lampTarget > 0.5 ? 0 : 1; lastToggle = now; logLine("touch -> lamp \(lampTarget)") }
            handNear = near
        }

        if let st = stage {
            if st.sx.driven { st.sx.lampOff = lampTarget <= 0.5 } else { st.target[2] = lampTarget > 0.5 ? st.base[2] * (1 - 0.85 * st.dayNow) : 0 }
            // every frame, so the room keeps up with the screen. The sensor flickers between two neighbouring degrees: only a 2 degree move counts
            if useSensors, pts >= st.nextLightTime { st.nextLightTime=pts+0.25; sensors.readLight()
                if st.sx.driven { st.sx.feed(lux:camOnLid ? sensors.lux : nil,kelvin:camOnLid ? sensors.kelvin : nil) }
                if st.toneOpening.validFrame, let c = st.dayKeepsPerson ? nil : sensors.white {       // the camera's own white balance takes out most of the room light's colour; about a quarter stays on the skin
                    let g = c.map { CGFloat(pow(1 / max($0, 0.2), CameraLight.remainingCast)) }, n = 0.2126 * g[0] + 0.7152 * g[1] + 0.0722 * g[2]
                    for i in 0..<3 { st.realTint[i] += (g[i] / n - st.realTint[i]) * 0.3 }
                } }
            // A light goes on or off in the real room: the set's lamp does the same, so your face and the room change together.
            // Only a sudden step counts (the slow value follows clouds and dusk); L still switches it by hand.
            if frameCount % 30 == 0, !st.sx.driven, let lx = sensors.lux {      // with states the level is one of the measures that choose the state
                if luxSlow <= 0 { luxSlow = lx }
                // a step is a jump within two seconds, not a slow rise (a cloud, a screen getting brighter): compare with the reading two seconds back
                luxPast.append(lx); if luxPast.count > 3 { luxPast.removeFirst() }
                let was = luxPast[0], jump = was > 0 && (lx > was * 1.4 || lx < was * 0.68)
                if !jump { luxSlow += (lx - luxSlow) * 0.3 }
                else if lx > luxSlow * 1.4, lx - luxSlow > 12 { lampTarget = 1; logLine(String(format: "real light on (%.0f -> %.0f lx) -> set lamp on", luxSlow, lx)); luxSlow = lx }
                else if lx < luxSlow * 0.68, luxSlow - lx > 12 { lampTarget = 0; logLine(String(format: "real light off (%.0f -> %.0f lx) -> set lamp off", luxSlow, lx)); luxSlow = lx }
            }
            if let lx = sensors.lux {          // real room dark (under about 50 lux): the set's daylight comes down with it, in steps so the room image can be held
                let u = min(max((lx - 6) / 44, 0), 1), f = CGFloat(0.3 + 0.7 * u * u * (3 - 2 * u))
                if abs(f - st.roomDay) > 0.08 || (f == 1) != (st.roomDay == 1) { st.roomDay = f }
                let v = min(max((log(max(lx, 1)) - log(60)) / (log(300) - log(60)), 0), 1), d = CGFloat(v * v * (3 - 2 * v))
                if abs(d - st.luxDay) > 0.08 || (d == 1) != (st.luxDay == 1) || (d == 0) != (st.luxDay == 0) { st.luxDay = d }
            }
            let needsPose = cameraRefocuses || st.needsDepthShape || st.look3D || st.tapOn
            st.pose = needsPose ? tracker.pose(mask: mask, faceWidth: CGFloat(calib.found ? calib.fw : 0.12)) : nil
            if let p = st.pose, p.ok, st.headCal > 0, p.band == st.headBand, p.w > 1 { st.dist += (st.distCal * st.headCal / p.w - st.dist) * 0.5 }   // every frame, not only at each face measure
            if st.look3D {
                if frameCount % mogeEvery == 0, let p = st.pose, moge.ready {
                    let own = (fine != nil && steady) ? mask : (mattePool.keep(mask, CGRect(x: 0, y: 0, width: W, height: H), nil) ?? mask)
                    moge.update(frame: frame, mask: own, pose: p) { n, q in
                        self.queue.async {
                            guard let current = self.stage, current.look3D else { return }
                            current.normals = n; current.normalsPose = q
                            if current.measured { current.probe.measure(frame: frame, normals: n, pose: q) }
                        }
                    }
                }
            } else if st.needsDepthShape, frameCount % 3 == 0, let ld = liveDepth {
                // without the steady matte the mask is not in a buffer of ours: give the depth queue its own copy
                let own = (fine != nil && steady) ? mask : (mattePool.keep(mask, CGRect(x: 0, y: 0, width: W, height: H), nil) ?? mask)
                ld.update(pb: pb, mask: own, pose: st.pose) { r, p in
                    self.queue.async { self.stage?.relief = r; self.stage?.reliefPose = p }
                }
            }
            // The lid sensor gives whole degrees, 1 to 3 at a time, a frame or two after the picture moved. It says whether the camera moves and
            // where it ends; the picture gives each frame's turn in between (Shake.follow). The Mac's own tilt (lap, stand) is taken off: what counts is where the camera looks.
            if useSensors, camOnLid, let raw = lid.angle() {
                let a = raw - (tiltSensor.basePitch ?? 0)
                st.shake.lidReading = raw; st.shake.basePitch = tiltSensor.basePitch ?? 0
                if abs(a - lidHeld) >= 0.6 { lidMoving = 30 } else if lidMoving > 0 { lidMoving -= 1 }
                // a new whole degree, or the Mac itself tilted by half a degree (its tilt sensor wanders by hundredths while still)
                if raw != lidRaw || abs(a - lidHeld) >= 0.5 || lidHeld == 0 {
                    let firstReading = lidHeld == 0; lidRaw = raw
                    if abs(a - lidLogged) >= 2 { lidLogged = a; logLine(String(format: "lid %.0f, Mac tilted %.0f -> camera looks up %.0f -> set camera %.1f", raw, tiltSensor.basePitch ?? 0, a - 90, st.roomPitch(CGFloat(a - 90)))) }
                    lidHeld = a; if st.lidAngle == 0 { st.lidRef = CGFloat(a) }; st.lidAngle = CGFloat(a); st.tilt = min(max(CGFloat(a - 90), st.tiltRange.lowerBound), st.tiltRange.upperBound)
                    if firstReading { st.tiltNow = st.roomPitch(st.tilt) }
                }
            }
            // Only a lid-mounted camera shares the roll of the Mac.
            if useSensors, st.moves {
                let r = camOnLid ? tiltSensor.roll.map { $0 * rollSign } : nil      // from the picture the roll swung between 0 and 10 with the Mac level (2026-11-22): not used
                // a step of 0.3 starts a roll; while it lasts the set takes every reading (no 0.3 degree stairs, no easing)
                if let r { let v = CGFloat(abs(r) < 1 ? 0 : min(max(r, -6), 6)); if abs(v - st.roll) >= 0.3 || (v == 0) != (st.roll == 0) { st.roll = v; rollMoving = 15 } else if rollMoving > 0 { rollMoving -= 1; st.roll = v } }
            }
            let choosingOrientation = !roomOrientation.locked
            let beforeCalibration = Self.traceSceneStalls ? CACurrentMediaTime() : 0
            if calibrationDue {
                let reading = faceReading ?? FaceReading(pb,queue:faceQueue,meter:frameMeter,detectHumans:hidesOthers)
                calibrate(frame:frame,mask:cameraPeople,st:st,reading:reading)
                if choosingOrientation, st.sx.on, st.sx.test["STATE_SIDE"] == nil,
                   reading.faces.count == 1, let face = st.lensFace, let yaw = faceYaw, abs(yaw) < 0.30,
                   st.toneOpening.reason != "AWB", st.toneOpening.reason != "AE" {
                    roomOrientation.observeRim(at: pts) {
                        CaptureLuma.rimVote(camera: pb, people: maskPB, face: face)
                    }
                }
            }
            if choosingOrientation {
                if st.toneOpening.admitsCheeks { roomOrientation.advance(to: pts) }
                // Resolve the opening vote once. A reader connecting early freezes
                // the current view in the reader callback, before any further frames.
                if roomOrientation.locked, virtualReaders == false || !vcam.unlocked {
                    st.applyOrientation(roomOrientation, initialPreview: true)
                }
            }
            st.shake.lidMoving = useSensors && camOnLid && lidMoving > 0
            st.shake.follow = useSensors && camOnLid && lidHeld > 0 && st.moves
            let afterCalibration = Self.traceSceneStalls ? CACurrentMediaTime() : 0
            let matteCB = lastMatteBottomUp ? loadedMetalMatte?.lastCommandBuffer : nil
            st.updateFramedMotion(frame: frame, mask: mask, tag: Int(sampleBuffer.presentationTimeStamp.value), baseHalf: baseLensHalf,
                                  smallBuffer: lastSmallBuffer, matteBuffer: lastMatteBuffer, flipped: lastMatteBottomUp,
                                  matteCommandBuffer: matteCB)
            if MetalRoomOutput.requested, !metalFailed {
                let cameraSize = nativeCamera.map { CGSize(width:CVPixelBufferGetWidth($0), height:CVPixelBufferGetHeight($0)) } ?? frame.extent.size
                if metalOutput?.cameraSize != cameraSize {
                    let sharedMatte = MetalMatteHistory.requested ? metalMatte : nil
                    metalOutput = MetalRoomOutput(width:Int(W), height:Int(H), cameraSize:cameraSize, queue:sharedMatte?.queue, library:sharedMatte?.library,
                                                  cameraInput:sharedMatte?.cameraInput)
                    metalFailed = metalOutput == nil
                    if metalFailed {
                        usage.recordError(code: "metal_room_failed", detail: "cameraSize=\(Int(cameraSize.width))x\(Int(cameraSize.height))", camera: selectedCamera?.localizedName)
                    }
                }
            }
            st.sparseOutputAvailable = MetalRoomOutput.requested && !metalFailed && metalOutput != nil
            frameMeter?.finish("matte and measurements",since:startFrame)
            let startRoom=frameMeter?.threadSystemTime()
            updateNotice(exposure, face: st.faceLum, at: pts)
            let directStageMatte = (selection == nil && presenter.handSupport == nil && !st.fine) ? lastMatteBuffer : nil
            let beforeRoom = Self.traceSceneStalls ? CACurrentMediaTime() : 0
            let comp = st.compose(frame: frame, mask: mask, people: cameraPeople, exposure: pb, nativeCamera: nativeCamera, handSupport:presenter.handSupport, rejected:rejected, hasOwnership:selection?.ownership != nil, directMatte: directStageMatte, directMatteFlipped: !lastMatteBottomUp)
            frameMeter?.finish("room graph",since:startRoom)
            onReplayOptics?(st, pts)
            let beforePresent = Self.traceSceneStalls ? CACurrentMediaTime() : 0
            present(comp, like: sampleBuffer, composited: true)
            if Self.traceSceneStalls {
                let afterPresent = CACurrentMediaTime()
                let depth = (afterDepthAndBackground - beforeDepthAndBackground) * 1000
                let calibration = (afterCalibration - beforeCalibration) * 1000
                let motionAndSetup = (beforeRoom - afterCalibration) * 1000
                let room = (beforePresent - beforeRoom) * 1000
                let output = (afterPresent - beforePresent) * 1000
                if max(depth, calibration, motionAndSetup, room, output) >= 25 {
                    logLine(String(format: "scene stall: pts %.6f, depth/background %.2f, calibration %.2f, motion/setup %.2f, room %.2f, output %.2f ms",
                                   pts, depth, calibration, motionAndSetup, room, output))
                }
            }
            st.measureBandwidth(camera: nativeCamera.map { CIImage(cvPixelBuffer: $0) } ?? frame,
                                people: cameraPeople, time: pts, renderQueue: queue, calibrating: calibrating)
            st.submitEdgeHistory(meter:frameMeter)
            if st.tapOn { onTaps?(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), st.taps) }
            let t = CACurrentMediaTime()
            if t - lastFps > 1 {
                fps = Double(fpsCount) / (t - lastFps); fpsCount = 0; lastFps = t
                let faceExposure: String
                if st.sx.driven {
                    let cheeks = st.roomMatch.face.map { String(format: "%.2f", $0.luminance) } ?? "sin lectura"
                    faceExposure = " · mejillas " + cheeks + String(format: " · exposición set x%.2f", st.cameraGain)
                } else {
                    let face = st.faceLum.map { String(format: "%.2f", $0) } ?? "sin lectura"
                    faceExposure = " · cara " + face + String(format: " → exposición set x%.2f", st.cameraGain)
                }
                let s = String(format: "SET 3D · %.0f fps · ", fps) + (0..<4).map { String(format: "%d %@ %.1f", $0 + 1, Stage.keys[$0], st.w[$0]) }.joined(separator: " · ")
                    + String(format: " · tamaño %.0f%% · reiluminar %@", st.size * 100, st.relight > 0 ? "sí" : "no") + String(format: " · luz real %+.2f · luz set %+.2f", st.realX, st.setX) + (tip.map { String(format: " · dedo %.2f,%.2f", $0.x, $0.y) } ?? "") + st.clockText + st.extraText
                    + st.roomText + " · fondo fijo \(st.heldFrames)/\(st.heldFrames + st.liveFrames)"
                    + (sensors.lux.map { String(format: " · cuarto %.0f lx", $0) } ?? "") + (sensors.kelvin.map { String(format: " %.0f K", $0) } ?? "") + String(format: " · recorte fino %.0f ms", segMs) + " (" + matteLabel + ")" + (presenter.crossingMilliseconds > 0 ? String(format: " · cruce %.0f ms", presenter.crossingMilliseconds) : "") + String(format: " · desenfoque %.2f px · rebote %+.2f %+.2f", st.effectiveLensSoftness, st.bounce[0], st.bounce[2]) + (st.sx.on ? String(format: " · blanco cámara set %.0f K", 1e6/st.sx.camNow) : String(format: " · blanco set %.2f %.2f %.2f", st.wb[0], st.wb[1], st.wb[2])) + faceExposure + " · cámara virtual: " + vcam.state
                    + (st.look3D ? String(format: " · LUZ 3D: normales MoGe-2 %@ %.0f ms, cada %d cuadros, luces de %@", moge.state, moge.ms, mogeEvery, st.lights3Source)
                       : (st.needsDepthShape ? (st.relief != nil ? String(format: " · forma %.0f ms", liveDepth?.ms ?? 0) : " · forma (sin modelo)") : " · forma no"))
                    + (st.measured ? " · LUZ MEDIDA: " + st.probe.text : "")
                st.heldFrames = 0; st.liveFrames = 0
                DispatchQueue.main.async { [weak self] in self?.hud?.stringValue = s }
                logLine(s)
            }
            if (benchPictures || mode == "tour"), t - lastSnap > (args.count > 3 ? 2 : 10) {          // proof pictures: rarely, they cost a frame
                lastSnap = t
                let side = comp.cropped(to: frame.extent).transformed(by: CGAffineTransform(translationX: W, y: 0)).composited(over: frame).transformed(by: CGAffineTransform(scaleX: 0.6, y: 0.6))
                let tag = (0..<4).map { st.target[$0] > 0 ? "1" : "0" }.joined()
                // written on another queue: encoding and writing the two files here held the picture for about 100 ms, a visible hitch every 10 seconds.
                // Safe to draw later: every buffer these pictures read is its own (camera frame, pooled matte and depth, held room).
                snapQueue.async {
                    try? ciContext.writePNGRepresentation(of: frame, to: URL(fileURLWithPath: outDir).appendingPathComponent("ref-frame.png"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
                    try? ciContext.writeJPEGRepresentation(of: side, to: URL(fileURLWithPath: outDir).appendingPathComponent("stage-\(tag).jpg"), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
                }
                if args.count > 3, args[3] == "tour", frameCount > 60 {          // proof mode: walk through light setups
                    let setups: [[CGFloat]] = [[1, 0.7, 0.9, 1], [0.1, 0.25, 0.9, 0.25], [1.2, 0, 0, 0.5], [0, 0.9, 0, 0.3]]
                    toured += 1; let u = setups[toured % setups.count]
                    st.manual(u); lampTarget = u[2] > 0 ? 1 : 0
                }
            }
            return
        }
        let plate = plates[plateIndex % plates.count]
        let realFrame = frame, realMask = mask
        theta = 0
        if use3D, orbit, splats[plate.name] != nil, let ld = liveDepth {
            ld.update(pb: pb, mask: mattePool.keep(mask, CGRect(x: 0, y: 0, width: W, height: H), nil) ?? mask) { r, _ in self.queue.async { self.relief = r } }
            if let r = relief {
                theta = orbitDeg * .pi / 180 * CGFloat(sin(2 * Double.pi * CACurrentMediaTime() / 10))
                let k = theta * (W / 2) / tan(Scene3D.hfov * .pi / 360) * reliefGain       // pixels of shift per unit of relief
                frame = warp(frame, r, k).cropped(to: realFrame.extent); mask = warp(mask, r, k).cropped(to: realFrame.extent)
            }
        }
        var bg = plate.images[lens]
        lampK += (lampTarget - lampK) * 0.12
        if let off = plate.off {
            bg = off[lens].applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": bg, "inputTime": lampK]).cropped(to: frame.extent)
        }
        if use3D, let sp = splats[plate.name] {
            // The splat world: draw it again when the camera moved, and a few times per second anyway
            // (its depth sort finishes in the background).
            let th = (theta * 2000).rounded() / 2000
            let key = "\(plate.name) \(cam.x) \(cam.y) \(camZ) \(yaw) \(pitch) \(th) \(frameCount / 8)"
            if key != bg3DKey && !rendering {
                rendering = true
                let c = SIMD3<Float>(Float(cam.x + personDist * sin(th)), Float(cam.y), Float(camZ - personDist * (1 - cos(th)))), yw = Float(yaw + th), pt = Float(pitch)
                renderQueue.async {
                    let t0 = CACurrentMediaTime()
                    let im = sp.render(cam: c, yaw: yw, pitch: pt)
                    let ms = (CACurrentMediaTime() - t0) * 1000
                    self.queue.async { if let im = im { self.bg3D = im }; self.bg3DKey = key; self.rendering = false; self.renderMs = ms }
                }
            }
            if let b = bg3D, bg3DKey.hasPrefix(plate.name + " ") {
                bg = b.clampedToExtent().applyingGaussianBlur(sigma: 1.2).cropped(to: frame.extent)
            }
        } else if use3D, let sc = scenes[plate.name] {
            // Render the 3D set only when something changed (lamp, camera, aperture), off the frame queue.
            let k = (lampK * 40).rounded() / 40
            let key = "\(plate.name) \(k) \(cam.x) \(cam.y) \(fStop)"
            if key != bg3DKey && !rendering {
                rendering = true
                let c = cam, f = fStop
                renderQueue.async {
                    let t0 = CACurrentMediaTime()
                    let im = sc.render(lamp: k, cam: c, fStop: f)
                    let ms = (CACurrentMediaTime() - t0) * 1000
                    self.queue.async { self.bg3D = im; self.bg3DKey = key; self.rendering = false; self.renderMs = ms }
                }
            }
            if let b = bg3D, bg3DKey.hasPrefix(plate.name + " ") {
                bg = b.clampedToExtent().applyingGaussianBlur(sigma: 1.6).cropped(to: frame.extent)   // camera softness, see loadPlate
            }
        }
        var glow = plate.glow
        if adaptive {
            let gm = gainMap(for: plate)
            bg = bg.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: gm])
            glow = glow.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: gm])
            // Sensor grain: a clean plate behind a noisy webcam person reads as fake.
            let amp: CGFloat = 0.02
            let v = CIVector(x: amp, y: 0, z: 0, w: 0)
            let noise = CIFilter.randomGenerator().outputImage!
                .transformed(by: CGAffineTransform(translationX: -CGFloat(frameCount % 97) * 13, y: -CGFloat(frameCount % 89) * 17))
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": v, "inputGVector": v, "inputBVector": v,
                                                              "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                              "inputBiasVector": CIVector(x: -amp / 2, y: -amp / 2, z: -amp / 2, w: 0)])
                .applyingGaussianBlur(sigma: 0.7)
                .cropped(to: frame.extent)
            bg = noise.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: bg])
        }
        // Tighten the matte a little (kills the bright halo), then feather it.
        // Vision's matte is soft even inside the body. Stretch it so the person is fully opaque
        // and the transition is a narrow band: m' = clamp((m - 0.30) / 0.35).
        let k = CIVector(x: 1 / 0.35, y: 0, z: 0, w: 0), bias = CIVector(x: -0.30 / 0.35, y: -0.30 / 0.35, z: -0.30 / 0.35, w: 0)
        let matte = mask.applyingFilter("CIColorMatrix", parameters: ["inputRVector": k, "inputGVector": k, "inputBVector": k, "inputBiasVector": bias])
            .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            .applyingGaussianBlur(sigma: 0.8).cropped(to: frame.extent)
        // Light wrap: the room's light spills onto the edge of the person. edge = 4m(1-m), peaks on the outline.
        let poly = CIVector(x: 0, y: wrap, z: -wrap, w: 0)
        let edge = matte.applyingFilter("CIColorPolynomial", parameters: ["inputRedCoefficients": poly, "inputGreenCoefficients": poly, "inputBlueCoefficients": poly])
        let spill = glow.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: edge])
        var person = wrap == 0 ? frame : spill.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: frame])
        if let near = plate.near {         // the person shades what is close behind them
            let sv = CIVector(x: -0.5, y: 0, z: 0, w: 0)
            let shade = matte.transformed(by: CGAffineTransform(translationX: 16, y: -14)).clampedToExtent().applyingGaussianBlur(sigma: 32).cropped(to: frame.extent)
                .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: near])
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": sv, "inputGVector": sv, "inputBVector": sv, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                              "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 1)])
            bg = bg.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: shade]).cropped(to: frame.extent)
        }
        if let light = plate.light {       // the set's lamps also light the person, more on the lamp's side
            let g = lampK * 4
            let m = light.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: g, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: g, w: 0), "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0)])
            person = person.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]).cropped(to: frame.extent)
        }
        let blend = CIFilter.blendWithRedMask(); blend.inputImage = person; blend.backgroundImage = bg; blend.maskImage = matte
        let composite = blend.outputImage!.cropped(to: frame.extent)
        let shown = composite
        present(shown, like: sampleBuffer, composited: true)
        let t = CACurrentMediaTime()
        if t - lastFps > 1 {
            fps = Double(fpsCount) / (t - lastFps); fpsCount = 0; lastFps = t
            let w = wall ?? [0, 0, 0]
            let s = String(format: "%@ · \(lensNames[lens]) · %@ · %.0f fps · pared %.2f %.2f %.2f · celdas %d · persona %.0f%%",
                           plate.name, matched ? (adaptive ? "MATCHED" : "SIN AJUSTE") : "ORIGINAL", fps, w[0], w[1], w[2], wallCells, people * 100)
                + (plate.hot.map { String(format: " · luz en %.2f,%.2f %@", $0.x, $0.y, self.lampTarget > 0.5 ? "ON" : "OFF") } ?? "")
                + (use3D && splats[plate.name] != nil ? String(format: " · SPLAT cam %.2f,%.2f,%.2f giro %.0f° · %.0f ms", cam.x, cam.y, camZ, yaw * 180 / .pi, renderMs) : "")
                + (use3D && orbit && relief != nil ? String(format: " · órbita %+.1f° de ±%.0f · prof %.0f ms", theta * 180 / .pi, orbitDeg, liveDepth?.ms ?? 0) : "")
                + (use3D && splats[plate.name] == nil && scenes[plate.name] != nil ? String(format: " · 3D f/%.1f cam %.2f,%.2f · %.0f ms", fStop, cam.x, cam.y, renderMs) : "")
                + (tip.map { String(format: " · dedo %.2f,%.2f", $0.x, $0.y) } ?? "")
            DispatchQueue.main.async { [weak self] in self?.hud?.stringValue = s }
            logLine(s)
        }
        if t - lastSnap > 2 {       // side-by-side proof on disk: real | composite
            lastSnap = t
            // Camera reference for generating sets: the real frame with every person painted out.
            // It carries the true camera height, tilt, lens and exposure, and no face leaves the machine.
            let kk = CIVector(x: 12, y: 0, z: 0, w: 0), bb = CIVector(x: -0.24, y: -0.24, z: -0.24, w: 0)
            let hole = realMask.applyingGaussianBlur(sigma: 14).applyingFilter("CIColorMatrix", parameters: ["inputRVector": kk, "inputGVector": kk, "inputBVector": kk, "inputBiasVector": bb])
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)]).cropped(to: frame.extent)
            // Fill the hole with the measured wall (colour + light falloff), not a silhouette:
            // an image model reads a grey person shape as 'draw a person here'.
            let grey = gainMap(for: Plate(name: "", images: [], glow: realFrame, wall: [1, 1, 1]), absolute: true)
            let empty = grey.applyingFilter("CIBlendWithRedMask", parameters: [kCIInputBackgroundImageKey: realFrame, kCIInputMaskImageKey: hole])
            try? ciContext.writePNGRepresentation(of: empty, to: URL(fileURLWithPath: outDir).appendingPathComponent("ref-empty.png"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
            try? ciContext.writePNGRepresentation(of: hole, to: URL(fileURLWithPath: outDir).appendingPathComponent("ref-mask.png"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
            try? ciContext.writePNGRepresentation(of: realFrame, to: URL(fileURLWithPath: outDir).appendingPathComponent("ref-frame.png"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
            let side = composite.transformed(by: CGAffineTransform(translationX: W, y: 0)).composited(over: realFrame)
            let small = side.transformed(by: CGAffineTransform(scaleX: 0.6, y: 0.6))
            // Tour mode (4th argument "tour"): save one proof per set, so every set is checked live.
            if args.count > 3, args[3] == "tour", frameCount > 90, toured < plates.count * 2 {
                try? ciContext.writeJPEGRepresentation(of: small, to: URL(fileURLWithPath: outDir).appendingPathComponent("tour-\(plate.name)-\(lampTarget > 0.5 ? "on" : "off")-\(Int((theta * 180 / .pi).rounded())).jpg"),
                                                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
                toured += 1; plateIndex = (toured / 2) % plates.count; lampTarget = toured % 2 == 0 ? 1 : 0
            }
            if args.count > 3, args[3] == "orbit", frameCount > 90 {
                try? ciContext.writeJPEGRepresentation(of: small, to: URL(fileURLWithPath: outDir).appendingPathComponent("orbit-\(plate.name)-\(Int((theta * 180 / .pi).rounded())).jpg"),
                                                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var keysTitle = "AI Background · L lámpara · espacio fondo real · V cámara · U luz medida · N luz 3D (prueba) · C calibrar · M mapa"
    private var sayN = 0
    /// A short answer to a key, in the window's title bar (nothing is drawn over the picture).
    func say(_ t: String) {
        if productUI { return }                      // the product window keeps its own title (AppUI.swift)
        sayN += 1; let n = sayN; window.title = "AI Background · " + t
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in if let s = self, s.sayN == n { s.window.title = AppDelegate.keysTitle } }
    }
    let engine = Engine()
    var window: NSWindow!
    var calmFor = 0, mapPinned = false
    /// With a splat room loaded the title always says which room is behind the person, and that G changes it.
    func showRoom(_ splat: Bool) {
        if productUI { return }
        AppDelegate.keysTitle = "AI Background · ROOM: " + (splat ? "splat" : "plates") + " · G cambia el fondo (placas / splat) · L lámpara · espacio fondo real · N luz 3D · C calibrar · M mapa"
        sayN += 1; window.title = AppDelegate.keysTitle
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        if productUI && !UIShot.active {
            if AppInstallLocation.handOffToExistingInstanceIfNeeded() {
                NSApp.terminate(nil)
                return
            }
            if AppInstallLocation.promptAndMoveIfNeeded() {
                return
            }
        }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Live match · 1-9 set · K luz · flechas cámara · M órbita · - = ángulo · I O entrar/salir · , . girar · D 3D/plano · L lente · espacio original · A ajuste · Q salir"
        if !productUI { window.contentAspectRatio = NSSize(width: 16, height: 9) }
        let view = PreviewSurfaceView(frame: window.contentLayoutRect)
        let hud = NSTextField(labelWithString: "iniciando…")
        hud.font = .monospacedSystemFont(ofSize: 11, weight: .medium); hud.textColor = .white
        hud.backgroundColor = NSColor.black.withAlphaComponent(0.55); hud.drawsBackground = true
        hud.frame = NSRect(x: 8, y: 8, width: 944, height: 18); hud.autoresizingMask = [.width]
        view.addSubview(hud)
        let notice = NoticeView(frame: .zero); notice.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(notice)
        NSLayoutConstraint.activate([notice.topAnchor.constraint(equalTo: view.topAnchor, constant: 14), notice.centerXAnchor.constraint(equalTo: view.centerXAnchor), notice.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32)])
        engine.onNotice = { [weak notice] n in notice?.show(n) }
        let map = MapView(frame: NSRect(x: 12, y: 12, width: 210, height: 210)); map.isHidden = true; view.addSubview(map); engine.map = map
        window.contentView = view; window.center(); window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        engine.previewRenderer = view.videoLayer.sampleBufferRenderer; engine.hud = hud
        // Resume an existing installation, but let the user initiate first-time setup.
        let access = AVCaptureDevice.authorizationStatus(for: .video)
        func resumeCallCamera(_ camera: VirtualCam) {
            camera.resume(productUI: productUI)
        }
        if access == .authorized { resumeCallCamera(engine.vcam) }
        // The stored purchase unlocks the call camera now, before any network call, so a bought Mac works offline.
        MainActor.assumeIsolated { AppAccount.bindCallCamera(engine.vcam) { [engine] in engine.queue.async { engine.updateCaptureDemand() } } }

        // An EXR stage supplies the entire background. Develop photographic plates only for a photo scene.
        if access == .authorized && !UIShot.active {
            Engine.prewarmVision(startedAt: appOpenedAt)
        }
        let foundStage = autoreleasepool { () -> Stage? in
            if let explicit = specifiedSet { return Stage(dir: explicit.path) }
            if let room = startupRoom?.directory, let stage = Stage(dir: room.path) { return stage }
            for room in installedRooms where room.id != startupRoom?.id {
                if let directory = room.directory, let stage = Stage(dir: directory.path) { return stage }
            }
            return nil
        }
        let initialDirectory = foundStage?.directory ?? platesDir
        let urls = foundStage == nil ? ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: initialDirectory), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "png" && !$0.lastPathComponent.hasPrefix("_") && !$0.lastPathComponent.hasSuffix(".depth.png") && !$0.lastPathComponent.hasSuffix(".off.png") }.sorted { $0.lastPathComponent < $1.lastPathComponent } : []
        engine.plates = urls.compactMap(loadPlate)
        func cgImage(_ u: URL) -> CGImage? { NSImage(contentsOf: u)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        for u in urls {
            let base = u.deletingPathExtension()
            guard let depth = cgImage(base.appendingPathExtension("depth.png")), let plate = cgImage(u) else { continue }
            engine.scenes[u.lastPathComponent] = Scene3D(plate: plate, off: cgImage(base.appendingPathExtension("off.png")), depth: depth)
        }
        logLine("3D sets: \(engine.scenes.keys.sorted())")
        if let dev = MTLCreateSystemDefaultDevice() {
            for u in urls {
                let ply = u.deletingPathExtension().appendingPathExtension("ply")
                guard FileManager.default.fileExists(atPath: ply.path) else { continue }
                let deg = (try? String(contentsOf: u.deletingPathExtension().appendingPathExtension("fov"), encoding: .utf8)).flatMap { Float($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 38.9
                guard let sc = SplatScene(device: dev, fovy: deg * .pi / 180) else { continue }
                let name = u.lastPathComponent, eng = engine
                Task {
                    do { try await sc.load(ply); eng.queue.async { eng.splats[name] = sc }; logLine("splat loaded: \(name) \(sc.renderer.splatCount) splats") }
                    catch { logLine("splat FAILED \(name): \(error)") }
                }
            }
        }
        if let st = foundStage {
            if splatPath != nil { attachSplatRoom(st); if st.splat != nil { showRoom(st.useSplat) } }
            engine.queue.async {
                self.engine.stage = st
                self.engine.configureCameraGeometry()
                self.engine.configure(ProcessInfo.processInfo.environment)
                st.watchRecipes(in: st.directory, queue: self.engine.queue)
            }
            map.isHidden = false
            hud.isHidden = true                      // the status line is for development: I shows it
            // the calibration map shows itself while the set is being fitted, and leaves a few seconds after
            if !productUI {
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    guard let s = self, let m = s.engine.map else { return }
                    if s.engine.calibrating { s.calmFor = 0; m.isHidden = false } else { s.calmFor += 1; if s.calmFor == 5, !s.mapPinned { m.isHidden = true } }
                }
            }
            window.title = AppDelegate.keysTitle
        }
        if let ref = CIImage(contentsOf: URL(fileURLWithPath: initialDirectory).appendingPathComponent("_ref.png")) {
            engine.setReference(ref)
        }

        // Keys go by their place on the keyboard, not by the letter typed: holding a vowel opens the macOS accent picker,
        // which swallowed the next presses (I "failed" sometimes). Repeats while a key is held do not count.
        UserDefaults.standard.set(false, forKey: "ApplePressAndHoldEnabled")
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self else { return e }
            let code = e.keyCode
            if productUI {
                guard e.window === self.window, self.window.attachedSheet == nil,
                      e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      !(e.window?.firstResponder is NSTextView), let model = uiModel else { return e }
                switch code {
                case 123, 124:
                    if !e.isARepeat { model.stepRoom(code == 123 ? -1 : 1) }
                case 36, 76:
                    guard model.ui.focusedRoom != nil else { return e }
                    model.applyFocusedRoom()
                case 53: return model.escapeKey() ? nil : e
                case 15 where model.recordClip != nil:
                    if !e.isARepeat { model.recordClip?() }
                default: return e
                }
                return nil
            }
            if code == 15, !e.modifierFlags.contains(.command) { if !e.isARepeat { toggleClipRecording(self) }; return nil }      // R: record a test clip, or stop it (Clips.swift)
            if self.engine.stage != nil, !e.modifierFlags.contains(.command) {
                if e.isARepeat { return nil }
                let ch = [37: "l", 40: "k", 49: " ", 11: "b", 46: "m", 34: "i", 14: "e", 8: "c", 12: "q", 45: "n", 5: "g", 32: "u", 9: "v"][Int(code)] ?? ""
                if ch == "n" { self.engine.queue.async { self.engine.setLook3D(!(self.engine.stage?.look3D ?? false)) { t in DispatchQueue.main.async { self.say(t) }; logLine(t) } } }
                if ch == "v" { self.engine.queue.async { self.engine.nextCamera { t in DispatchQueue.main.async { self.say(t) } } } }
                if ch == "u" { self.engine.queue.async { self.engine.setMeasured(!(self.engine.stage?.measured ?? false)) { t in DispatchQueue.main.async { self.say(t) }; logLine(t) } } }
                if ch == "g" { self.engine.queue.async { guard let st = self.engine.stage, st.splat != nil else { return }      // G: the room from the plates, or from the splat
                    st.setRoom(splat: !st.useSplat); let on = st.useSplat; DispatchQueue.main.async { self.showRoom(on) } } }
                if ch == "q" { NSApp.terminate(nil); return nil }
                if ch == "m" { self.mapPinned.toggle(); self.engine.map?.isHidden = !self.mapPinned }
                if ch == "i" { self.engine.hud?.isHidden.toggle() }
                if ch == "c" { self.engine.queue.async { self.engine.stage?.roomMatch = RoomMatch(); self.engine.stage?.refitLens(); self.engine.calN = 0; self.engine.calibrating = true }; self.say("calibrando de nuevo…") }
                if ch == "k" || ch == "l" || ch == " " || ch == "b" { self.engine.queue.async {
                    if ch == "k" || ch == "l" { self.engine.lampTarget = self.engine.lampTarget > 0.5 ? 0 : 1 } else { self.engine.matched.toggle() } } }
                return nil
            }
            guard let ch = e.charactersIgnoringModifiers?.lowercased() else { return e }
            self.engine.queue.async {
                if let st = self.engine.stage {
                    // nothing here changes how real it looks: size, position, relighting and the camera match calibrate themselves
                    if ch == "k" || ch == "l" { self.engine.lampTarget = self.engine.lampTarget > 0.5 ? 0 : 1 }      // L: the lamp
                    if ch == " " || ch == "b" { self.engine.matched.toggle() }                                         // space: the set, or the real room
                    if ch == "m" { DispatchQueue.main.async { self.mapPinned.toggle(); self.engine.map?.isHidden = !self.mapPinned } }      // M: the calibration map
                    if ch == "i" { DispatchQueue.main.async { self.engine.hud?.isHidden.toggle() } }
                    return
                }
                // 3D camera: arrows move it, [ ] open and close the aperture, 0 resets, D compares with the flat set
                if code == 123 { self.engine.cam.x -= 0.02 }; if code == 124 { self.engine.cam.x += 0.02 }
                if code == 125 { self.engine.cam.y -= 0.02 }; if code == 126 { self.engine.cam.y += 0.02 }
                if ch == "[" { self.engine.fStop = max(self.engine.fStop / 1.3, 0.7) }; if ch == "]" { self.engine.fStop = min(self.engine.fStop * 1.3, 22) }
                if ch == "i" { self.engine.camZ -= 0.03 }; if ch == "o" { self.engine.camZ += 0.03 }      // into / out of the world
                if ch == "," { self.engine.yaw -= 0.01 }; if ch == "." { self.engine.yaw += 0.01 }        // turn the camera
                if ch == "0" { self.engine.cam = .zero; self.engine.fStop = 2.0; self.engine.camZ = 0; self.engine.yaw = 0; self.engine.pitch = 0 }
                if ch == "d" { self.engine.use3D.toggle() }
                if ch == "m" { self.engine.orbit.toggle() }                                               // camera orbit on / off
                if ch == "-" { self.engine.orbitDeg = max(self.engine.orbitDeg - 1, 0) }; if ch == "=" { self.engine.orbitDeg = min(self.engine.orbitDeg + 1, 12) }
                if let n = Int(ch), n >= 1, code < 123 || code > 126 { self.engine.plateIndex = n - 1 }
                if ch == " " { self.engine.matched.toggle() }
                if ch == "a" { self.engine.adaptive.toggle() }
                if ch == "k" { self.engine.lampTarget = self.engine.lampTarget > 0.5 ? 0 : 1 }
                if ch == "w" { self.engine.wrap = self.engine.wrap == 0 ? 0.35 : 0 }
                if ch == "l" { self.engine.lens = (self.engine.lens + 1) % 3 }
            }
            if ch == "q" { NSApp.terminate(nil) }
            return nil
        }
        if productUI { installProductUI(self, directory: initialDirectory, picture: view, bench: [hud, notice, map]) }      // the real window (AppUI.swift); BENCH=1 keeps the bench
        if startCapture(self) { return }             // SHOT=<png>: a generated person in, one picture of the window out; the camera is never opened
        CrashDiagnostics.shared.start()
        let firstOpen = usage.recordOpened()
        let startCamera = { [weak self, weak model = uiModel] in
            guard let self else { return }
            let wantsViewerTip = model?.firstRunTip == .waitingForPreview
            AVCaptureDevice.requestAccess(for: .video) { ok in
                let authorizedAt = CACurrentMediaTime()
                if access == .notDetermined {
                    usage.record("camera_permission", ["result": ok ? "allowed" : "denied"])
                    if ok { DispatchQueue.main.async { resumeCallCamera(self.engine.vcam) } }
                }
                let previewFirstOpen = ok && usage.isOn ? firstOpen : nil
                DispatchQueue.main.async { self.engine.onControlsChange?() }
                guard ok else { logLine("ERROR camera permission denied"); return }
                self.engine.queue.async {
                    if (wantsViewerTip || previewFirstOpen != nil), let renderer = self.engine.previewRenderer {
                        self.engine.playout.watchFirstComposite(renderer: renderer) { [weak model, weak view = view] displayedAt in
                            guard let view, view.window?.occlusionState.contains(.visible) == true,
                                  !view.isHiddenOrHasHiddenAncestor else { return false }
                            if wantsViewerTip { model?.firstRunTip.displayedPreview() }
                            if let firstOpen = previewFirstOpen {
                                usage.recordPreviewReady(elapsed: displayedAt - appOpenedAt,
                                                         cameraElapsed: displayedAt - authorizedAt, first: firstOpen)
                            }
                            return true
                        }
                    }
                    self.engine.start()
                    self.engine.watchCameras { t in DispatchQueue.main.async { self.say(t) } }
                    DispatchQueue.main.async { self.engine.onControlsChange?() }
                }
            }
        }
        if productUI && access == .notDetermined {
            uiModel?.requestCamera = startCamera
        } else if !productUI || access == .authorized {
            startCamera()
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        engine.foregroundRescue.logTelemetrySummary()
        uiModel?.cancelRoomCreation()
        CrashDiagnostics.shared.markCleanExit()
    }
    /// The product app stays alive when its window closes (the menu bar extra and the Dock icon bring it back), as in the approved mock.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { !productUI }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { window?.makeKeyAndOrderFront(nil) }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
}

if args.count > 3, args[3] == "cameras" { runCameraList() }      // which cameras the app can read (Cameras.swift)
if args.count > 3, args[3] == "lighttest" { runLightTest() }      // test bench for the measured light (LightMap.swift)
if args.count > 3, args[3] == "roomtest" { runRoomTest() }      // test bench for the two room sources (SplatRoom.swift)
if args.count > 4, args[3] == "stagetest" { runStageTest() }      // test bench for the light mix alone, same numbers every run (Synth.swift)
if args.count > 4, args[3] == "photometry-check" {
    do { try runPhotometryCheck();exit(0) } catch { fputs("Photometry check failed: \(error)\n",stderr);exit(2) }
}
if args.count > 4, args[3] == "clip" { runClip() }      // replay a recorded clip through the engine, no camera: LiveSplat <set> <out> clip <clip.mov> (Clips.swift)
if args.count > 4, args[3] == "synth" { runSynth() }     // test bench, no window and no camera: LiveSplat <set> <out> synth <frame.jpg> [frames] [dumpFrom] [dumpCount]
if let mode, benchModes.contains(mode) { exit(2) }
if UIShot.active { UIShot.run() }      // UI_SHOT=<png>: off-screen picture of the interface, no engine, no camera (ShellShot.swift)
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
let cameraMenu = CameraMenu(engine: delegate.engine) { t in DispatchQueue.main.async { delegate.say(t) } }
if !productUI {                // the product window installs its own menus (ShellMenus.swift); the bench keeps these
    cameraMenu.install()
    installClipMenu(delegate)      // menu "Test Clips": record the raw camera for tests (Clips.swift)
}
app.run()
