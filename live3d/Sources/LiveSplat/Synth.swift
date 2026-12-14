// Test bench, no window and no camera. It takes one real frame, cuts the person out, empties the room behind them, and then moves
// the person fast over that room. Those made-up frames go into the engine 30 times a second through the same two queues the camera
// uses. Every frame is timed, memory is read now and then, and a run of finished frames is kept to look at.
//
//   LiveSplat <set> <out> synth <frame.jpg> [frames=600] [dumpFrom=-1] [dumpCount=0]
//   SYNTH_SWITCH_ROOM=/path/to/another/set   alternate between the two sets every 150 frames
//   SYNTH_TAG=name   prefix of the files written        SYNTH_AMP=220   how far the head swings, in pixels (peak speed = AMP * 0.314 px/frame)
//   SYNTH_BLUR=1     motion blur on the person, as a real shutter gives
//   SYNTH_LEAN=1     the head swings while the bottom of the body stays (a lean, not a slide): the outline changes shape
//   SYNTH_STEPS="0:CAM_CURVE=0,CAM_BLOOM=0;200:CAM_CURVE=1,CAM_KNEE=0.7"   the camera switches (Stage.switches; ALL = the seven) and numbers (Stage.setNumber) set at these frames: several before/after in one run
//   Camera shake (Shake.swift). Any of these makes every frame on the fly, the whole camera picture moved as a real camera turn moves it:
//   SYNTH_SHAKE=4    typing shake, about this many px (frame), on in 150-frame blocks and off in the next  ·  SYNTH_WALKER=1  a textured band
//   walks behind the person (a real background that moves)  ·  SYNTH_PSCALE=2.6  the person this much bigger (fills the frame)  ·  SYNTH_LID=1.5
//   the camera tilts up this many degrees 150 frames after the still part, and the bench turns the set as the lid sensor would. Writes <tag>-shake.json.
//   SYNTH_EVERY=100  of the kept range, only the first three frames of every 100 are kept (the person is in the same place in each: the loop is 100 frames)
import AppKit
import AVFoundation
import Vision
import CoreImage

func footprintMB(resident: Bool = false) -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return kr == KERN_SUCCESS ? Double(resident ? info.resident_size : info.phys_footprint) / 1_048_576 : 0
}

func runSynth() -> Never {
    let env = ProcessInfo.processInfo.environment
    func arg(_ i: Int, _ d: Int) -> Int { args.count > i ? Int(args[i]) ?? d : d }
    let total = arg(5, 600), dumpFrom = arg(6, -1), dumpCount = arg(7, 0)
    let tag = env["SYNTH_TAG"] ?? "run", amp = CGFloat(Double(env["SYNTH_AMP"] ?? "") ?? 220), blur = env["SYNTH_BLUR"] != nil, lean = env["SYNTH_LEAN"] != nil
    // "frame:NAME=0,NAME=1;frame:..." -> what to switch at which frame
    var steps: [Int: [(String, Double)]] = [:]
    for part in (env["SYNTH_STEPS"] ?? "").split(separator: ";") {
        let fv = part.split(separator: ":", maxSplits: 1); guard fv.count == 2, let f = Int(fv[0].trimmingCharacters(in: .whitespaces)) else { continue }
        for sw in fv[1].split(separator: ",") {
            let kv = sw.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }; guard kv.count == 2 else { continue }
            for n in (kv[0] == "ALL" ? Array(Stage.switches.prefix(7)) : [kv[0]]) { steps[f, default: []].append((n, Double(kv[1]) ?? 0)) }
        }
    }
    let every = Int(env["SYNTH_EVERY"] ?? "") ?? 0
    let keepList = Set((env["SYNTH_KEEP"] ?? "").split(separator: ",").compactMap { Int($0) })      // SYNTH_KEEP=149,299: exactly these frames are kept
    func kept(_ i: Int) -> Bool { if !keepList.isEmpty { return keepList.contains(i) }; return i >= dumpFrom && i < dumpFrom + dumpCount && (every <= 0 || (i - dumpFrom) % every < 3) }
    let still = 120, period = 100                       // frames the person holds still first (calibration), then a loop of 100 moving frames
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let ext = CGRect(x: 0, y: 0, width: W, height: H), srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let src0 = CIImage(contentsOf: URL(fileURLWithPath: args[4])) else { print("synth: cannot read \(args[4])"); exit(2) }
    let src = src0.transformed(by: CGAffineTransform(scaleX: W / src0.extent.width, y: H / src0.extent.height))
    func newBuf() -> CVPixelBuffer {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(W), Int(H), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
        CVBufferSetAttachment(b!, kCVImageBufferCGColorSpaceKey, srgb, .shouldPropagate)
        return b!
    }
    func render(_ im: CIImage) -> CVPixelBuffer { let b = newBuf(); ciContext.render(im, to: b, bounds: ext, colorSpace: srgb); return b }
    let base = render(src)

    // the person and the face in the frame
    let seg = VNGeneratePersonSegmentationRequest(); seg.qualityLevel = .accurate; seg.outputPixelFormat = kCVPixelFormatType_OneComponent8
    let faces = VNDetectFaceRectanglesRequest()
    try? VNImageRequestHandler(cvPixelBuffer: base, options: [:]).perform([seg, faces])
    guard let mpb = seg.results?.first?.pixelBuffer else { print("synth: no person in the frame"); exit(2) }
    let m0 = CIImage(cvPixelBuffer: mpb)
    let m = m0.transformed(by: CGAffineTransform(scaleX: W / m0.extent.width, y: H / m0.extent.height))
    let fb = faces.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width })?.boundingBox ?? CGRect(x: 0.47, y: 0.25, width: 0.12, height: 0.3)
    let c = CGPoint(x: fb.midX * W, y: fb.midY * H)
    let clear = CIImage(color: .clear).cropped(to: ext)
    let person = src.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: m]).cropped(to: ext)
    // the room with the person taken out: what is left, spread into the hole
    let hole = m.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 14]).applyingFilter("CIColorInvert").cropped(to: ext)
    let left = src.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: hole]).cropped(to: ext)
    let unp = CIColorKernel(source: "kernel vec4 unp(__sample p) { return vec4(p.rgb / max(p.a, 0.0005), 1.0); }")!
    let fill = unp.apply(extent: ext, arguments: [left.clampedToExtent().applyingGaussianBlur(sigma: 150).cropped(to: ext)])!
    // SYNTH_ROOM=0.9: an even grey room instead. Two runs (white, black) differ in the finished picture only where the old room leaks through.
    let grey = Double(env["SYNTH_ROOM"] ?? "").map { CIImage(color: CIColor(red: $0, green: $0, blue: $0, colorSpace: srgb)!).cropped(to: ext) }
    let room = CIImage(cvPixelBuffer: render(grey ?? left.composited(over: fill)), options: [.colorSpace: srgb])
    let personHeld = CIImage(cvPixelBuffer: {            // premultiplied person, kept as pixels
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(W), Int(H), kCVPixelFormatType_64RGBAHalf, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
        ciContext.render(person, to: b!, bounds: ext, colorSpace: linearSpace); return b!
    }(), options: [.colorSpace: linearSpace]).clampedToExtent()

    func offset(_ k: Int) -> (d: CGPoint, s: CGFloat) {
        let t = Double(k) / 30
        if lean { return (CGPoint(x: amp * CGFloat(sin(2 * .pi * 1.5 * t)), y: 0), 1) }
        return (CGPoint(x: amp * CGFloat(sin(2 * .pi * 1.5 * t)), y: amp * 0.14 * CGFloat(sin(2 * .pi * 2.1 * t))), 1 + 0.08 * CGFloat(sin(2 * .pi * 0.9 * t)))
    }
    // ---- camera shake bench (Shake.swift)
    let shakeAmp = CGFloat(Double(env["SYNTH_SHAKE"] ?? "") ?? 0), walker = env["SYNTH_WALKER"] != nil
    let pscale = CGFloat(Double(env["SYNTH_PSCALE"] ?? "") ?? 1), lidDeg = CGFloat(Double(env["SYNTH_LID"] ?? "") ?? 0)
    let dynamic = shakeAmp > 0 || walker || pscale != 1 || lidDeg != 0
    let pFrom = Int(env["SYNTH_PSCALE_FROM"] ?? "") ?? -1          // SYNTH_PSCALE_FROM=300: the person grows only from this many frames after the still part
    // SYNTH_ROLL=1: the camera rolled this many degrees (as the Mac's sensor would say) · SYNTH_TILT=max / min: the set camera at the top / bottom of its range
    // SYNTH_COVER_OFF=k: from this many frames after the still part, the cover fix is off (CAM_COVER=0), to show that the check catches the wedge
    let rollDeg = CGFloat(Double(env["SYNTH_ROLL"] ?? "") ?? 0), tiltMaxOn = env["SYNTH_TILT"] == "max", tiltMinOn = env["SYNTH_TILT"] == "min", coverOff = Int(env["SYNTH_COVER_OFF"] ?? "") ?? -1          // SYNTH_PSCALE_FROM=300: the person grows only from this many frames after the still part
    let pxPerDeg = (W / 2) / CGFloat(tan(CaptureLens.nominalHalf * .pi / 180)) * .pi / 180      // frame px for one degree of camera turn, at the middle
    let lidAt = Int(env["SYNTH_LID_AT"] ?? "") ?? 150          // SYNTH_LID_AT=20: the lid moves this many frames after the still part
    /// The camera's move at frame i, as the shift of the whole picture (frame px, y up).
    func injected(_ i: Int, lid withLid: Bool = true) -> CGPoint {
        guard i >= still else { return .zero }
        let k = i - still; var p = CGPoint.zero
        if shakeAmp > 0, (k / 150) % 2 == 0 {
            let t = Double(k) / 30, tb = fmod(t, 2.0), bump = exp(-tb / 0.12) * sin(2 * .pi * 7 * tb)
            let y = 0.45 * sin(2 * .pi * 4.3 * t) + 0.3 * sin(2 * .pi * 6.1 * t + 1) + 0.25 * sin(2 * .pi * 8.7 * t + 2) + 1.2 * bump
            let x = 0.25 * sin(2 * .pi * 5.2 * t + 0.5) + 0.15 * sin(2 * .pi * 7.9 * t + 1.3) + 0.4 * bump
            let f = CGFloat(min(Double(k % 150) / 10, 1, Double(150 - k % 150) / 10))       // eased in and out over 10 frames
            p = CGPoint(x: shakeAmp * CGFloat(x) * f, y: shakeAmp * CGFloat(y) * f)
        }
        if withLid, lidDeg != 0, k >= lidAt { p.y -= lidDeg * pxPerDeg * CGFloat(min(Double(k - lidAt) / 8, 1)) }     // looks up: the room goes down
        return p
    }
    func personMove(_ k: Int) -> CGAffineTransform {
        let o = offset(k)
        return lean ? CGAffineTransform(a: 1, b: 0, c: o.d.x / c.y, d: 1, tx: 0, ty: 0)
                    : CGAffineTransform(translationX: c.x + o.d.x, y: c.y + o.d.y).scaledBy(x: o.s, y: o.s).translatedBy(x: -c.x, y: -c.y)
    }
    let big = CGAffineTransform(translationX: c.x, y: c.y).scaledBy(x: pscale, y: pscale).translatedBy(x: -c.x, y: -c.y)
    let band = room.cropped(to: CGRect(x: 860, y: 0, width: 220, height: H * 0.85)).applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.6, kCIInputBrightnessKey: -0.1])
    var dynPool: CVPixelBufferPool?
    CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: Int(W), kCVPixelBufferHeightKey: Int(H),
                                       kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &dynPool)
    func dynFrame(_ i: Int) -> CVPixelBuffer {
        var bg = room
        if walker, i >= still { let x = CGFloat((i - still) * 9 % Int(W + 440)) - 220 - 860; bg = band.transformed(by: CGAffineTransform(translationX: x, y: 0)).composited(over: room) }
        let moveP = i < still ? CGAffineTransform.identity : personMove((i - still) % period)
        let im = personHeld.transformed(by: (pFrom < 0 || i >= still + pFrom ? big : .identity).concatenating(moveP)).composited(over: bg).cropped(to: ext)
        let d = injected(i)
        var b: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, dynPool!, &b)
        CVBufferSetAttachment(b!, kCVImageBufferCGColorSpaceKey, srgb, .shouldPropagate)
        ciContext.render(im.clampedToExtent().transformed(by: CGAffineTransform(translationX: d.x, y: d.y)).cropped(to: ext), to: b!, bounds: ext, colorSpace: srgb)
        return b!
    }
    // SYNTH_UNIT=60: the camera-shake measure alone on this many made-up frames (no engine, about a second of GPU): what it says each frame
    if let nu = Int(env["SYNTH_UNIT"] ?? "") {
        let sk = Shake(); sk.debugTiles = env["SYNTH_TILES"] != nil
        for i in still..<(still + nu) {
            let pb = dynFrame(i)
            let req = VNGeneratePersonSegmentationRequest(); req.qualityLevel = .balanced; req.outputPixelFormat = kCVPixelFormatType_OneComponent8
            try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([req])
            guard let mp = req.results?.first?.pixelBuffer else { continue }
            let mi = CIImage(cvPixelBuffer: mp); let mk = mi.transformed(by: CGAffineTransform(scaleX: W / mi.extent.width, y: H / mi.extent.height))
            sk.update(frame: CIImage(cvPixelBuffer: pb), mask: mk, tag: i, half: CGFloat(CaptureLens.nominalHalf))
            let d = injected(i), prevD = injected(i - 1)
            print(String(format: "unit %3d  injected inc %5.2f %5.2f  measured %5.2f %5.2f  %@ support %.2f  %.2f ms", i - still, d.x - prevD.x, d.y - prevD.y, sk.lastRaw.x * 4, sk.lastRaw.y * 4, sk.lastReason, sk.lastSupport, sk.lastMs))
        }
        exit(0)
    }
    var loop: [CVPixelBuffer] = []
    for k in 0..<period {
        let o = offset(k), o1 = offset(k + 1)
        let T = lean ? CGAffineTransform(a: 1, b: 0, c: o.d.x / c.y, d: 1, tx: 0, ty: 0)
                     : CGAffineTransform(translationX: c.x + o.d.x, y: c.y + o.d.y).scaledBy(x: o.s, y: o.s).translatedBy(x: -c.x, y: -c.y)
        var p = personHeld.transformed(by: T)
        if blur {
            let v = CGPoint(x: o1.d.x - o.d.x, y: o1.d.y - o.d.y)
            p = p.applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: hypot(v.x, v.y) * 0.3, kCIInputAngleKey: atan2(v.y, v.x)])
        }
        loop.append(render(p.composited(over: room).cropped(to: ext)))
    }
    try? ciContext.writeJPEGRepresentation(of: CIImage(cvPixelBuffer: loop[5]), to: URL(fileURLWithPath: outDir).appendingPathComponent("\(tag)-input-sample.jpg"), colorSpace: srgb, options: [:])

    let engine = Engine()
    func startRoom() {
        guard let st = Stage(dir: platesDir) else { print("synth: \(platesDir) is not a set"); exit(2) }
        engine.stage = st; st.tapOn = dumpCount > 0 && keepList.isEmpty
        if dynamic { st.shake.trace = [:]; st.shake.coverCheck = true }
        attachSplatRoom(st)
    }
    autoreleasepool { startRoom() }
    func atStage(_ work: @escaping (Stage) -> Void) {
        engine.queue.async { if let stage = engine.stage { work(stage) } }
    }
    let alternateRoom = env["SYNTH_SWITCH_ROOM"].map { URL(fileURLWithPath: $0).standardizedFileURL }
    let initialRoom = URL(fileURLWithPath: platesDir).standardizedFileURL
    let switches = DispatchGroup()
    struct RoomSwitchSample {
        let frame: Int, room: String, loaded: Bool
        let start, end, residentBefore, residentAfter: Double
    }
    var switchResults: [RoomSwitchSample] = []
    var coverFailed = false
    var e2 = env; e2["MOGE_WAIT"] = "1"          // here the model is loaded before the first frame, so every run is the same
    engine.configure(e2)

    let lock = NSLock()
    var segs: [Double] = [], procs: [Double] = [], totals: [Double] = []
    var outs: [Int: CVPixelBuffer] = [:], taps: [Int: [String: CVPixelBuffer]] = [:]
    engine.onTiming = { a, b, t in lock.lock(); segs.append(a); procs.append(b); totals.append(t); lock.unlock() }
    engine.onTaps = { pts, ims in
        let i = Int(pts.value); guard kept(i) else { return }
        var d: [String: CVPixelBuffer] = [:]
        for (k, im) in ims { d[k] = render(im.cropped(to: ext)) }
        lock.lock(); taps[i] = d; lock.unlock()
    }

    // like the camera with late frames thrown away: one frame may wait while the last one is being cut out; a newer one replaces it
    var camBusy = false, camDrops = 0, slot: CMSampleBuffer?, shownAt: [Double] = [], shownIdx: [Int] = []
    engine.onPresent = { pb, pts in
        let i = Int(pts.value); lock.lock(); shownAt.append(CACurrentMediaTime()); shownIdx.append(i)
        if kept(i) { outs[i] = pb }; lock.unlock()
    }
    clipBenchRecord(engine)                    // CLIP_REC=<path>: these frames are also recorded as a test clip, as key R does in the app (Clips.swift)
    DispatchQueue(label: "feeder").async {
        let start = CACurrentMediaTime() + 0.5
        var mem: [[Double]] = []
        for i in 0..<total {
            let due = start + Double(i) / 30, now = CACurrentMediaTime()
            if due > now { Thread.sleep(forTimeInterval: due - now) }
            if i % 150 == 0 {
                mem.append([Double(i), footprintMB()])
                if i > 0, let alternateRoom {
                    let directory = (i / 150).isMultiple(of: 2) ? initialRoom : alternateRoom
                    let start = CACurrentMediaTime(), resident = footprintMB(resident: true)
                    switches.enter()
                    engine.switchRoom(to: directory) { ok in
                        let end = CACurrentMediaTime()
                        lock.withLock {
                            switchResults.append(RoomSwitchSample(frame: i, room: directory.lastPathComponent, loaded: ok,
                                                                  start: start, end: end, residentBefore: resident, residentAfter: footprintMB(resident: true)))
                        }
                        switches.leave()
                    }
                }
            }
            let pb = dynamic ? dynFrame(i) : (i < still ? base : loop[(i - still) % period])
            if i == still, rollDeg != 0 || tiltMaxOn || tiltMinOn { atStage { st in if rollDeg != 0 { st.roll = rollDeg }; if tiltMaxOn { st.tilt = st.tiltRange.upperBound }; if tiltMinOn { st.tilt = st.tiltRange.lowerBound }; logLine("synth: roll \(st.roll), set camera \(st.tilt)") } }
            if coverOff >= 0, i == still + coverOff { atStage { st in st.shake.cover = false; logLine("synth: cover fix off") } }
            if lidDeg != 0, i == still + lidAt { atStage { st in st.shake.benchLid = true; st.tilt = min(max(st.tilt + lidDeg, st.tiltRange.lowerBound), st.tiltRange.upperBound); logLine("synth: lid +\(lidDeg) degrees") } }
            if lidDeg != 0, i == still + lidAt + 40 { atStage { st in st.shake.benchLid = false } }
            if let sw = steps[i] { atStage { st in for (n, v) in sw { if !st.setNumber(n, CGFloat(v)), !st.setSwitch(n, v != 0) { print("synth: no switch called \(n)") } }; logLine("synth frame \(i): " + sw.map { "\($0.0)=\($0.1)" }.joined(separator: " ")) } }
            var fmt: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30), decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt!, sampleTiming: &timing, sampleBufferOut: &sb)
            guard let buf = sb else { continue }
            lock.lock(); if slot != nil { camDrops += 1 }; slot = buf; let start = !camBusy; if start { camBusy = true }; lock.unlock()
            if start { engine.camQueue.async {
                while true {
                    lock.lock(); let b = slot; slot = nil; if b == nil { camBusy = false }; lock.unlock()
                    guard let b else { break }
                    engine.ingest(b)
                }
            } }
        }
        Thread.sleep(forTimeInterval: 1.0)
        engine.camQueue.sync {}; engine.queue.sync {}
        engine.awaitingOutput.wait()
        switches.wait()
        guard let st = engine.stage else { exit(2) }
        clipBenchFinish(engine)
        mem.append([Double(total), footprintMB()])

        func stat(_ a: [Double]) -> [String: Double] {
            let s = a.sorted(); guard !s.isEmpty else { return [:] }
            return ["median": s[s.count / 2], "p95": s[min(Int(Double(s.count) * 0.95), s.count - 1)], "worst": s[s.count - 1]]
        }
        let warm = min(60, segs.count / 2)             // the first frames compile shaders and load models
        // compose time for each stretch of 100 frames (a stretch has one setting of the switches when SYNTH_STEPS changes them at the hundreds)
        var byHundred: [String: [Double]] = [:]
        if procs.count == shownIdx.count { for (n, i) in shownIdx.enumerated() where n >= warm { byHundred[String(format: "%04d", i / 100 * 100), default: []].append(procs[n]) } }
        var gaps: [Double] = []
        for i in max(warm, 1)..<max(shownAt.count, max(warm, 1)) { gaps.append((shownAt[i] - shownAt[i - 1]) * 1000) }
        var res: [String: Any] = [
            "tag": tag, "frames_fed": total, "frames_shown": totals.count, "lost_at_cut_out": camDrops, "lost_at_compose": engine.dropped,
            "seconds": Double(total) / 30, "amp_px": Double(amp), "peak_px_per_frame": Double(amp) * 2 * Double.pi * 1.5 / 30, "motion_blur": blur,
            "cut_out_ms": stat(Array(segs.dropFirst(warm))), "compose_ms": stat(Array(procs.dropFirst(warm))), "whole_frame_ms": stat(Array(totals.dropFirst(warm))),
            "whole_frame_ms_with_warm_up": stat(totals), "between_shown_frames_ms": stat(gaps), "fps_shown": Double(max(shownAt.count - warm, 0)) / max((shownAt.last ?? 1) - (shownAt.count > warm ? shownAt[warm] : 0), 0.001), "memory_mb": mem, "slowest_compose_at_shown_frame": procs.enumerated().sorted { $0.element > $1.element }.prefix(6).map { [Double($0.offset), $0.element] }, "mode": engine.modeText,
            "compose_ms_median_per_100_frames": byHundred.mapValues { $0.sorted()[$0.count / 2] }, "compose_ms_p95_per_100_frames": byHundred.mapValues { $0.sorted()[min(Int(Double($0.count) * 0.95), $0.count - 1)] }]
        if alternateRoom != nil {
            res["room_switches"] = switchResults.map { sample -> [String: Any] in
                ["frame": sample.frame, "room": sample.room, "loaded": sample.loaded,
                 "switch_ms": (sample.end - sample.start) * 1000,
                 "frames_during_load": shownAt.filter { $0 >= sample.start && $0 < sample.end }.count,
                 "resident_before_mib": sample.residentBefore, "resident_after_mib": sample.residentAfter]
            }
            res["resident_at_end_mib"] = footprintMB(resident: true)
        }
        if dynamic, let tr = st.shake.trace {
            // injected camera move against the room's applied move (frame px). Before the fix the room stood still: the error was the whole shake.
            func rms(_ a: [Double]) -> Double { a.isEmpty ? 0 : (a.reduce(0) { $0 + $1 * $1 } / Double(a.count)).squareRoot() }
            var on: [Double] = [], onLag: [Double] = [], inj: [Double] = [], off: [Double] = [], ms: [Double] = [], okN = 0, n = 0, sup: [Double] = []
            var lidRows: [[Double]] = [], gpu: [Double] = [], bigErr: [Double] = [], bigInj: [Double] = [], bigOk = 0
            for i in tr.keys.sorted() where i >= still + 30 {
                let v = tr[i]!, a = CGPoint(x: v[0], y: v[1]), d = injected(i, lid: false), d1 = injected(i - 1, lid: false)
                n += 1; okN += Int(v[5]); ms.append(v[4]); sup.append(v[3]); gpu.append(v[6])
                if lidDeg != 0 {
                    if i >= still + lidAt - 5, i < still + lidAt + 90 { lidRows.append([Double(i - still - lidAt), Double(injected(i).y), Double(a.y), v[2]]); continue }
                }
                if pFrom > 0, i >= still + pFrom { bigErr.append(Double(hypot(a.x - d.x, a.y - d.y))); bigInj.append(Double(hypot(d.x, d.y))); bigOk += Int(v[5]); continue }
                if shakeAmp > 0, ((i - still) / 150) % 2 == 0 {
                    on.append(Double(hypot(a.x - d.x, a.y - d.y))); onLag.append(Double(hypot(a.x - d1.x, a.y - d1.y))); inj.append(Double(hypot(d.x, d.y)))
                } else { off.append(Double(hypot(a.x, a.y))) }
            }
            ms.sort(); sup.sort()
            var out: [String: Any] = ["frames": n, "frames_measured_ok": okN, "tracker_ms_median": ms.isEmpty ? 0 : ms[ms.count / 2], "tracker_ms_p95": ms.isEmpty ? 0 : ms[Int(Double(ms.count) * 0.95)],
                                      "support_median": sup.isEmpty ? 0 : sup[sup.count / 2], "tracker_gpu_readback_ms_median": gpu.isEmpty ? 0 : gpu.sorted()[gpu.count / 2], "shake_px": Double(shakeAmp), "walker": walker, "person_scale": Double(pscale)]
            if !on.isEmpty { out["shake_on_injected_rms_px"] = rms(inj); out["shake_on_error_rms_px"] = rms(on); out["shake_on_error_rms_if_one_frame_late_px"] = rms(onLag); out["shake_on_error_max_px"] = on.max() ?? 0 }
            if !bigErr.isEmpty { out["big_person_frames"] = bigErr.count; out["big_person_measured_ok"] = bigOk; out["big_person_injected_rms_px"] = rms(bigInj); out["big_person_error_rms_px"] = rms(bigErr); out["big_person_error_max_px"] = bigErr.max() ?? 0 }
            if !off.isEmpty { out["no_shake_room_motion_rms_px"] = rms(off); out["no_shake_room_motion_max_px"] = off.max() ?? 0 }
            if !lidRows.isEmpty {
                // image says the room went down by lid; set view (lid path) moved viewMoved; shake adds applied. The total must follow the image, not double it.
                let base = lidRows.first![3]
                out["lid_rows_k_injY_appliedY_viewY"] = lidRows.map { [$0[0], ($0[1] * 10).rounded() / 10, ($0[2] * 10).rounded() / 10, (($0[3] - base) * 10).rounded() / 10] }
                out["lid_total_error_rms_px"] = rms(lidRows.map { $0[2] + ($0[3] - base) - $0[1] })
                out["lid_room_without_shake_error_rms_px"] = rms(lidRows.map { ($0[3] - base) - $0[1] })
                out["lid_applied_at_end_px"] = lidRows.last![2]
            }
            let unc = st.shake.uncoveredTags
            out["cover_checked_frames"] = st.shake.coverFrames; out["cover_uncovered_frames"] = unc.count; out["cover_least_alpha"] = Double(st.shake.worstUncovered)
            out["cover_uncovered_with_fix_on"] = unc.filter { coverOff < 0 || $0 < still + coverOff }.count
            out["cover_uncovered_frame_numbers"] = unc.map { $0 - still }          // after the still part; the fix goes off at SYNTH_COVER_OFF
            out["cover_uncovered_with_fix_off"] = coverOff < 0 ? 0 : unc.filter { $0 >= still + coverOff }.count
            out["cover_pan_pulled_px"] = Double(st.shake.coverPan); out["cover_room_px"] = Double(st.shake.room); out["cover_zoom"] = Double(st.shake.coverZoom); out["roll"] = Double(st.roll); out["set_tilt"] = Double(st.tilt); out["set_tilt_range"] = [Double(st.tiltRange.lowerBound), Double(st.tiltRange.upperBound)]
            let sj = (try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            try? sj.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("\(tag)-shake.json"))
            print("shake:", String(data: sj, encoding: .utf8) ?? "")
            if out["cover_uncovered_with_fix_on"] as? Int ?? 0 > 0 { print("COVER CHECK FAILED: the set left pixels uncovered in \(out["cover_uncovered_with_fix_on"]!) frames with the fix on"); coverFailed = true }
            else { print("cover check passed (fix on)") }
        }
        let js = (try? JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        try? js.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("\(tag)-timing.json"))
        print(String(data: js, encoding: .utf8) ?? "")
        if switchResults.contains(where: { !$0.loaded }) { exit(3) }
        if coverFailed { exit(3) }               // the bench fails when any frame left set pixels uncovered with the fix on

        if dumpCount > 0 || !keepList.isEmpty {
            // Locate the head in the finished frame using the compositor’s placement.
            let fit = st.personTransform
            let tw: CGFloat = 300, th: CGFloat = 340, cols = 6
            let ids = outs.keys.sorted()
            func sheet(_ pick: (Int) -> CVPixelBuffer?, _ name: String) {
                let rows = (ids.count + cols - 1) / cols
                var S = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: tw * CGFloat(cols), height: th * CGFloat(max(rows, 1))))
                for (n, i) in ids.enumerated() {
                    guard let pb = pick(i) else { continue }
                    let o = i < still ? (d: CGPoint.zero, s: CGFloat(1)) : offset((i - still) % period)
                    let h = CGPoint(x: c.x + o.d.x, y: c.y + o.d.y).applying(fit)
                    let r = CGRect(x: h.x - tw / 2, y: h.y - th / 2, width: tw, height: th)
                    let x = CGFloat(n % cols) * tw, y = CGFloat(rows - 1 - n / cols) * th
                    let tile = CIImage(cvPixelBuffer: pb, options: [.colorSpace: srgb]).cropped(to: r.intersection(ext)).transformed(by: CGAffineTransform(translationX: x - r.minX, y: y - r.minY))
                    S = tile.composited(over: S)
                }
                try? ciContext.writeJPEGRepresentation(of: S, to: URL(fileURLWithPath: outDir).appendingPathComponent("\(tag)-\(name).jpg"), colorSpace: srgb, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
            }
            sheet({ outs[$0] }, "sheet-out")
            for k in Set(taps.values.flatMap { $0.keys }).sorted() { sheet({ taps[$0]?[k] }, "sheet-\(k)") }
            for i in ids {
                guard let pb = outs[i] else { continue }
                try? ciContext.writeJPEGRepresentation(of: CIImage(cvPixelBuffer: pb, options: [.colorSpace: srgb]), to: URL(fileURLWithPath: outDir).appendingPathComponent(String(format: "%@-out-%04d.jpg", tag, i)), colorSpace: srgb, options: [:])
                // whole frame without loss, and the matte it was mixed with: for measuring the edge
                try? ciContext.writePNGRepresentation(of: CIImage(cvPixelBuffer: pb, options: [.colorSpace: srgb]), to: URL(fileURLWithPath: outDir).appendingPathComponent(String(format: "%@-out-%04d.png", tag, i)), format: .RGBA8, colorSpace: srgb, options: [:])
                for k in ["matte", "rawmatte", "person"] { if let mb = taps[i]?[k] { try? ciContext.writePNGRepresentation(of: CIImage(cvPixelBuffer: mb), to: URL(fileURLWithPath: outDir).appendingPathComponent(String(format: "%@-%@-%04d.png", tag, k, i)), format: .RGBA8, colorSpace: srgb, options: [:]) } }
            }
            print("synth: kept frames \(ids.first ?? -1)...\(ids.last ?? -1) (\(ids.count)) in \(outDir)")
        }
        exit(0)
    }
    dispatchMain()
}

// ---------- test bench for the light mix alone: no camera, no window, no model, no sensor, no clock, nothing random. One photo, its person matte,
// made-up surface directions, and Stage.compose called a fixed number of times for each light setup. Two builds must give the same numbers.
//
//   LiveSplat <set> <out> stagetest <frame.jpg>      writes <case>.f32 (the finished picture, linear RGBA floats, 1280x720) and <case>.png
//   HOUR=16 fixes the clock (sets with suns) · EXTRA=name:gain,... as in the app · LIGHTS=1,0.7,0.9,1 only this one setup of the four lights
func runStageTest() -> Never {
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let ext = CGRect(x: 0, y: 0, width: W, height: H), srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let st = Stage(dir: platesDir) else { print("stagetest: \(platesDir) is not a set"); exit(2) }
    if args[4] == "pan-held-room" {
        st.zoom = ManualZoom(1.25)
        st.finish = false
        st.sway = false
        // A bright marker on black isolates the projected room from the camera and matte.
        let plate = st.bg[0].extent
        let patch = CIImage(color: .white).cropped(to: plate.insetBy(dx: plate.width * 0.46, dy: plate.height * 0.46))
        let wall = CIImage(color: .black).cropped(to: plate)
        st.bg = Array(repeating: wall, count: st.bg.count)
        st.bg[0] = patch.composited(over: wall)
        let empty = CIImage(color: .black).cropped(to: ext)
        func measureFrame() {
            let pixels = grid(st.compose(frame: empty, mask: empty, people: empty))
            let bright = (0..<(GW * GH)).filter { pixels[4 * $0] > 0.2 }
            guard !bright.isEmpty else { print("Missing room marker"); exit(2) }
            let x = Double(bright.reduce(0) { $0 + $1 % GW }) / Double(bright.count * GW)
            let y = Double(bright.reduce(0) { $0 + $1 / GW }) / Double(bright.count * GH)
            print("marker", st.heldFrames, x, y)
        }
        for _ in 0..<30 {
            _ = st.compose(frame: empty, mask: empty, people: empty)
            if st.heldFrames > 0 { break }
        }
        measureFrame()
        st.zoom.pan(right: 0.12, down: 0.08)
        measureFrame()
        measureFrame()
        exit(0)
    }
    if args[4] == "exposure-zoom" {
        let black = CIImage(color: .black).cropped(to: ext)
        st.tilt = 0; st.tiltNow = 0; st.sway = false
        let day = st.sx.forced == "day"
        st.sx.feed(lux: day ? 90 : 14, kelvin: day ? 5640 : 2916)
        // This fixture represents a settled frontal subject in constant light.
        // Feed its meter and cheek over real capture time, as the live engine does.
        let matte = (0..<576).map { i -> UInt8 in (12...20).contains(i % 32) && i/32 > 4 ? 255 : 0 }
        let sample = CaptureLuma.Sample(codes: Array(repeating:112,count:576), matte:matte, sRGB:true)
        for i in 0...75 {
            let time = Double(i)/30
            st.observeToneOpening(sample, metadata:["AEAverage":100,"AETarget":100,"AGC":1], at:time)
            if st.toneOpening.validFrame { st.roomMatch.observe(.init(luminance:0.17,side:0), at:time) }
        }
        st.captureInterval = 120
        var gains = [Double]()
        for (i, zoom) in [1.0, 1.5].enumerated() {
            st.zoom = ManualZoom(zoom)
            st.lastCaptureTime = Double(i) * 120
            st.stateStep()
            st.w = st.target
            st.sx.mNow = st.sx.mWant
            st.sx.camNow = st.sx.camWant
            st.sx.refresh()
            let image = st.compose(frame: black, mask: black, people: black)
            if i == 0 {
                let file = URL(fileURLWithPath: outDir).appendingPathComponent("room.png")
                do { try ciContext.writePNGRepresentation(of: image.cropped(to: ext), to: file, format: .RGBA8, colorSpace: srgb) }
                catch { print(error); exit(2) }
            }
            gains.append(st.roomExposure.seatGain)
        }
        print(gains[0], gains[1])
        exit(0)
    }
    if args[4] == "camera-change" {
        var optics = CapturePhotometry()
        precondition(optics.diskPixels(focalPixels: 900, distance: 4.5) == nil)
        optics.focalMM = 6.9
        optics.aperture = 1.78
        optics.subjectMetres = 0.6
        // Distances equidistant in reciprocal depth give equal defocus either side of focus.
        let nearDisk = optics.diskPixels(focalPixels: 900, distance: 0.4)!
        let farDisk = optics.diskPixels(focalPixels: 900, distance: 1.2)!
        precondition(abs(nearDisk - farDisk) < 1e-9 && farDisk > 2.9 && farDisk < 3)
        precondition(optics.diskPixels(focalPixels: 900, distance: 0.6) == 0)
        print(String(format: "optical control at 0.4 / 0.6 / 1.2 m: %.3f / 0 / %.3f px", nearDisk, farDisk))
        let domain = "dev.local.livesplat.test." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        RoomBrightnessPreference.write(-2.0/3, cameraID: "a", defaults: prefs)
        RoomBrightnessPreference.write(2, cameraID: "b", defaults: prefs)
        precondition(RoomBrightnessPreference.read(cameraID: "a", defaults: prefs) == -2.0/3)
        precondition(RoomBrightnessPreference.read(cameraID: "b", defaults: prefs) == 1)
        RoomBrightnessPreference.write(0, cameraID: "b", defaults: prefs)
        precondition(RoomBrightnessPreference.read(cameraID: "b", defaults: prefs) == 0)
        precondition(RoomBrightnessPreference.read(cameraID: "unknown", defaults: prefs) == 0)
        prefs.removePersistentDomain(forName: domain)
        for fps in [24,25,30,60] {
            var exposure = st.roomExposure
            exposure.reset()
            let base = Double(exposure.value)
            exposure.requestEV(-2.0/3)
            for _ in 0..<(2*fps) { exposure.step(seconds: 1/Double(fps)) }
            precondition(abs(log2(Double(exposure.value)/base) + (2.0/3)*(1-exp(-1.0))) < 1e-10)
        }
        print("Room trim: separate device preferences, neutral reset, upper bound, 2 s response at 24/25/30/60 fps")
        // Exercise a warm camera handoff on the same engine, without opening a device.
        let engine = Engine()
        engine.stage = st
        for lux in [2.0, 920.0] {
            engine.cameraID = "test-camera-\(lux)"
            st.sx.feed(lux: 1200, kelvin: 6200)
            st.stateStep()
            st.faceLum = 0.4
            st.lens.softness = 2
            st.lens.detail = 0.7
            engine.configureCameraGeometry()
            guard st.lens.softness == 0, st.lens.detail == 0, st.faceLum == nil, st.sx.applied.isEmpty, st.sx.roomK == nil,
                  st.roomExposure.seatGain == 1 else { print("stale camera measurement"); exit(1) }
            st.sx.feed(lux: lux, kelvin: 6000)
            let gain = st.setGain
            st.stateStep()
            guard st.sx.lux == lux, st.sx.started,
                  !st.sx.applied.isEmpty, st.sx.pendingSince == nil,
                  st.sx.fixtures.allSatisfy({ st.w[$0.at] == st.target[$0.at] }) else {
                print("camera did not start from its first reading"); exit(1)
            }
            print(String(format: "%.0f lux, first frame gain %.4f", lux, gain) + st.sx.text)
        }
        engine.configureCameraGeometry()
        st.sx.test["STATE_ALT"] = -9
        st.lastCaptureTime = 0
        st.stateStep()
        guard st.sx.applied["night"] == 1 else { print("missing sensor did not follow the night clock"); exit(1) }
        st.lastCaptureTime = 0.45
        st.sx.feed(lux:600, kelvin:5500)
        st.stateStep()
        guard st.sx.applied["day"] == 1, st.sx.fixtures.allSatisfy({ st.w[$0.at] == st.target[$0.at] }) else {
            print("first valid local reading delayed by the previous recipe"); exit(1)
        }
        print("first valid local sample after 0.45 s:", st.sx.text)
        for fps in [24,25,30,60] {
            engine.configureCameraGeometry()
            st.lastCaptureTime = 0
            st.sx.forced = "overcast"
            st.stateStep()
            st.sx.forced = "night"
            st.captureInterval = 1/Double(fps)
            var entry: Double?
            for i in 1...12*fps {
                st.lastCaptureTime = Double(i)/Double(fps)
                st.stateStep()
                if entry == nil && st.sx.applied["night"] == 1 { entry = st.lastCaptureTime }
            }
            guard let entry, abs(entry-10.5)<0.05 else { print("unstable hold interval at",fps); exit(1) }
            print("state hold at",fps,"fps:",entry,"seconds from stimulus at frame 1")
        }
        exit(0)
    }
    guard let src0 = CIImage(contentsOf: URL(fileURLWithPath: args[4])) else { print("stagetest: cannot read \(args[4])"); exit(2) }
    func keep(_ im: CIImage, _ fmt: OSType, _ space: CGColorSpace) -> CVPixelBuffer {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(W), Int(H), fmt, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
        CVBufferSetAttachment(b!, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        ciContext.render(im, to: b!, bounds: ext, colorSpace: space); return b!
    }
    let pb = keep(src0.transformed(by: CGAffineTransform(scaleX: W / src0.extent.width, y: H / src0.extent.height)), kCVPixelFormatType_32BGRA, srgb)
    let frame = CIImage(cvPixelBuffer: pb)
    let seg = VNGeneratePersonSegmentationRequest(); seg.qualityLevel = .accurate; seg.outputPixelFormat = kCVPixelFormatType_OneComponent8
    try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([seg])
    guard let mpb = seg.results?.first?.pixelBuffer else { print("stagetest: no person in the frame"); exit(2) }
    let m0 = CIImage(cvPixelBuffer: mpb)
    let mask = CIImage(cvPixelBuffer: keep(m0.transformed(by: CGAffineTransform(scaleX: W / m0.extent.width, y: H / m0.extent.height)), kCVPixelFormatType_32BGRA, srgb), options: [.colorSpace: NSNull()])
    // surface directions of a big ball in the middle of the picture, only on the person: stands in for the model's answer (premultiplied, as the app keeps it)
    let ball = CIColorKernel(source: "kernel vec4 ball(__sample m) { vec2 d = destCoord(); vec3 n = normalize(vec3((d.x - 640.0) / 400.0, (d.y - 360.0) / 400.0, 0.7)); return vec4((0.5 + 0.5 * n) * m.r, m.r); }")!
    let normals = CIImage(cvPixelBuffer: keep(ball.apply(extent: ext, arguments: [mask])!, kCVPixelFormatType_64RGBAHalf, linearSpace), options: [.colorSpace: NSNull()])
    st.finish = false; st.sway = false; st.clockNow()
    if let e = ProcessInfo.processInfo.environment["EXTRA"] { st.setExtra(e) }
    var cases: [(String, [CGFloat]?, Int?)] = [("day", [1, 0.7, 0.9, 1], nil), ("lamp", [0, 0, 0.9, 0], nil), ("dusk", [0.04, 0, 0.9, 0.5], nil), ("uneven", [0.3, 1.1, 0.2, 0.6], nil)]
    if !st.sunHours.isEmpty { cases = [("clock", nil, nil)] + cases + [("sun1", [1, 0.7, 0, 1], 1), ("sun3", [0.2, 0.2, 0.9, 0.6], 3)] }
    if let l = ProcessInfo.processInfo.environment["LIGHTS"]?.split(separator: ",").compactMap({ Double($0) }), l.count == 4 { cases = [("hand", l.map { CGFloat($0) }, nil)] }
    var px = [Float](repeating: 0, count: Int(W * H) * 4)
    for (name, v, sun) in cases {
        for look in [false, true] {
            for mirror in (name == "day" ? [false, true] : [false]) {
                if let v { st.manual(v, sun: sun) }
                st.look3D = look; st.normals = look ? normals : nil; st.mirror = mirror
                var out = frame
                for _ in 0..<60 {
                    st.captureInterval = 1.0/30
                    st.lastCaptureTime = (st.lastCaptureTime ?? 0) + st.captureInterval
                    out = st.compose(frame: frame, mask: mask, people: mask)
                }
                let tag = name + (look ? "_3d" : "") + (mirror ? "_mirror" : "")
                ciContext.render(out, toBitmap: &px, rowBytes: Int(W) * 16, bounds: ext, format: .RGBAf, colorSpace: linearSpace)
                try? px.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(tag + ".f32"))
                try? ciContext.writePNGRepresentation(of: out, to: URL(fileURLWithPath: outDir).appendingPathComponent(tag + ".png"), format: .RGBA8, colorSpace: srgb, options: [:])
                print("stagetest: \(tag) gains \(st.w.map { String(format: "%.2f", $0) }) mean \(String(format: "%.5f", px.reduce(0, +) / Float(px.count)))")
            }
        }
    }
    exit(0)
}
