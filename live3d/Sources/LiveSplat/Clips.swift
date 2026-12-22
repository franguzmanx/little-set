// Test clips: record what the camera gives the engine, and play a clip back through the engine without a camera.
//
// Why: the engine could only be tested with one still, generated photo, so every defect that needs a real moving person (hair, hands,
// the lid, a light switch) was found by the owner. A clip of the real camera, replayed through the same path, lets a change be checked
// on real material before he sees it.
//
// RECORD  key R or menu "Test Clips" in the running app. The raw frames, before any processing, go to the clips folder
//         as <yyyy-mm-dd_hhmmss>.mov with a .json next to it (camera, lens, calibration, and the sensors frame by frame).
//         60 s at most, then it stops by itself. A red dot shows in the window while it records.
// REPLAY  LiveSplat <set> <out> clip <clip.mov> [every=2] [pre=120] [frames=shown|all] [dump=10,200] [max=seconds] [movie=hevc|prores|none] [size=1280x720|1920x1080]
//         every: seconds between stills · pre: frames of run-in on the clip's first frame, so the set is fitted before the clip starts
//         (pre=0: the fit happens inside the clip) · frames=shown (default with a sidecar): only the frames the live app built are built,
//         in the same order, so the engine goes through the same steps as it did live; frames=all: also the ones it had no time for ·
//         dump: clip frames kept without loss (raw and finished) · max: only the first seconds.
//         Any switch given in the environment (FINISH=0, HOUR=9 ...) wins over the recorded one: that is how one clip is tried on new settings.
//
// PRIVACY the clips show the owner's face and home. A clip made from the camera is marked private and lives in the clips folder (ignored by git;
//         recording refuses to start if git does not ignore it). Replay of a private clip writes only in its out subfolder and refuses
//         any other folder. Nothing here opens a network connection, and a replay never reaches the virtual camera.
import AppKit
import SwiftUI
import AVFoundation
import CoreImage

// ---------- hooks the engine reads (each one is nil in the normal app, so the cost is one test per frame)
/// Engine.ingest hands every camera frame to it (camera queue). Set and cleared from any thread under a lock, at once: the next
/// camera frame after a start goes in. (Before 2026-11-24 the start reached the tap through two queue hops, and a clip could stay empty.)
var clipTap: ClipRecorder? {
    get { clipTapLock.lock(); defer { clipTapLock.unlock() }; return clipTapNow }
    set { clipTapLock.lock(); clipTapNow = newValue; clipTapLock.unlock() }
}
private let clipTapLock = NSLock()
private var clipTapNow: ClipRecorder?
var clipLidSeen: Double?                // frames queue only: the lid angle the engine read for this frame (LidSensor.angle)
var clipReplay: ClipTimeline?           // frames queue only: when set, the sensors answer from the recorded clip, not from the Mac

enum ClipPaths {
    static let directory = NSString.path(withComponents: ["private", "clips"])

    /// The repo the set belongs to: the first folder above the set that has .git. Clips are only ever written inside it.
    static func repo(set directory: String = platesDir) -> URL? {
        var u = URL(fileURLWithPath: real(directory))
        for _ in 0..<6 { u = u.deletingLastPathComponent(); if FileManager.default.fileExists(atPath: u.appendingPathComponent(".git").path) { return u } }
        return nil
    }
    /// The path with links followed, also when its last folders do not exist yet (a link must not lead a private picture outside the private folder).
    static func real(_ p: String) -> String {
        var u = URL(fileURLWithPath: p).standardizedFileURL, rest: [String] = []
        while !FileManager.default.fileExists(atPath: u.path), u.path != "/" { rest.insert(u.lastPathComponent, at: 0); u = u.deletingLastPathComponent() }
        u = u.resolvingSymlinksInPath()
        for r in rest { u = u.appendingPathComponent(r) }
        return u.path
    }
    /// The private clip folder this path is inside, if it is.
    static func privateRoot(of path: String) -> String? {
        let parts = real(path).split(separator: "/").map(String.init)
        guard parts.count > 1 else { return nil }
        for i in 0..<(parts.count - 1) where parts[i] == "private" && parts[i + 1] == "clips" { return "/" + parts[0...(i + 1)].joined(separator: "/") }
        return nil
    }
    /// Does git ignore this path of the repo? Asked before the first private frame is written.
    static func ignored(_ repo: URL, _ rel: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git"); p.arguments = ["-C", repo.path, "check-ignore", "-q", rel]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit(); return p.terminationStatus == 0
    }
}

private func jn(_ x: Double?) -> Any { if let x, x.isFinite { return x }; return NSNull() }      // JSON has no NaN and no infinity
private func jn(_ x: CGFloat) -> Any { jn(Double(x)) }
private let clipSRGB = CGColorSpace(name: CGColorSpace.sRGB)!

/// What a replay needs to know about the session, read on the frames queue.
func clipState(_ e: Engine) -> [String: Any] {
    var d: [String: Any] = [:]
    let cam = e.selectedCamera
    d["camera"] = ["name": e.cameraName, "type": cam.map { Engine.kind($0) } ?? "none (test bench)", "deviceType": cam?.deviceType.rawValue ?? "", "model": cam?.modelID ?? "",
                   "centerStage": AVCaptureDevice.isCenterStageEnabled, "onLid": e.camOnLid, "continuousFocus": e.cameraRefocuses, "lensHalf": jn(e.baseLensHalf), "lensV": jn(e.lensV)] as [String: Any]
    d["set"] = ["folder": ClipPaths.real(e.activeSetDirectory), "splat": e.stage?.splat == nil ? "" : splatPath ?? "", "splatShown": e.stage?.useSplat ?? false] as [String: Any]
    d["engine"] = ["setOn": e.matched, "lampTarget": jn(Double(e.lampTarget)), "look3D": e.stage?.look3D ?? false, "measured": e.stage?.measured ?? false, "steady": e.steady,
                   "useSensors": e.useSensors, "frameCount": e.frameCount, "fps": jn(e.fps), "mogeEvery": e.mogeEvery, "calibrating": e.calibrating,
                   "lidHeld": jn(e.lidHeld), "luxSlow": jn(e.luxSlow)] as [String: Any]
    let c = e.calib
    d["calibration"] = ["found": c.found, "dist": jn(c.dist), "tilt": jn(c.tilt), "side": jn(c.side), "tone": c.tone.map { jn($0) }, "fx": jn(c.fx), "fy": jn(c.fy), "fw": jn(c.fw),
                        "mirrored": c.mirrored, "lid": jn(c.lid), "moves": c.moves, "setTilt": jn(c.setTilt), "lights": c.w.map { jn($0) }] as [String: Any]
    if let st = e.stage {
        d["stage"] = ["mirror": st.mirror, "follow": jn(st.follow), "viewHalf": jn(st.viewHalf), "manualZoom": jn(st.zoom.target),
                      "backgroundZoomAdjustment": st.layerFraming.room, "personSize": st.layerFraming.person,
                      "tilt": jn(st.tilt), "tilt0": jn(st.tilt0), "dist": jn(st.dist), "faceLum": jn(st.faceLum), "setGain": jn(st.setGain), "roomBrightnessEV": st.roomExposure.requestedEV, "appliedRoomBrightnessEV": st.roomExposure.appliedEV, "hour": jn(st.hour), "roll": jn(st.roll)] as [String: Any]
    }
    // the clock time: what the set's daylight was worked out from
    let now = Date(), k = Calendar.current.dateComponents([.hour, .minute], from: now), day = DateFormatter()
    day.dateFormat = "yyyy-MM-dd"; day.locale = Locale(identifier: "en_US_POSIX")
    d["clock"] = ["hour": Double(k.hour ?? 12) + Double(k.minute ?? 0) / 60, "date": day.string(from: now), "timeZone": TimeZone.current.identifier, "epoch": now.timeIntervalSince1970] as [String: Any]
    // the test switches the app was started with: a replay starts with the same ones
    let env = ProcessInfo.processInfo.environment
    let keys = ["HOUR", "DATE", "MOGE", "PROBE", "FINISH", "SWAY", "SHAPE", "STEADY", "SENSORS", "FOLLOW", "LIGHTS", "EXTRA", "MOGE_EVERY", "MOGE_K", "FINE", "CLEAN_EDGE", "SPLAT_HOLD", "ROLL_SIGN"]
    d["env"] = Dictionary(uniqueKeysWithValues: keys.compactMap { k in env[k].map { (k, $0) } })
    d["flags"] = flags.sorted()
    return d
}

// ---------- RECORD
final class ClipRecorder {
    static let maxSeconds = ProcessInfo.processInfo.environment["CLIP_MAX"].flatMap(Double.init) ?? 60      // CLIP_MAX: the test bench only
    /// One row for every frame the engine showed. The sensor columns are what the engine read for that frame; the rest says what the owner saw.
    static let columns = ["t", "lid", "basePitch", "roll", "lux", "kelvin", "whiteR", "whiteG", "whiteB", "frame", "fps", "setTilt", "hour", "dist", "lamp", "setOn", "calibrating", "exposureSeconds", "iso", "fNumber", "focalMM", "subjectMetres", "focalPx720", "roomBrightnessEV","faceWidth","faceX","faceY","roomHalfAngle","faceLum","darkNotice","manualZoom","backgroundZoomAdjustment","personSize"]
    static let captureColumns = ["t","zoom","principalShiftX","principalShiftY","framingFocal","portrait","studioLight","backgroundReplacement"] + CameraExposure.columns
    let url: URL, isPrivate: Bool
    var keepFirst = false                         // test bench: the first frame is also kept as a picture, to measure what the codec changes
    var header: [String: Any] = [:], footer: [String: Any] = [:]
    var prevPresent: ((CVPixelBuffer, CMTime) -> Void)?
    var onFull: ((_ by: String) -> Void)?          // the clip is full: frame time reached maxSeconds
    private(set) var firstFrame: CVPixelBuffer?
    private let work = DispatchQueue(label: "clip writer"), lock = NSLock()
    private var writer: AVAssetWriter?, input: AVAssetWriterInput?
    private var first = CMTime.invalid, closed = false, waiting = 0, lateLost = 0, seen = 0              // camera queue (first, seen: under the lock)
    private var frames = 0, writeLost = 0, sizeLost = 0, lastT = 0.0, size = (0, 0), appendMs: [Double] = [], failed = ""      // writer queue
    private var color: [String: Any] = [:], codec = "", told = false
    private var captureRows: [[Any]] = []          // writer queue, one row per encoded frame
    private var rows: [[Any]] = []                // frames queue

    init(url: URL, isPrivate: Bool) { self.url = url; self.isPrivate = isPrivate }

    /// One frame as the camera gave it (camera queue). Nothing is encoded here: the frame is handed to the writer's own queue, so the
    /// engine's cut-out starts at once.
    func add(_ sb: CMSampleBuffer, device: AVCaptureDevice? = nil) {
        guard !closed, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        lock.lock(); if !first.isValid { first = pts }; let f = first; let late = waiting >= 12; if !late { waiting += 1 }; seen += 1; lock.unlock()
        if CMTimeGetSeconds(pts - f) >= ClipRecorder.maxSeconds { closed = true; lock.lock(); if !late { waiting -= 1 }; lock.unlock(); onFull?("frame time"); return }
        if late { lateLost += 1; return }          // the encoder is 12 frames behind (never seen): holding more would starve the camera of buffers
        let effects = device.map { [$0.isPortraitEffectActive, $0.isStudioLightActive, $0.isBackgroundReplacementActive].map { $0 ? 1 : 0 } }
            ?? (CMGetAttachment(sb,key:CameraFraming.effectsKey,attachmentModeOut:nil) as? [Int])
        work.async { self.write(sb, pb, pts, f, effects) }
    }

    private func write(_ sb: CMSampleBuffer, _ pb: CVPixelBuffer, _ pts: CMTime, _ f: CMTime, _ effects: [Int]?) {
        defer { lock.lock(); waiting -= 1; lock.unlock() }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if writer == nil, failed.isEmpty { open(pb, w, h, pts); if writer != nil { logLine("clip: first frame in, \(w) x \(h), writing") } }
        if writer == nil, !failed.isEmpty, !told { told = true; logLine("clip: NOT recording: " + failed) }
        guard let wr = writer, let inp = input, wr.status == .writing else { return }
        guard (w, h) == size else { sizeLost += 1; return }        // another camera with another picture size came in: a movie has one size
        let t0 = CACurrentMediaTime()
        var n = 0; while !inp.isReadyForMoreMediaData, n < 250 { usleep(1000); n += 1 }      // no frame is thrown away: wait for the encoder
        if inp.isReadyForMoreMediaData, inp.append(sb) {
            frames += 1; lastT = CMTimeGetSeconds(pts - f)
            let metadata = CameraFraming.read(sb), z = metadata?.0 ?? .neutral
            let exposure = CameraExposure(sb)
            let exposureRow = CameraExposure.columns.map { jn(exposure.values[$0]) }
            captureRows.append([lastT,z.scale,z.dx,z.dy,jn(metadata?.1)] + (effects?.map { $0 as Any } ?? [NSNull(),NSNull(),NSNull()]) + exposureRow)
        } else { writeLost += 1 }
        appendMs.append((CACurrentMediaTime() - t0) * 1000)
    }

    /// ProRes 422 HQ: every frame stands alone (no frame is built from its neighbours, so noise and grain are not smoothed away over time),
    /// 10 bits, and colour at half width, which is still more than the camera's own 4:2:0. HEVC would be 20 times smaller and hide the noise.
    private func open(_ pb: CVPixelBuffer, _ w: Int, _ h: Int, _ pts: CMTime) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        guard let wr = try? AVAssetWriter(outputURL: url, fileType: .mov) else { failed = "cannot create the movie"; return }
        let s: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.proRes422HQ, AVVideoWidthKey: w, AVVideoHeightKey: h]
        guard wr.canApply(outputSettings: s, forMediaType: .video) else { failed = "this Mac refuses ProRes 422 HQ"; return }
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: s)
        inp.expectsMediaDataInRealTime = true
        inp.mediaTimeScale = pts.timescale         // frame times as fine as the camera gives them (the replay finds each frame's sensor row by its time)
        guard wr.canAdd(inp) else { failed = "the movie refuses the video track"; return }
        wr.add(inp)
        guard wr.startWriting() else { failed = "cannot start: \(wr.error?.localizedDescription ?? "?")"; return }
        wr.startSession(atSourceTime: pts)         // the camera's own times are kept: frame 2 is as far from frame 1 as it was
        writer = wr; input = inp; size = (w, h); codec = "ProRes 422 HQ (apch)"
        // how the camera says its numbers are to be read. The replay puts the same labels back on the decoded frames, so the engine sees the same colours.
        var c: [String: Any] = ["pixelFormat": String(format: "%08x", CVPixelBufferGetPixelFormatType(pb))]
        for (k, name) in [(kCVImageBufferColorPrimariesKey, "primaries"), (kCVImageBufferTransferFunctionKey, "transfer"), (kCVImageBufferYCbCrMatrixKey, "matrix")] {
            if let v = CVBufferCopyAttachment(pb, k, nil) as? String { c[name] = v }
        }
        if let cs = CVBufferCopyAttachment(pb, kCVImageBufferCGColorSpaceKey, nil), CFGetTypeID(cs) == CGColorSpace.typeID {
            let space = cs as! CGColorSpace
            if let n = space.name { c["space"] = n as String }
            else if let icc = space.copyICCData() { c["icc"] = (icc as Data).base64EncodedString() }
        }
        color = c
        if keepFirst { firstFrame = pb }
    }

    /// The sensors and the state for one shown frame (frames queue, from Engine.present).
    func sample(_ e: Engine, _ pts: CMTime) {
        lock.lock(); let f = first; lock.unlock()
        guard f.isValid else { return }
        let t = CMTimeGetSeconds(pts - f); guard t >= 0, t < ClipRecorder.maxSeconds + 1 else { return }
        let on = e.useSensors, st = e.stage, wh = on ? e.sensors.white : nil
        rows.append([jn(t), jn(on && e.camOnLid ? clipLidSeen : nil), jn(on ? e.tiltSensor.basePitch : nil), jn(on ? e.tiltSensor.roll : nil), jn(on ? e.sensors.lux : nil), jn(on ? e.sensors.kelvin : nil),
                     jn(wh?[0]), jn(wh?[1]), jn(wh?[2]), e.frameCount, jn(e.fps), jn(st.map { Double($0.tilt) }), jn(st.map { Double($0.hour) }), jn(st.map { Double($0.dist) }),
                     jn(Double(e.lampTarget)), e.matched ? 1 : 0, e.calibrating ? 1 : 0, jn(st?.capturePhoto.seconds), jn(st?.capturePhoto.iso), jn(st?.capturePhoto.aperture), jn(st?.capturePhoto.focalMM), jn(st?.capturePhoto.subjectMetres), jn(st?.measuredFX.map { $0 / pixelScale }), jn(st?.roomExposure.requestedEV),jn(e.calib.found ? e.calib.fw : nil),jn(e.calib.found ? e.calib.fx : nil),jn(e.calib.found ? e.calib.fy : nil),jn(st.map { $0.framing.halfAngle($0.viewHalf) }),jn(st?.faceLum),e.noticeHold.shown == "dark" ? 1 : 0,jn(st?.zoom.scale),
                     jn(st?.layerFraming.room), jn(st?.layerFraming.person)])
    }

    /// Close the movie and write the .json next to it. Call after the engine no longer hands frames over. The answer comes on another queue.
    func finish(_ done: @escaping (_ ok: Bool, _ line: String) -> Void) {
        work.async {
            guard let wr = self.writer, let inp = self.input, wr.status == .writing else {
                self.lock.lock(); let seen = self.seen; self.lock.unlock()
                let why = self.writer.map { "the movie writer stopped after \(self.frames) frames: status \($0.status.rawValue), \($0.error?.localizedDescription ?? "no error given")" }
                    ?? (!self.failed.isEmpty ? self.failed : seen == 0 ? "no frame came from the camera" : "\(seen) frames came, none was written")
                done(false, "clip: nothing recorded (\(why))"); return
            }
            inp.markAsFinished()
            wr.finishWriting {
                let bytes = ((try? FileManager.default.attributesOfItem(atPath: self.url.path))?[.size] as? NSNumber)?.doubleValue ?? 0
                let secs = self.lastT + 1.0 / 30, mb = bytes / 1_048_576, ms = self.appendMs.sorted()
                var side = self.header
                side["version"] = 1; side["private"] = self.isPrivate; side["movie"] = self.url.lastPathComponent
                side["atStop"] = ["engine": self.footer["engine"] ?? NSNull(), "calibration": self.footer["calibration"] ?? NSNull(), "stage": self.footer["stage"] ?? NSNull()] as [String: Any]
                side["video"] = ["codec": self.codec, "width": self.size.0, "height": self.size.1, "frames": self.frames, "seconds": jn(secs), "megabytes": jn(mb), "megabytesPerMinute": jn(mb / max(secs, 0.001) * 60),
                                 "lostEncoderBehind": self.lateLost, "lostAtWrite": self.writeLost, "lostOtherSize": self.sizeLost,
                                 "encodeMsMedian": jn(ms.isEmpty ? nil : ms[ms.count / 2]), "encodeMsWorst": jn(ms.last), "color": self.color] as [String: Any]
                // Output can finish asynchronously. Match EXIF to the exact encoded frame
                // by PTS instead of reading the latest exposure off the frames queue.
                var captureIndex = 0
                let fields = ["exposureSeconds", "iso", "fNumber"].map { (Self.captureColumns.firstIndex(of:$0)!, Self.columns.firstIndex(of:$0)!) }
                for index in self.rows.indices {
                    guard let t = self.rows[index][0] as? Double else { continue }
                    while captureIndex < self.captureRows.count, let ct = self.captureRows[captureIndex][0] as? Double, ct < t - 0.000001 { captureIndex += 1 }
                    guard captureIndex < self.captureRows.count, let ct = self.captureRows[captureIndex][0] as? Double, abs(ct-t) <= 0.000001 else { continue }
                    for (src,dst) in fields {
                        self.rows[index][dst] = self.captureRows[captureIndex][src]
                    }
                }
                side["timeline"] = ["columns": ClipRecorder.columns, "rows": self.rows, "captureColumns": ClipRecorder.captureColumns, "captureRows": self.captureRows] as [String: Any]
                let ok = wr.status == .completed && JSONSerialization.isValidJSONObject(side)
                if ok, let js = try? JSONSerialization.data(withJSONObject: side, options: [.sortedKeys]) { try? js.write(to: self.url.deletingPathExtension().appendingPathExtension("json")) }
                let lost = self.lateLost + self.writeLost + self.sizeLost
                done(ok, String(format: "clip: %@ %@ · %d frames, %.1f s, %.0f MB (%.0f MB a minute) · %d frames lost · writing a frame took %.1f ms (worst %.1f)",
                                ok ? "saved" : "FAILED", self.url.path, self.frames, secs, mb, mb / max(secs, 0.001) * 60, lost, ms.isEmpty ? 0 : ms[ms.count / 2], ms.last ?? 0))
            }
        }
    }
}

// ---------- the app side of recording: key R, the menu, the red dot
final class ClipUI: ObservableObject {
    static let shared = ClipUI()
    @Published var recording = false
    @Published var seconds = 0
}

/// The red dot, top right in the product window (the three window buttons are on the left). With a notice up only the dot stays,
/// so the two never overlap. It is drawn over the window only: it is not in the picture a call gets, and not in the clip.
/// The wording is a proposal, not yet approved by the owner.
struct ClipBadge: View {
    @ObservedObject var ui = ClipUI.shared
    let compact: Bool
    var body: some View {
        if ui.recording {
            HStack(spacing: 8) {
                Circle().fill(Color.red).frame(width: 10, height: 10)
                if !compact {
                    Text("Recording test clip").font(.system(size: 13, weight: .medium))
                    Text(String(format: "%d:%02d", ui.seconds / 60, ui.seconds % 60)).font(.system(size: 13, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, compact ? 13 : 16).frame(height: 36)
            .glass(Capsule())
            .allowsHitTesting(false)
        }
    }
}

private var clipNow: ClipRecorder?, clipTimer: Timer?, clipQuitWatch: NSObjectProtocol?, clipMenu: ClipMenu?

/// R or the menu: start a clip, or stop the one that runs. Main thread.
func toggleClipRecording(_ d: AppDelegate) { if clipNow == nil { startClip(d) } else { stopClip(d) } }

private func startClip(_ d: AppDelegate) {
    func no(_ why: String) { logLine("clip: NOT recording: " + why); d.say("no clip: " + why) }
    // The downloaded app (room inside the bundle) never records: test clips are a development tool and live in the repo only.
    guard !isPackagedApp else { logLine("clip: not recording, test clips are off in the downloaded app"); return }
    guard let repo = ClipPaths.repo(set: d.engine.activeSetDirectory) else { no("the set is not inside the repo, so there is no private clip folder"); return }
    guard ClipPaths.ignored(repo, ClipPaths.directory + "/probe.mov") else { no("git does not ignore the clips folder here"); return }
    let dir = repo.appendingPathComponent(ClipPaths.directory)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    guard free > 3_000_000_000 else { no("less than 3 GB free on the disk"); return }
    let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd_HHmmss"; fmt.locale = Locale(identifier: "en_US_POSIX")
    let rec = ClipRecorder(url: dir.appendingPathComponent(fmt.string(from: Date()) + ".mov"), isPrivate: true), e = d.engine
    clipNow = rec
    clipArm(rec, e) { by in                       // 60 s: it stops by itself
        guard clipNow === rec else { return }
        logLine("clip: \(Int(ClipRecorder.maxSeconds)) s reached (\(by)), stopping"); stopClip(d)
    }
    let began = Date()
    ClipUI.shared.seconds = 0; ClipUI.shared.recording = true
    clipTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in ClipUI.shared.seconds = Int(Date().timeIntervalSince(began)) }
    // quitting with a clip open would leave a movie no player can read: close it first
    if clipQuitWatch == nil {
        clipQuitWatch = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            guard let r = clipNow else { return }
            clipNow = nil
            clipTap = nil; e.camQueue.sync {}; e.cameraInbox.flush()
            e.queue.sync { r.footer = clipState(e) }
            let sem = DispatchSemaphore(value: 0)
            r.finish { _, line in logLine(line); sem.signal() }
            _ = sem.wait(timeout: .now() + 4)
        }
    }
    logLine("clip: recording the raw camera to \(rec.url.path) (60 s at most)")
    d.say("Recording test clip · R stops")
}

private func stopClip(_ d: AppDelegate) {
    guard let rec = clipNow else { return }
    clipNow = nil; clipTimer?.invalidate(); clipTimer = nil; ClipUI.shared.recording = false
    clipDisarm(rec, d.engine) { ok, line in
        logLine(line)
        DispatchQueue.main.async {
            d.say(ok ? "Test clip saved in \(ClipPaths.directory)" : "Test clip FAILED, see the log")
            uiModel?.flash(ok ? Notice(id: "clip-saved", symbol: "checkmark.circle", text: "Test clip saved.")
                              : Notice(id: "clip-failed", symbol: "exclamationmark.triangle", text: "The test clip could not be saved."))
        }
    }
}

/// The start, shared by the app and the test bench. The tap is set at once, so the next camera frame goes in. stop is called on the
/// main thread when the clip is full: by the frames' own times, or by the clock 2 s later if the frames never get there (no frame came,
/// or their times are odd). The caller checks that this clip is still the one recording.
func clipArm(_ rec: ClipRecorder, _ e: Engine, stop: @escaping (_ by: String) -> Void) {
    rec.onFull = { by in DispatchQueue.main.async { stop(by) } }
    e.queue.async {
        rec.header = clipState(e)
        let prev = e.onPresent; rec.prevPresent = prev
        e.onPresent = { pb, pts in prev?(pb, pts); rec.sample(e, pts) }
    }
    clipTap = rec
    e.queue.async { e.updateCaptureDemand() }
    DispatchQueue.main.asyncAfter(deadline: .now() + ClipRecorder.maxSeconds + 2) { stop("the clock") }
}

/// The stop, shared by the app and the test bench. No new frame goes in from now; one being handed over finishes first.
func clipDisarm(_ rec: ClipRecorder, _ e: Engine, done: @escaping (_ ok: Bool, _ line: String) -> Void) {
    if clipTap === rec { clipTap = nil }
    e.camQueue.async {
        e.cameraInbox.afterPending {
            e.queue.async { e.onPresent = rec.prevPresent; rec.footer = clipState(e); e.updateCaptureDemand(); rec.finish(done) }
        }
    }
}

/// Menu "Test Clips" with the one item. Built again each time it opens, so its title says what a click does now.
final class ClipMenu: NSObject, NSMenuDelegate {
    weak var d: AppDelegate?
    init(_ d: AppDelegate) { self.d = d }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let it = NSMenuItem(title: clipNow == nil ? "Record Test Clip (R)" : "Stop Recording Test Clip (R)", action: #selector(toggle), keyEquivalent: "")
        it.target = self; menu.addItem(it)
    }
    @objc func toggle() { if let d { toggleClipRecording(d) } }
}
func installClipMenu(_ d: AppDelegate) {
    guard let main = NSApp.mainMenu else { return }
    let m = ClipMenu(d); clipMenu = m
    let item = NSMenuItem(), menu = NSMenu(title: "Test Clips")
    menu.delegate = m; item.submenu = menu; main.addItem(item)
}

// ---------- test bench: record what Synth feeds (CLIP_REC=<path without .mov>). This is how recording is exercised without a camera.
// It goes through the same start and stop as key R (clipArm, clipDisarm). CLIP_MAX=<seconds> shortens the limit, to see the clip stop by itself.
private var clipBench: ClipRecorder?, clipBenchStopped: ClipRecorder?
private let clipBenchLock = NSLock(), clipBenchDone = DispatchSemaphore(value: 0)
func clipBenchRecord(_ e: Engine) {
    guard let p = ProcessInfo.processInfo.environment["CLIP_REC"] else { return }
    guard ClipPaths.privateRoot(of: p) == nil else { print("clip: CLIP_REC must not point into the private clips folder (made-up frames are not private)"); exit(3) }
    let rec = ClipRecorder(url: URL(fileURLWithPath: p + ".mov"), isPrivate: false); rec.keepFirst = true; clipBench = rec
    clipArm(rec, e) { by in clipBenchStop(e, "\(ClipRecorder.maxSeconds) s reached (\(by))") }
    e.queue.sync {}                               // the header is read before the first frame, as in the app
}
private func clipBenchStop(_ e: Engine, _ why: String) {
    clipBenchLock.lock(); let rec = clipBench; clipBench = nil; if let rec { clipBenchStopped = rec }; clipBenchLock.unlock()
    guard let rec else { return }
    print("clip: stopping, \(why)"); logLine("clip: stopping, \(why)")
    clipDisarm(rec, e) { _, line in
        print(line); logLine(line)
        if let pb = rec.firstFrame {              // the first frame as it went in, without loss: compare with the replay's raw-0000.png
            try? ciContext.writePNGRepresentation(of: CIImage(cvPixelBuffer: pb), to: URL(fileURLWithPath: rec.url.deletingPathExtension().path + "-first-in.png"), format: .RGBA8, colorSpace: clipSRGB, options: [:])
        }
        clipBenchDone.signal()
    }
}
/// The end of the bench (not on the main thread): stop the clip if it still runs, and wait for the movie to be closed.
func clipBenchFinish(_ e: Engine) {
    clipBenchLock.lock(); let any = clipBench != nil || clipBenchStopped != nil; clipBenchLock.unlock()
    guard any else { return }
    clipBenchStop(e, "end of the bench")
    clipBenchDone.wait()
}

// ---------- REPLAY
/// The recorded sensors, answered for the frame that is being built now.
final class ClipTimeline {
    private let cols: [String: Int], rows: [[Double?]]
    private var at = 0
    var now = 0.0                                  // seconds into the clip; set on the frames queue just before each frame is built
    init(_ side: [String: Any]?) {
        let t = side?["timeline"] as? [String: Any], names = t?["columns"] as? [String] ?? []
        cols = Dictionary(names.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        rows = ((t?["rows"] as? [[Any]]) ?? []).map { $0.map { ($0 as? NSNumber)?.doubleValue } }
    }
    var count: Int { rows.count }
    var times: [Double] { rows.map { ($0.isEmpty ? nil : $0[0]) ?? 0 } }
    var first: [Double?] { rows.first ?? [] }
    /// The last reading at or before now (a frame the live app did not show has no reading of its own).
    func v(_ name: String) -> Double? {
        guard let c = cols[name], !rows.isEmpty else { return nil }
        func time(_ i: Int) -> Double { (rows[i].isEmpty ? nil : rows[i][0]) ?? 0 }
        while at + 1 < rows.count, time(at + 1) <= now + 0.001 { at += 1 }
        while at > 0, time(at) > now + 0.001 { at -= 1 }
        return c < rows[at].count ? rows[at][c] : nil
    }
    func light(into s: RoomSensors) {
        s.lux = v("lux")
        s.kelvin = v("kelvin")
        s.white = nil
        if let r = v("whiteR"), let g = v("whiteG"), let b = v("whiteB") { s.white = [r, g, b] }
    }
}

/// The finished picture as a movie, written as fast as the frames come (not in real time), with the clip's own frame times.
private final class ClipMovie {
    private var writer: AVAssetWriter?, input: AVAssetWriterInput?, adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private(set) var frames = 0
    init?(_ url: URL, kind: String) {
        try? FileManager.default.removeItem(at: url)
        guard let wr = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        var s: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(W), AVVideoHeightKey: Int(H), AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000]]
        if kind == "prores" || !wr.canApply(outputSettings: s, forMediaType: .video) { s = [AVVideoCodecKey: AVVideoCodecType.proRes422, AVVideoWidthKey: Int(W), AVVideoHeightKey: Int(H)] }
        guard wr.canApply(outputSettings: s, forMediaType: .video) else { return nil }
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: s)
        inp.expectsMediaDataInRealTime = false
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inp, sourcePixelBufferAttributes: nil)
        guard wr.canAdd(inp) else { return nil }
        wr.add(inp)
        guard wr.startWriting() else { return nil }
        wr.startSession(atSourceTime: .zero)
        writer = wr; input = inp; adaptor = ad
    }
    func append(_ pb: CVPixelBuffer, _ t: CMTime) {
        guard let inp = input, let ad = adaptor else { return }
        var n = 0; while !inp.isReadyForMoreMediaData, n < 2000 { usleep(1000); n += 1 }
        if inp.isReadyForMoreMediaData, ad.append(pb, withPresentationTime: t) { frames += 1 }
    }
    func finish() {
        guard let wr = writer, let inp = input, wr.status == .writing else { return }
        inp.markAsFinished()
        let sem = DispatchSemaphore(value: 0); wr.finishWriting { sem.signal() }; sem.wait()
    }
}

// Live output feeds the full HD sink. File replays keep their historical default.
enum ReplaySize: String {
    case hd = "1280x720"
    case fullHD = "1920x1080"

    static func resolve(_ arguments: [String], live: Bool = false) -> ReplaySize? {
        if live { return .fullHD }
        guard arguments.count > 4, arguments[3] == "clip" else { return .hd }
        let sizes = arguments.dropFirst(5).filter { $0.hasPrefix("size=") }
        guard let option = sizes.first else { return .hd }
        guard sizes.count == 1 else { return nil }
        return ReplaySize(rawValue: String(option.dropFirst(5)))
    }

    var dimensions: CGSize {
        self == .hd ? CGSize(width: 1280, height: 720) : CGSize(width: 1920, height: 1080)
    }

    var pixelScale: CGFloat { dimensions.height / ReplaySize.hd.dimensions.height }
}

func runClip() -> Never {
    let startup = CACurrentMediaTime()
    let clip = ClipPaths.real(args[4])
    var opt: [String: String] = [:]
    for a in args.dropFirst(5) { let kv = a.split(separator: "=", maxSplits: 1).map(String.init); if kv.count == 2 { opt[kv[0]] = kv[1] } }
    // Schedule real Engine room switches at capture timestamps (seconds@directory).
    var roomSwitches: [(time: Double, directory: URL)] = []
    if let schedule = opt["roomSwitches"] {
        for entry in schedule.split(separator: ",") {
            let fields = entry.split(separator: "@", maxSplits: 1)
            guard fields.count == 2, let time = Double(fields[0]), time.isFinite,
                  time >= 0, time > (roomSwitches.last?.time ?? -1) else {
                print("clip: roomSwitches requires increasing seconds@directory entries"); exit(2)
            }
            roomSwitches.append((time, URL(fileURLWithPath: String(fields[1]))))
        }
    }
    let every = max(Double(opt["every"] ?? "") ?? 2, 0.1), pre = max(Int(opt["pre"] ?? "") ?? 120, 0), limit = Double(opt["max"] ?? "") ?? .infinity
    // Continue feeding the same timeline through a labelled crossing. Keep the usual
    // short room movie and occupancy window, and save lossless crossing evidence only.
    let crossing = Set((opt["crossing"] ?? "").split(separator:",").compactMap { Int($0) })
    let lastCrossing = crossing.max() ?? -1
    let dumps = Set((opt["dump"] ?? "").split(separator: ",").compactMap { Int($0) }), movieKind = opt["movie"] ?? "hevc"
    guard opt["frames"] == nil || opt["frames"] == "shown" || opt["frames"] == "all" else { print("clip: frames=shown or frames=all"); exit(2) }
    guard FileManager.default.fileExists(atPath: clip) else { print("clip: no such file \(clip)"); exit(2) }
    let side = (try? Data(contentsOf: URL(fileURLWithPath: clip).deletingPathExtension().appendingPathExtension("json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]

    // Privacy first, before one byte is written: a clip from the camera (or one whose origin is not known) leaves its pictures only in its out subfolder.
    let isPrivate = (side?["private"] as? Bool ?? true) || ClipPaths.privateRoot(of: clip) != nil
    if isPrivate {
        let root = ClipPaths.privateRoot(of: clip) ?? ClipPaths.repo().map { ClipPaths.real($0.appendingPathComponent(ClipPaths.directory).path) }
        guard let root, (ClipPaths.real(outDir) + "/").hasPrefix(root + "/out/") else {
            print("clip: REFUSED. This clip is private (the owner's face and home). Its frames may only be written under \(ClipPaths.privateRoot(of: clip) ?? "<repo>/" + ClipPaths.directory)/out/, not \(ClipPaths.real(outDir))."); exit(3)
        }
    }

    // The switches the app ran with, then the clock of that moment. What is given in the environment now wins.
    for (k, v) in (side?["env"] as? [String: String]) ?? [:] where getenv(k) == nil { setenv(k, v, 1) }
    let clock = side?["clock"] as? [String: Any]
    if getenv("HOUR") == nil, let h = clock?["hour"] as? Double { setenv("HOUR", String(h), 1) }
    if getenv("DATE") == nil, let d = clock?["date"] as? String { setenv("DATE", d, 1) }
    let env = ProcessInfo.processInfo.environment

    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let outURL = URL(fileURLWithPath: outDir), ext = CGRect(x: 0, y: 0, width: W, height: H)
    logLine("---- replay of \(clip) · \(isPrivate ? "PRIVATE" : "not private") · sidecar \(side == nil ? "missing" : "read") · HOUR \(env["HOUR"] ?? "now") DATE \(env["DATE"] ?? "today") · pre-roll \(pre)")

    let asset = AVURLAsset(url: URL(fileURLWithPath: clip))
    guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { print("clip: cannot read \(clip)"); exit(2) }
    let rout = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                                                      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true])
    rout.alwaysCopiesSampleData = false
    reader.add(rout)
    guard reader.startReading() else { print("clip: cannot decode \(clip): \(reader.error?.localizedDescription ?? "?")"); exit(2) }

    // the colour labels the camera's frames carried: put back on every decoded frame, so the engine reads the numbers as it did live
    let col = (side?["video"] as? [String: Any])?["color"] as? [String: Any]
    let space: CGColorSpace? = (col?["space"] as? String).flatMap { CGColorSpace(name: $0 as CFString) } ?? (col?["icc"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { CGColorSpace(iccData: $0 as CFData) }
    func label(_ pb: CVPixelBuffer) {
        guard let col else { return }                // no sidecar: the labels the decoder gave stay
        for k in [kCVImageBufferCGColorSpaceKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey, kCVImageBufferICCProfileKey, kCVImageBufferGammaLevelKey] { CVBufferRemoveAttachment(pb, k) }
        if let space { CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate) }
        for (k, name) in [(kCVImageBufferColorPrimariesKey, "primaries"), (kCVImageBufferTransferFunctionKey, "transfer"), (kCVImageBufferYCbCrMatrixKey, "matrix")] {
            if let v = col[name] as? String { CVBufferSetAttachment(pb, k, v as CFString, .shouldPropagate) }
        }
    }

    // the engine, set up as the app and Synth do
    let engineStart = CACurrentMediaTime()
    let engine = Engine()
    let engineReady = CACurrentMediaTime()
    engine.vcam.muted = true                         // a replay must never reach a call
    if opt["liveInput"] == "1" { Engine.prewarmVision(startedAt: startup) }
    let roomStart = CACurrentMediaTime()
    guard let st = Stage(dir: platesDir) else { print("clip: \(platesDir) is not a set"); exit(2) }
    let roomReady = CACurrentMediaTime()
    for name in StateMix.benchMeasures {
        guard let value = opt[name] else { continue }
        guard let number = Double(value), number.isFinite else {
            print("clip: invalid state override \(name)=\(value)"); exit(2)
        }
        _ = st.stateNumber(name, CGFloat(number))
    }
    // Select neutral materials under fixed white lights, independently of the tested room state.
    // This plate is diagnostic only. Its pixels never enter the composite.
    func materialReference(for st: Stage) -> CIImage? {
        guard opt["roomcheck"] == "1",
              let fixtures = RoomCatalog.metadata(in: URL(fileURLWithPath: st.directory))?["fixtures"] as? [[String: Any]],
              let add = addKernel else { return nil }
        let whiteNames = Set(fixtures.compactMap { $0["plate"] as? String == "white" ? $0["name"] as? String : nil })
        let lights = st.sx.fixtures.filter { whiteNames.contains($0.name) }
        guard lights.first != nil else { return nil }
        let extent = st.plateExtent
        let black = CIImage(color: .black).cropped(to: extent)
        var reference = black
        // An equal share of every declared white pass illuminates the survey from all
        // available directions, including fixtures switched off in the default recipe.
        for light in lights {
            guard let sum = add.apply(extent: extent, arguments: [reference, st.bgPlate(at: light.at), 1.0 / Double(lights.count)]) else { return nil }
            reference = sum
        }
        // Only the background plates were surveyed. A prop in front hides that material.
        for foreground in st.sx.fg.values {
            reference = black.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: reference, kCIInputMaskImageKey: foreground
            ])
        }
        return reference
    }
    var materialPlate = materialReference(for: st)
    engine.stage = st
    attachSplatRoom(st)
    var e2 = env; e2["MOGE_WAIT"] = "1"              // the model is loaded before the first frame, so every run is the same
    engine.configure(e2)

    // Union of all foreground positions in this replay. Ignore these cells when comparing room pixels.
    var occupied: CIImage?, firstOccupied: CIImage?
    var matteSeries = Data(), nativeSeries = Data()
    let compareNative = opt["objectcheck"] == "1"
    var measuringShown = false
    if opt["roomcheck"] == "1" {
        let bounds = CGRect(x: 0, y: 0, width: W / 16, height: ceil(H / 16))
        let pool = BufPool(Int(bounds.width), Int(bounds.height))
        st.onReplayMatte = { actual, native in
            if measuringShown {
                // Linear coverage, top row first. One byte per 8x8 camera cell.
                let scale=CGAffineTransform(scaleX:0.125,y:0.125)
                let reduced=actual.transformed(by:scale)
                let w=Int(W)/8, h=Int(H)/8
                var bytes=[UInt8](repeating:0,count:w*h)
                ciContext.render(reduced,toBitmap:&bytes,rowBytes:w,bounds:CGRect(x:0,y:0,width:w,height:h),
                                 format:.L8,colorSpace:nil)
                matteSeries.append(contentsOf:bytes)
                if compareNative {
                    ciContext.render(native.transformed(by:scale),toBitmap:&bytes,rowBytes:w,
                                     bounds:CGRect(x:0,y:0,width:w,height:h),format:.L8,colorSpace:nil)
                    nativeSeries.append(contentsOf:bytes)
                }
            }
            let matte = actual.applyingFilter("CIMaximumCompositing",parameters:[kCIInputBackgroundImageKey:native])
            let small = matte.applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 12 * pixelScale])
                .transformed(by: CGAffineTransform(scaleX: 1/16.0, y: 1/16.0)).cropped(to: bounds)
            if measuringShown, firstOccupied == nil { firstOccupied = pool.keep(small,bounds,nil) }
            let union = occupied.map { small.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? small
            occupied = pool.keep(union, bounds, nil)
        }
    }

    let probeFrames = Set((opt["probe"] ?? "").split(separator:",").compactMap { Int($0) })
    let tl = ClipTimeline(side)
    var replayStopAt = env["STOP_AT"].flatMap { Double($0) }
    let timeline = side?["timeline"] as? [String:Any]
    let captureTimeline = ClipTimeline(["timeline":["columns":timeline?["captureColumns"] ?? [],"rows":timeline?["captureRows"] ?? []]])

    let eng = side?["engine"] as? [String: Any], cam = side?["camera"] as? [String: Any]
    clipReplay = tl                                  // from here on the Mac's own lid, tilt and light sensors are never asked
    engine.useSensors = engine.useSensors && (eng?["useSensors"] as? Bool ?? false) && tl.count > 0
    if let l = cam?["lensHalf"] as? Double { engine.baseLensHalf = l }
    if let raw = cam?["deviceType"] as? String {
        engine.cameraType = AVCaptureDevice.DeviceType(rawValue: raw)
    }
    if let o = cam?["onLid"] as? Bool { engine.camOnLid = o }
    engine.configureCameraGeometry()
    let recordedStage = side?["stage"] as? [String:Any]
    let zoomOverride = env["ZOOM"]
    if let raw = zoomOverride {
        guard let value = Double(raw), value.isFinite else { print("ZOOM requires a finite number"); exit(2) }
        st.zoom = ManualZoom(value)
    } else if let recorded = recordedStage?["manualZoom"] as? Double {
        st.zoom = ManualZoom(recorded)
    }
    st.layerFraming = LayerFraming(room: recordedStage?["backgroundZoomAdjustment"] as? Double ?? 1,
                                  person: recordedStage?["personSize"] as? Double ?? 1)
    let overrideEV = opt["roomEV"].flatMap(Double.init)
    if opt["roomEV"] != nil && overrideEV?.isFinite != true {
        print("roomEV requires a finite number of stops"); exit(2)
    }
    let firstEV = overrideEV ?? recordedStage?["roomBrightnessEV"] as? Double ?? 0
    let firstAppliedEV = overrideEV ?? recordedStage?["appliedRoomBrightnessEV"] as? Double ?? firstEV
    st.roomExposure.reset(trimEV: firstEV, applied: firstAppliedEV)
    engine.cameraRefocuses = cam?["continuousFocus"] as? Bool ?? !engine.camOnLid
    engine.cameraName = cam?["name"] as? String ?? "clip"
    if let v = eng?["setOn"] as? Bool { engine.matched = v }
    if let v = eng?["lampTarget"] as? Double { engine.lampTarget = CGFloat(v); engine.lampK = CGFloat(v) }
    if let v = eng?["look3D"] as? Bool, v != st.look3D { engine.setLook3D(v, wait: true) { logLine($0) } }
    if let v = eng?["measured"] as? Bool, v != st.measured { engine.setMeasured(v, wait: true) { logLine($0) } }
    if let v = eng?["luxSlow"] as? Double { engine.luxSlow = v }
    // the engine does many things every n-th frame (light sensor every 30, face every 15 ...): start on the same count, so they fall on the same frames
    // Only the frames the live app built (it throws a frame away when two are already waiting): each of those has a row in the sidecar.
    let liveT = tl.times, onlyShown = (opt["frames"] ?? "shown") == "shown" && !liveT.isEmpty
    var c0 = -pre
    if tl.count > 0, let f = tl.first.count > 9 ? tl.first[9] : nil, let t = tl.first[0] { c0 = Int(f) - 1 - (onlyShown ? 0 : Int((t * 30).rounded())) - pre }
    engine.frameCount = ((c0 % 600) + 600) % 600

    let lock = NSLock(), save = DispatchQueue(label: "clip stills")
    struct Meta { let clip: Int, t: CMTime, raw: CVPixelBuffer?, still: Bool, dump: Bool }
    var meta: [Int: Meta] = [:], shown = 0, segs: [Double] = [], procs: [Double] = [], tiltOff = 0.0, tiltSeen = 0
    var crossingTimes: [Double] = []
    var roomWindowFace: Double?
    var trimAtProbe = [String: Double]()
    var fixtureLevelsAtProbe = [String: [String: Double]]()
    var materialViews = [String: CIImage]()
    var gpuTimes = [Double]()
    var visionTimes = [Double]()
    var latency = [Double]()
    var firstOutputAt: CFTimeInterval?
    var arrivals = [Int: CFTimeInterval]()
    let traceGPU = opt["gpuTrace"] == "1"
    if traceGPU {
        engine.onReplayGPU = { gpuTimes.append($0) }
        engine.onReplayVision = { ms, mask, quality in
            if visionTimes.isEmpty {
                logLine("clip: \(quality) \(CVPixelBufferGetWidth(mask))x\(CVPixelBufferGetHeight(mask)) format=\(CVPixelBufferGetPixelFormatType(mask)), output \(Int(W))x\(Int(H))")
            }
            visionTimes.append(ms)
        }
    }
    var opticsTrace = [[String: Any]]()
    if opt["opticsTrace"] == "1" {
        engine.onReplayOptics = { stage, time in
            opticsTrace.append(["t": time, "room": URL(fileURLWithPath: stage.directory).lastPathComponent,
                                "blur": stage.effectiveLensSoftness, "grain": stage.grainCalibration.rms,
                                "addedGrain": stage.grainCalibration.appliedRMS, "fit": stage.bandwidthTrace,
                                "daylightFit": stage.replayDaylightFit, "state": stage.toneOpening.reason])
        }
    }
    var lensBlur: [Double] = []
    var manualZoomScales: [Double] = []
    var viewFrames = [Int]()
    var lightTrace = [[Double]]()  // seconds, virtual seat gain and applied scene-linear white balance
    var sceneTrace = [[String:Any]]()
    if opt["poolLimit"] != nil, (Int(opt["poolLimit"] ?? "") ?? 0)<1 {
        print("poolLimit must be positive"); exit(2)
    }
    let diagnosticRecorder = opt["testRecord"] == "1" && isPrivate ? ClipRecorder(url:outURL.appendingPathComponent("recorded.mov"),isPrivate:true) : nil
    if let diagnosticRecorder { clipTap = diagnosticRecorder }
    let surfacePool = opt["poolLimit"].flatMap(Int.init).map { ReplaySurfacePool(limit:$0) }
    let realtimeInput = opt["liveInput"] == "1"
    engine.deterministicReplay = !realtimeInput
    let pendingSwitches = DispatchGroup()
    let clockedReplay = realtimeInput || opt["playout"] == "1"
    engine.cameraInbox.setActive(true)
    var zoomTrace = [[Double]]()
    var views = [[Double]]()  // capture time, projected pitch and roll at presentation
    var follow = [[Double]]() // per shown frame: the camera turn measured on the picture (pitch, roll; NaN: none), sensor aim (tilt, roll), window frames left, mover (0 still, 1 picture, 2 last turn kept, 3 sensors only), measure ms, share of the background that agreed, yaw, tiles, pull towards the sensors, sensors' pitch, trusted pitch, pitch found even when refused
    let movie = movieKind == "none" ? nil : ClipMovie(outURL.appendingPathComponent("composite.mov"), kind: movieKind)
    func rawImage(_ pb: CVPixelBuffer) -> CIImage {
        let raw = CIImage(cvPixelBuffer: pb)
        return raw.transformed(by: CaptureLens.frameTransform(from: raw.extent.size)).cropped(to: ext)
    }
    func jpeg(_ im: CIImage, _ name: String) { try? ciContext.writeJPEGRepresentation(of: im, to: outURL.appendingPathComponent(name), colorSpace: clipSRGB, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]) }
    func png(_ im: CIImage, _ name: String) { try? ciContext.writePNGRepresentation(of: im, to: outURL.appendingPathComponent(name), format: .RGBA8, colorSpace: clipSRGB, options: [:]) }
    engine.onTiming = { a, b, _ in
        lock.lock()
        segs.append(a)
        procs.append(b)
        if engine.presenter.crossingMilliseconds > 0 { crossingTimes.append(engine.presenter.crossingMilliseconds) }
        lock.unlock()
    }
    engine.onPresent = { pb, pts in                  // frames queue
        lock.lock()
        let m = meta.removeValue(forKey: Int(pts.value))
        if let start = arrivals.removeValue(forKey: Int(pts.value)) {
            latency.append((CACurrentMediaTime() - start) * 1000)
        }
        lock.unlock()
        guard let m, let st = engine.stage else { return }
        let done = CIImage(cvPixelBuffer: pb, options: [.colorSpace: clipSRGB])
        func pair(_ raw: CVPixelBuffer) -> CIImage { done.transformed(by: CGAffineTransform(translationX: W, y: 0)).composited(over: rawImage(raw)).cropped(to: CGRect(x: 0, y: 0, width: 2 * W, height: H)) }
        if m.clip < 0 { if let raw = m.raw { save.async { jpeg(pair(raw), "side-preroll.jpg") } }; return }
        lock.lock()
        if shown == 0 { firstOutputAt = CACurrentMediaTime() }
        shown += 1
        lock.unlock()
        let probe = probeFrames.contains(m.clip)
        if probe {
            trimAtProbe[String(m.clip)] = st.roomExposure.appliedEV
            var levels = [String: Double]()
            for fixture in st.sx.fixtures { levels[fixture.name] = Double(st.w[fixture.at]) }
            fixtureLevelsAtProbe[String(m.clip)] = levels
        }
        if opt["sceneTrace"] == "1" {
            sceneTrace.append(["frame": m.clip, "pts": m.t.seconds, "mix": st.sx.applied,
                               "mirrored": st.mirror, "steadyCheeks": st.roomMatch.exposureFace != nil,
                               "canMirror": st.permitsMirror, "windowSide": st.authoredKeyX,
                               "orientationLocked": engine.roomOrientation.locked, "yaw": engine.faceYaw as Any,
                               "levels": st.w.map { Double($0) }, "side": st.sx.direction.accepted as Any,
                               "windowShade": st.sx.windowShade, "lateralOpening": st.toneOpening.lateralOpening,
                               "cheek": st.roomMatch.face?.luminance as Any, "cheekSide": st.roomMatch.face?.side as Any,
                               "faceEV": st.roomExposure.faceEV, "targetEV": st.roomExposure.targetEV,
                               "lux": st.sx.lux as Any, "kelvin": st.sx.roomK as Any])
        }
        diagnosticRecorder?.sample(engine, pts)
        if opt["framingTrace"] == "1" {
            zoomTrace.append([Double(m.clip),m.t.seconds,st.framing.scale,st.framing.dx,st.framing.dy,st.framing.halfAngle(st.viewHalf),engine.calib.fw,engine.calib.dist])
        }
        viewFrames.append(m.clip)
        // Legacy fit at presentation. opticsTrace captures the effective radius at composition.
        lensBlur.append(st.lens.softness)
        manualZoomScales.append(st.zoom.scale)
        let gain = st.roomBalance
        lightTrace.append([m.t.seconds, st.roomExposure.seatGain, Double(gain.x), Double(gain.y), Double(gain.z)])
        views.append([CMTimeGetSeconds(m.t),Double(st.tiltNow),Double(st.rollNow)])
        follow.append([st.shake.turn?.x ?? .nan, st.shake.turn?.z ?? .nan, Double(st.tilt), Double(st.roll), Double(st.shake.openLeft), Double(st.shake.how), st.shake.lastMs, st.shake.lastSupport, st.shake.turn?.y ?? .nan, Double(st.shake.lastTiles), Double(st.shake.pull), Double(st.shake.sensorPitch), Double(st.shake.trusted ?? .nan), st.shake.rawTurn?.x ?? .nan])
        if let was = tl.v("setTilt") { tiltOff = max(tiltOff, abs(was - Double(st.tilt))); tiltSeen += 1 }      // does the set camera stand where it stood live?
        if CMTimeGetSeconds(m.t) <= limit {
            movie?.append(pb, m.t)
            roomWindowFace = st.faceLum
        }
        guard let raw = m.raw else { return }
        let s = String(format: "%05.1fs", CMTimeGetSeconds(m.t))
        let material = (m.still || probe) && !st.useSplat ? materialPlate.map { plate in
            let crop = st.roomCrop
            let shift = CGAffineTransform(translationX: st.shake.drawn.x * crop.a, y: st.shake.drawn.y * crop.a)
            return st.view(plate, sensor: st.roomSensorTransform.concatenating(crop))
                .transformed(by: shift).cropped(to: ext)
        } : nil
        if let material {
            if m.still { materialViews["material-side-\(s).png"] = material }
            if probe { materialViews[String(format: "probe-%04d-white-lights.png", m.clip)] = material }
        }
        save.async {
            if m.still { jpeg(done.cropped(to: ext), "still-\(s).jpg"); jpeg(pair(raw), "side-\(s).jpg") }
            if m.dump { png(rawImage(raw).cropped(to: ext), String(format: "raw-%04d.png", m.clip)); png(done.cropped(to: ext), String(format: "out-%04d.png", m.clip)) }
        }
    }

    DispatchQueue(label: "clip feeder").async {
        var n = 0, preDone = false
        var poolClock: Double?
        var firstInputAt: CFTimeInterval?
        var inboxDisplacedFrames = [Int](), inboxPacedFrames = [Int]()
        // Pre-roll has no capture clock. Backpressure keeps a burst of warm-up
        // frames from displacing each other in the live camera inbox.
        func feed(_ pb: CVPixelBuffer, _ m: Meta) {
            let liveFrame = realtimeInput && m.clip >= 0
            if !liveFrame { engine.waitForReplaySlot() }
            if clockedReplay || (surfacePool != nil && opt["poolClock"] == "1"), m.clip >= 0 {
                if poolClock == nil {
                    poolClock = CACurrentMediaTime() - m.t.seconds
                    if clockedReplay {
                        engine.queue.sync {
                            engine.clockedOutput = true
                            engine.playout.consumers(preview: true, reader: false)
                        }
                    }
                }
                let remaining=(poolClock ?? 0)+m.t.seconds-CACurrentMediaTime()
                if remaining>0 { Thread.sleep(forTimeInterval:remaining) }
            }
            let secs = max(CMTimeGetSeconds(m.t), 0)
            while m.clip >= 0, let change = roomSwitches.first, secs >= change.time {
                // At camera speed the current room stays on screen while the
                // next one loads. Only offline comparisons need an exact cut.
                if !realtimeInput {
                    engine.cameraInbox.flush()
                    engine.queue.sync {}
                    engine.awaitingOutput.wait()
                }
                pendingSwitches.enter()
                engine.switchRoom(to: change.directory) { ok in
                    guard ok else { print("clip: room switch failed at \(secs) s"); exit(2) }
                    if let active = engine.stage {
                        active.onReplayMatte = st.onReplayMatte
                        materialPlate = materialReference(for: active)
                    }
                    pendingSwitches.leave()
                }
                if !realtimeInput { pendingSwitches.wait() }
                roomSwitches.removeFirst()
            }
            engine.queue.async {
                guard let st = engine.stage else { return }
                tl.now = secs
                // Synthetic run-in must not consume a recorded in-flight manual adjustment.
                if m.clip == 0 { st.roomExposure.restoreEV(firstEV, applied: firstAppliedEV) }
                if zoomOverride == nil, m.clip >= 0, let zoom = tl.v("manualZoom"), zoom != st.zoom.scale {
                    st.zoom = ManualZoom(zoom)
                }
                if m.clip >= 0, let room = tl.v("backgroundZoomAdjustment"), let person = tl.v("personSize") {
                    st.layerFraming = LayerFraming(room: room, person: person)
                }
                if overrideEV == nil, m.clip >= 0, let ev=tl.v("roomBrightnessEV") {
                    st.roomExposure.requestEV(ev)
                }
                if !probeFrames.isEmpty || !crossing.isEmpty {
                    st.replayProbe = (probeFrames.contains(m.clip) || crossing.contains(m.clip)) ? { name, image in
                        if !probeFrames.contains(m.clip) && name != "matte" && name != "finished-room" { return }
                        if name == "plates", opt["radiance"] == "1" {
                            try? ciContext.writeTIFFRepresentation(of:image,to:outURL.appendingPathComponent(String(format:"radiance-%04d.tif",m.clip)),
                                                                 format:.RGBAh,colorSpace:linearSpace,options:[:])
                        }
                        png(image, String(format:"probe-%04d-%@.png", m.clip,name))
                    } : nil
                }
            }      // queued before this frame's build, so the sensors answer for this frame
            let source: CVPixelBuffer
            if let surfacePool { guard let owned=surfacePool.acquire(pb) else { return }; source=owned } else { source=pb }
            let stamp = m.clip < 0 ? CMTime(value:Int64(n-pre),timescale:30) : CMTimeConvertScale(m.t,timescale:1_000_000,method:.default)
            let capturePTS = CMTimeConvertScale(stamp,timescale:1_000_000,method:.default)
            lock.lock()
            meta[Int(capturePTS.value)] = m
            if traceGPU { arrivals[Int(capturePTS.value)] = CACurrentMediaTime() }
            lock.unlock()
            var fmt: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: source, formatDescriptionOut: &fmt)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: capturePTS, decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            if let fmt { CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: source, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb) }
            n += 1
            if let sb {
                captureTimeline.now = secs + ((captureTimeline.first.first ?? nil) ?? 0)
                if let rowTime = captureTimeline.v("t"), abs(captureTimeline.now-rowTime) <= 0.001 {
                    CameraExposure.restore(on: sb, value: captureTimeline.v)
                }
                if let rowTime = captureTimeline.v("t"), abs(captureTimeline.now-rowTime) <= 0.001, let z = captureTimeline.v("zoom"), z.isFinite, z > 0 {
                    CameraFraming(scale:z,dx:captureTimeline.v("principalShiftX") ?? 0,dy:captureTimeline.v("principalShiftY") ?? 0)
                        .attach(to:sb,focal:captureTimeline.v("framingFocal"))
                    if diagnosticRecorder != nil {
                        let effects = ["portrait","studioLight","backgroundReplacement"].compactMap { captureTimeline.v($0).map { $0 == 0 ? 0 : 1 } }
                        if effects.count == 3 { CMSetAttachment(sb,key:CameraFraming.effectsKey,value:effects as CFArray,attachmentMode:kCMAttachmentMode_ShouldNotPropagate) }
                    }
                }
                // A joined clip: the camera stopped here and came back somewhere else (STOP_AT, seconds into the movie).
                if let at = replayStopAt, secs >= at {
                    replayStopAt = nil
                    engine.cameraInbox.flush()
                    engine.queue.sync { engine.replayCameraStop() }
                }
                if liveFrame && firstInputAt == nil { firstInputAt = CACurrentMediaTime() }
                if let droppedPTS = engine.camQueue.sync(execute: { engine.receiveCameraFrame(sb) }) {
                    lock.lock()
                    let dropped = meta.removeValue(forKey: Int(droppedPTS.value))
                    lock.unlock()
                    if liveFrame, let dropped, dropped.clip >= 0 {
                        // The inbox returns the offered frame's PTS when pacing rejects it.
                        if dropped.clip == m.clip {
                            inboxPacedFrames.append(dropped.clip)
                        } else {
                            inboxDisplacedFrames.append(dropped.clip)
                        }
                    }
                }
                if !liveFrame { engine.cameraInbox.flush() }
                if !realtimeInput, !clockedReplay, opt["opticsTrace"] == "1" {
                    let readings = engine.queue.sync { engine.stage?.pendingBandwidthReadings }
                    readings?.wait()
                }
                if MetalRoomOutput.requested && (m.dump || !probeFrames.isEmpty) {
                    engine.queue.sync {}
                    engine.awaitingOutput.wait()
                }
            }
        }
        var k = 0, fed = 0, li = 0, base = CMTime.invalid, nextStill = 0.0, clipSecs = 0.0, tStart = CACurrentMediaTime(), tClip = 0.0
        // The next frame is decoded while this one is cut out: reading the movie then costs the replay no time of its own.
        let decode = DispatchQueue(label: "clip decode")
        func next() -> CMSampleBuffer? { reader.status == .reading ? rout.copyNextSampleBuffer() : nil }
        var ahead = next()
        while let sb = ahead {
            let waitNext = DispatchGroup(); var nx: CMSampleBuffer?
            decode.async(group: waitNext) { nx = next() }
            defer { waitNext.wait(); ahead = nx }
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            label(pb)
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            if onlyShown {                            // a frame the live app did not build: not built here either (but counted, so frame numbers stay the clip's)
                let s = base.isValid ? CMTimeGetSeconds(pts - base) : 0
                while li < liveT.count, liveT[li] < s - 0.008 { li += 1 }
                if !(li < liveT.count && abs(liveT[li] - s) <= 0.008) { if !base.isValid { base = pts }; k += 1; continue }
            }
            if !preDone {
                if !base.isValid { base = pts }
                preDone = true
                // Warm up ANE near-field depth before pre-roll so held-object rescue is hot at frame 0.
                engine.foregroundRescue.warmUp()
                // run-in: the first frame held, so the set is fitted (about 3 s) and the exposure has settled before the clip starts
                for i in 0..<pre { feed(pb, Meta(clip: -1, t: .zero, raw: i == pre - 1 ? pb : nil, still: false, dump: false)) }
                if realtimeInput && pre > 0 {
                    // Submit the final warm-up composite before waiting for it.
                    // The completion runs on engine.queue, so wait on the feeder.
                    engine.queue.sync {}
                    engine.awaitingOutput.wait()
                    save.sync {}
                }
                // Default to a call. previewOrientation=1 with pre=0 exercises a cold preview.
                engine.queue.sync {
                    if realtimeInput && pre > 0 {
                        segs.removeAll()
                        procs.removeAll()
                        crossingTimes.removeAll()
                        gpuTimes.removeAll()
                        visionTimes.removeAll()
                        latency.removeAll()
                        opticsTrace.removeAll()
                    }
                    if pre == 0 && opt["previewOrientation"] == "1" {
                        engine.virtualReaders = false
                    } else {
                        engine.roomOrientation.lock()
                        engine.stage?.applyOrientation(engine.roomOrientation)
                    }
                    engine.foregroundRescue.resetFrameTelemetry()
                    if opt["roomcheck"] == "1" { measuringShown = true }
                }
                tClip = CACurrentMediaTime()
            }
            let t = pts - base, secs = CMTimeGetSeconds(t)
            if secs > limit && k > lastCrossing { break }
            if secs > limit && nextStill.isFinite {
                engine.queue.sync { engine.stage?.onReplayMatte = nil; st.onReplayMatte = nil }
                nextStill = .infinity
            }
            let still = secs + 0.0005 >= nextStill; if still { nextStill = ((secs + 0.0005) / every).rounded(.down) * every + every }
            let dump = dumps.contains(k) || crossing.contains(k)
            feed(pb, Meta(clip: k, t: t, raw: still || dump ? pb : nil, still: still, dump: dump))
            k += 1; fed += 1; clipSecs = secs + 1.0 / 30
        }
        if !preDone { tClip = CACurrentMediaTime(); tStart = tClip }
        engine.camQueue.sync {}; engine.cameraInbox.flush(); engine.queue.sync {}
        if MetalRoomOutput.requested { engine.awaitingOutput.wait() }
        let wall = CACurrentMediaTime() - tClip, wallAll = CACurrentMediaTime() - tStart
        pendingSwitches.wait()
        engine.snapQueue.sync {}; save.sync {}
        movie?.finish()
        // Render the diagnostic references after Vision and the timed replay have finished.
        for (name, image) in materialViews { autoreleasepool { png(image, name) } }
        if let diagnosticRecorder {
            clipTap = nil
            let finished = DispatchSemaphore(value:0)
            diagnosticRecorder.finish { _, summary in logLine(summary); finished.signal() }
            finished.wait()
        }
        if !zoomTrace.isEmpty, let data = try? JSONSerialization.data(withJSONObject:zoomTrace) { try? data.write(to:outURL.appendingPathComponent("framing-trace.json")) }
        if !matteSeries.isEmpty { try? matteSeries.write(to:outURL.appendingPathComponent("matte-\(Int(W)/8)x\(Int(H)/8).bin")) }
        if !nativeSeries.isEmpty { try? nativeSeries.write(to:outURL.appendingPathComponent("apple-\(Int(W)/8)x\(Int(H)/8).bin")) }
        if let occupied { png(occupied, "foreground.png") }
        if let firstOccupied { png(firstOccupied, "first-foreground.png") }

        func stat(_ a: [Double]) -> [String: Any] {
            let s = a.sorted(); guard !s.isEmpty else { return [:] }
            return ["median": jn(s[s.count / 2]), "p95": jn(s[min(Int(Double(s.count) * 0.95), s.count - 1)]), "worst": jn(s[s.count - 1])]
        }
        var res: [String: Any] = [:]
        engine.queue.sync {
            guard let st = engine.stage else { return }
            let c = engine.calib
            res = ["fixture_levels_at_probe": fixtureLevelsAtProbe, "room_brightness_ev_at_probe": trimAtProbe, "photometry_check_version": 1, "clip": clip, "private": isPrivate, "sidecar": side != nil, "frames_in_clip": k, "frames_fed": fed, "frames": onlyShown ? "shown (only the frames the live app built)" : "all", "frames_shown": shown, "lost_at_compose": engine.dropped, "pre_roll_frames": pre, "camera_light":lightTrace, "sceneTrace":sceneTrace, "pool_refusals":surfacePool?.refusals ?? 0, "views": views, "follow": follow.map { $0.map { $0.isFinite ? $0 : -999 } }, "lens_blur_px": lensBlur, "manual_zoom": manualZoomScales, "view_frames": viewFrames,
                   "clip_seconds": jn(clipSecs), "wall_seconds": jn(wall), "wall_seconds_with_pre_roll": jn(wallAll), "times_real_time": jn(clipSecs / max(wall, 0.001)),
                   "cut_out_ms": stat(segs), "compose_ms": stat(procs), "crossing_ms": stat(crossingTimes), "crossing_frames": crossingTimes.count, "view_half": Double(st.viewHalf), "room_drop": Double(st.framingDrop), "movie_frames": movie?.frames ?? 0, "sensors_replayed": engine.useSensors, "sensor_rows": tl.count,
                   "hour": env["HOUR"] ?? "now", "date": env["DATE"] ?? "today", "mode": engine.modeText,
                   "set_camera_worst_difference_from_live_degrees": tiltSeen > 0 ? jn(tiltOff) : NSNull(),
                   "camera_face_luminance": jn(roomWindowFace),
                   "calibration_at_end": ["dist": jn(c.dist), "tilt": jn(c.tilt), "side": jn(c.side), "mirrored": c.mirrored, "setTilt": jn(st.tiltNow), "fw": jn(c.fw)] as [String: Any],
                   "calibration_live_at_start": side?["calibration"] ?? NSNull()]
        }
        if traceGPU {
            res["metal_gpu_ms"] = gpuTimes
            res["vision_request_ms"] = visionTimes
            res["input_to_output_ms"] = latency
        }
        if realtimeInput {
            res["startup_to_engine_ms"] = (engineStart - startup) * 1000
            res["engine_init_ms"] = (engineReady - engineStart) * 1000
            res["room_init_ms"] = (roomReady - roomStart) * 1000
            res["startup_to_first_output_ms"] = jn(firstOutputAt.map { ($0 - startup) * 1000 })
            res["startup_to_first_input_ms"] = jn(firstInputAt.map { ($0 - startup) * 1000 })
            res["lost_at_inbox"] = inboxDisplacedFrames.count
            res["inbox_displaced_frames"] = inboxDisplacedFrames
            res["inbox_paced_frames"] = inboxPacedFrames
        }
        if !opticsTrace.isEmpty { res["opticsTrace"] = opticsTrace }
        let depthTelemetry = engine.foregroundRescue.depthTelemetry().jsonDictionary()
        for (k, v) in depthTelemetry { res[k] = v }
        engine.foregroundRescue.logTelemetrySummary()
        let js = (try? JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        try? js.write(to: outURL.appendingPathComponent("replay.json"))
        print(String(data: js, encoding: .utf8) ?? "")
        logLine(String(format: "---- replay done: %d of %d frames shown (%d in the clip), %.1f s of clip in %.1f s (%.2f x real time)", shown, fed, k, clipSecs, wall, clipSecs / max(wall, 0.001)))
        if let missing = roomSwitches.first {
            print("clip: replay ended before scheduled switch at \(missing.time) s"); exit(2)
        }
        exit(shown > 0 ? 0 : 1)
    }
    dispatchMain()
}
