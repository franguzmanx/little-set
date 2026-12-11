// Which camera the app reads: the Mac's own, an iPhone (Continuity Camera) or any other one plugged in. Menu "Cámara", or key V for the next one.
// The choice is remembered. When the chosen camera goes away (the iPhone leaves), the Mac's own camera takes over, and the chosen one
// comes back by itself when it returns. After every change the app calibrates again: another lens, another place, another light.
//
// An iPhone only shows up when the app's Info.plist has NSCameraUseContinuityCameraDeviceType = true (it does, in build/LiveSplat.app).
// Capture intrinsics give the lens angle when available. Until then use the nominal camera view.
import AppKit
import AVFoundation

extension Engine {
    static let cameraKey = "camera"
    /// Real cameras only: never our own virtual camera (also under its old development name "AI Background"), and not the iPhone's desk view.
    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external], mediaType: .video, position: .unspecified).devices
            .filter { !$0.localizedName.contains(VirtualCam.deviceName) && $0.localizedName != "AI Background" && !$0.isSuspended }
    }
    static func kind(_ d: AVCaptureDevice) -> String { d.deviceType == .continuityCamera ? "iPhone" : (d.deviceType == .builtInWideAngleCamera ? "Mac" : "externa") }

    /// The capture session owns the selected input. A disconnected or suspended
    /// device can remain attached while the user chooses another camera.
    var selectedCamera: AVCaptureDevice? {
        guard !cameraID.isEmpty, let input = session.inputs.first as? AVCaptureDeviceInput,
              input.device.uniqueID == cameraID, input.device.isConnected, !input.device.isSuspended else { return nil }
        return input.device
    }

    /// The camera to start with: the remembered one if it is there, else the Mac's own, else any.
    func preferredCamera() -> AVCaptureDevice? {
        let all = Engine.cameras(), want = UserDefaults.standard.string(forKey: Engine.cameraKey)
        return all.first { $0.uniqueID == want } ?? all.first { $0.deviceType == .builtInWideAngleCamera } ?? all.first
    }

    /// Switch to this camera. Call on the frames queue. remember: false when the app falls back by itself (the choice is kept for later).
    @discardableResult func useCamera(_ cam: AVCaptureDevice, remember: Bool = true) -> Bool {
        guard cam.uniqueID != cameraID else { return true }
        guard let input = try? AVCaptureDeviceInput(device: cam) else { logLine("camera: cannot open \(cam.localizedName)"); return false }
        cameraInbox.setActive(false)
        session.beginConfiguration()
        let old = session.inputs
        for i in old { session.removeInput(i) }
        guard session.canAddInput(input) else {
            for i in old where session.canAddInput(i) { session.addInput(i) }
            session.commitConfiguration(); cameraInbox.setActive(session.isRunning); logLine("camera: \(cam.localizedName) refused"); return false
        }
        session.addInput(input)
        if !session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .high } else { session.sessionPreset = .hd1280x720 }
        session.commitConfiguration()
        SystemEffects.shared.follow()      // another camera: Center Stage support and the effects to watch change
        playout.reset()
        cameraInbox.setActive(session.isRunning)
        cameraID = cam.uniqueID; cameraName = cam.localizedName; setLens(cam)
        holdFrameRate(cam)
        updateCaptureDemand()
        if remember { UserDefaults.standard.set(cam.uniqueID, forKey: Engine.cameraKey) }
        // a new camera is a new lens, place and light: measure everything again
        presenter = PresenterMatte()
        if virtualReaders != true {
            roomOrientation = RoomOrientation()
            stage?.mirror = false
        }
        lightAtPause = nil
        calib = Calib()
        calN = 0; calibrating = true
        lastMatte = nil; lastSmall = nil
        lastMatteBuffer = nil; lastSmallBuffer = nil; lastMatteBottomUp = false
        logLine("camera: now \(cam.localizedName) (\(Engine.kind(cam)))")
        return true
    }

    func setLens(_ cam: AVCaptureDevice) {
        cameraType = cam.deviceType
        camOnLid = cam.deviceType == .builtInWideAngleCamera
        cameraRefocuses = cam.focusMode == .continuousAutoFocus
        baseLensHalf = CaptureLens.nominalHalf
        configureCameraGeometry()
        logLine("camera focus: " + (cameraRefocuses ? "continuous" : "fixed"))
        logLine("camera projection: nominal camera view until capture intrinsics arrive; tilt from " + (camOnLid ? "lid" : "fixed level view"))
    }

    /// Cameras come and go (an iPhone walks away, a webcam is plugged in): keep a picture on screen and honour the remembered choice.
    func watchCameras(changed: @escaping (String) -> Void) {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] n in
            guard let self, let d = n.object as? AVCaptureDevice else { return }
            self.queue.async {
                guard d.uniqueID == self.cameraID else { return }
                self.playout.reset()
                self.cameraID = ""
                if let c = Engine.cameras().first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? Engine.cameras().first, self.useCamera(c, remember: false) { changed("cámara: \(d.localizedName) se fue, sigo con \(c.localizedName)") }
                else { changed("cámara: \(d.localizedName) se fue y no hay otra") }
            }
        }
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] n in
            guard let self, let d = n.object as? AVCaptureDevice, d.hasMediaType(.video) else { return }
            self.queue.async {
                if d.uniqueID == UserDefaults.standard.string(forKey: Engine.cameraKey), Engine.cameras().contains(where: { $0.uniqueID == d.uniqueID }), self.useCamera(d) { changed("cámara: volvió \(d.localizedName)") }
            }
        }
    }

    /// V: the next camera in the list.
    func nextCamera(say: @escaping (String) -> Void) {
        let all = Engine.cameras(); guard all.count > 1 else { say("cámara: solo hay una (\(cameraName))"); return }
        let i = all.firstIndex { $0.uniqueID == cameraID } ?? -1, c = all[(i + 1) % all.count]
        say(useCamera(c) ? "cámara: \(c.localizedName) (\(Engine.kind(c)))" : "cámara: no pude abrir \(c.localizedName)")
    }
}

/// The "Cámara" menu. It is built again each time it opens, so it always shows what is connected now.
final class CameraMenu: NSObject, NSMenuDelegate {
    let engine: Engine, say: (String) -> Void
    init(engine: Engine, say: @escaping (String) -> Void) { self.engine = engine; self.say = say }

    func install() {
        let main = NSApp.mainMenu ?? NSMenu()
        if main.items.isEmpty {                      // the app had no menu bar of its own
            let appItem = NSMenuItem(), appMenu = NSMenu()
            appMenu.addItem(withTitle: "Salir", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            appItem.submenu = appMenu; main.addItem(appItem)
        }
        let item = NSMenuItem(), menu = NSMenu(title: "Cámara")
        menu.delegate = self; item.submenu = menu; main.addItem(item)
        NSApp.mainMenu = main
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let all = Engine.cameras()
        if all.isEmpty { menu.addItem(withTitle: "No hay cámaras", action: nil, keyEquivalent: ""); return }
        for c in all {
            let it = NSMenuItem(title: "\(c.localizedName)  ·  \(Engine.kind(c))", action: #selector(pick(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = c.uniqueID; it.state = c.uniqueID == engine.cameraID ? .on : .off
            menu.addItem(it)
        }
    }
    @objc func pick(_ s: NSMenuItem) {
        guard let id = s.representedObject as? String, let c = Engine.cameras().first(where: { $0.uniqueID == id }) else { return }
        engine.queue.async { let ok = self.engine.useCamera(c); self.say(ok ? "cámara: \(c.localizedName) (\(Engine.kind(c)))" : "cámara: no pude abrir \(c.localizedName)") }
    }
}

/// `LiveSplat <set> <out> cameras`: list what the app can read, without opening any camera.
func runCameraList() -> Never {
    let all = Engine.cameras()
    print(all.isEmpty ? "no cameras" : all.map { "\(Engine.kind($0)): \($0.deviceType.rawValue) · 720p \($0.supportsSessionPreset(.hd1280x720))" }.joined(separator:"\n"))
    print("remembered choice: \(UserDefaults.standard.string(forKey: Engine.cameraKey) == nil ? "none" : "yes")")
    exit(0)
}

extension Engine {
    func configureCameraGeometry() {
        resetNotice()
        lidHeld = 0; lidRaw = 0; lidMoving = 0
        guard let st = stage else { return }
        // The plate centre is its render pitch. A camera without a pose starts level.
        // A lid reading replaces this initial pose before presenting the frame.
        let level = min(max(CGFloat.zero, st.tiltRange.lowerBound), st.tiltRange.upperBound)
        st.tilt = level; st.tiltNow = level; st.roll = 0; st.rollNow = 0
        st.discardCaptureReadings()
        st.lens.selectCamera(cameraID)
        st.zoom = ManualZoom(ManualZoom.saved(for: cameraID), focus: ManualZoom.savedFocus(for: cameraID))
        st.roomExposure.reset(trimEV: RoomBrightnessPreference.read(cameraID: cameraID))
        st.faceLum = nil
        st.sx.resetCamera()
        st.nextMetadataTime = -.infinity; st.capturePhoto = CapturePhotometry(); st.measuredFX=nil
        st.captureInterval = 0
        st.lastCaptureTime = nil
        st.nextLightTime = -.infinity
        st.lidAngle = 0; st.lidRef = 0
        st.framing = .neutral
        st.cameraHalf = CGFloat(lensHalf)
    }
}

extension Stage {
    // Compare corresponding sensor rays between frames, even when a crop moves
    // during a lid turn. The masked border was never captured.
    func updateFramedMotion(frame: CIImage, mask: CIImage, tag: Int, baseHalf: Double,
                            smallBuffer: CVPixelBuffer? = nil, matteBuffer: CVPixelBuffer? = nil,
                            flipped: Bool = false, matteCommandBuffer: MTLCommandBuffer? = nil) {
        guard framing != .neutral && (shake.enabled || shake.follow) else {
            shake.update(frame: frame, mask: mask, tag: tag, half: cameraHalf,
                         smallBuffer: smallBuffer, matteBuffer: matteBuffer,
                         flipped: flipped, matteCommandBuffer: matteCommandBuffer)
            return
        }
        if let cb = matteCommandBuffer, cb.status != .completed { cb.waitUntilCompleted() }
        let viewport = CGRect(x:0,y:0,width:W,height:H)
        let inverse = framing.transform(width:W,height:H).inverted()
        let valid = mask.cropped(to:viewport).transformed(by:inverse)
        let excluded = valid.composited(over:CIImage(color:.white)).cropped(to:viewport)
        shake.update(frame:frame.transformed(by:inverse).cropped(to:viewport),mask:excluded,tag:tag,half:baseHalf)
    }
}

/// In the dark the camera lengthens its exposure and drops to about 17 frames a second (measured 25 Nov 2026, 0 lux):
/// every move then shows in steps. Ask for a fixed 30. The picture may come darker or noisier; it stays fluid.
/// Only when the camera's format offers 30; otherwise it is left as it is.
func holdFrameRate(_ cam: AVCaptureDevice) {
    let frame = CMTime(value: 1, timescale: 30)
    guard cam.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameDuration <= frame && frame <= $0.maxFrameDuration }),
          (try? cam.lockForConfiguration()) != nil else { logLine("camera rate: \(cam.localizedName) left as it is"); return }
    cam.activeVideoMinFrameDuration = frame; cam.activeVideoMaxFrameDuration = frame
    cam.unlockForConfiguration()
    logLine("camera rate: \(cam.localizedName) held at 30 a second")
}
