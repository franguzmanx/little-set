// The product window, ported from the approved shell mock (experiments/app-ui/shell): the live picture fills the window under a hidden
// title bar, and Liquid Glass controls float over it: room thumbnails on the left, adjustments, the camera menu and a green on/off button on the right,
// a notice in a capsule at the top. The middle stays free for the person. Settings (ShellSettings.swift), the menus and the menu bar
// extra (ShellMenus.swift) use the same model.
//
// BENCH=1 (or a set without a 3D stage) keeps the development window as it was: status line, calibration map, key hints in the title.
// SHOT=<png> is the capture mode at the end of this file: no camera, a generated person, one picture of the window, exit.
// UI_SHOT=<png> is the off-screen interface capture (ShellShot.swift): a still picture, no engine, nothing on screen.
import AppKit
import ImageIO
import SwiftUI
import AVFoundation
import CoreImage
import ServiceManagement

/// The name the user sees. The bundle keeps its development identifier.
let appDisplayName = "Little Set"

/// The real window, unless the bench is asked for. Only a 3D set (bg_key.exr or bg_key.heic) has a product window.
let productUI = ProcessInfo.processInfo.environment["BENCH"] != "1" && RoomCatalog.plateURL(named: "bg_key", in: URL(fileURLWithPath: platesDir)) != nil

struct CameraChoice: Identifiable, Equatable {
    let id: String, name: String, symbol: String
    init(id: String, name: String, symbol: String) { self.id = id; self.name = name; self.symbol = symbol }
    init(_ d: AVCaptureDevice) {
        id = d.uniqueID; name = d.localizedName
        symbol = d.deviceType == .continuityCamera ? "iphone" : (d.deviceType == .builtInWideAngleCamera ? "laptopcomputer" : "web.camera")
    }
}

// MARK: Rooms

extension RoomCatalog {
    /// The set's own render cut to 16:9: 65% of its width, centred, with its middle at 60% of the height (the
    /// furniture sits in the lower part of a set render). The same rule for every set; nil when the set has no beauty.png.
    static func picture(for room: RoomInfo, thumbnail: Bool = true) -> NSImage? {
        guard let dir = room.directory,
              let url = RoomCatalog.beautyURL(in: dir),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let src = thumbnail ? CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
        ] as CFDictionary) : CGImageSourceCreateImageAtIndex(source, 0, nil)
        guard let src else { return nil }
        let W = CGFloat(src.width), H = CGFloat(src.height)
        let w = (W * 0.65).rounded(), h = min((w * 9 / 16).rounded(), H)
        let y = min(max(H * 0.6 - h / 2, 0), H - h)
        guard let cut = src.cropping(to: CGRect(x: ((W - w) / 2).rounded(), y: y.rounded(), width: w, height: h)) else { return nil }
        return NSImage(cgImage: cut, size: NSSize(width: cut.width, height: cut.height))
    }
}

// MARK: Model

/// What the window, Settings, the menus and the menu bar extra show. Lives on the main thread; the engine is asked and told on its
/// own queue. engine is nil in the interface capture (ShellShot.swift), which sets its values by hand.
@Observable final class AppUIModel {
    var cameras: [CameraChoice] = []
    var current: String = ""                  // the camera shown as chosen
    var engineCamera: String = ""             // the camera the engine reads now ("" before it starts)
    var zoom = 1.0
    var hidePeopleBehind: Bool {
        didSet {
            guard hidePeopleBehind != oldValue, !readOnly else { return }
            let v = hidePeopleBehind
            defaults.set(v, forKey: Engine.hideOthersKey)
            engine?.queue.async { [weak self] in self?.engine?.hidesOthers = v }
        }
    }
    var on = true
    var notice: Notice? = nil
    var controlsVisible = true                // View > Hide Controls: the owner's choice
    var idle = false                          // the pointer has rested (or left the window): the controls fade until it moves
    var cameraAccess: AVAuthorizationStatus = .notDetermined
    var callCamera: VirtualCam.Setup = .notInstalled          // Settings: what the camera extension reports
    var callCameraLive = false
    var callCameraUsedOnce = false
    var callHintDismissed = false
    var openAtLoginEnabled = false
    var loginOfferDismissed = false
    var staleCallApps: [String] = []                          // running browsers/call apps launched before camera activated
    var staleHintDismissed = false
    static let callHintDismissedKey = "callCameraHintDismissed"
    static let staleHintDismissedAtKey = "staleCallAppsDismissedAt"
    static let loginOfferDismissedKey = "loginOfferDismissed"
    static let mirrorPreviewKey = "mirrorPreview"
    @ObservationIgnored private var appObservers: [NSObjectProtocol] = []
    var showInMenuBar: Bool { didSet { defaults.set(showInMenuBar, forKey: "showInMenuBar"); onMenuBarChange?(showInMenuBar) } }
    var mirrorPreview: Bool { didSet { guard mirrorPreview != oldValue else { return }; defaults.set(mirrorPreview, forKey: Self.mirrorPreviewKey); onMirrorPreviewChange?(mirrorPreview) } }
    private(set) var roomID: String
    private(set) var loadingRoom = false
    private(set) var loadingRoomID: String?   // the tile that shows progress
    @ObservationIgnored private var queuedRoom: RoomInfo?     // picked while another room loads: it loads next
    var room: RoomInfo? { rooms.first { $0.id == roomID } }
    private(set) var rooms: [RoomInfo]
    private(set) var roomPictures: [String: NSImage]
    @ObservationIgnored let engine: Engine?
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored var readOnly = false                 // capture modes: nothing may open a camera
    @ObservationIgnored var onMenuBarChange: ((Bool) -> Void)?
    @ObservationIgnored var onMirrorPreviewChange: ((Bool) -> Void)?
    @ObservationIgnored var recordClip: (() -> Void)?        // the stop button and the menu bar extra: the same action as the R key
    @ObservationIgnored private var idleTimer: Timer?

    init(engine: Engine?, setDir: String, defaults: UserDefaults = .standard) {
        self.engine = engine; self.defaults = defaults
        roomID = RoomCatalog.id(for: URL(fileURLWithPath: setDir))
        rooms = installedRooms + RoomCatalog.comingSoon(excluding: installedRooms)
        roomPictures = Dictionary(uniqueKeysWithValues: installedRooms.compactMap { room in
            RoomCatalog.picture(for: room).map { (room.id, $0) }
        })
        showInMenuBar = defaults.object(forKey: "showInMenuBar") as? Bool ?? true
        mirrorPreview = defaults.object(forKey: Self.mirrorPreviewKey) as? Bool ?? true
        hidePeopleBehind = defaults.object(forKey: Engine.hideOthersKey) as? Bool ?? true
        loginOfferDismissed = defaults.bool(forKey: Self.loginOfferDismissedKey)
        if !UIShot.active && Bundle.main.bundleURL.pathExtension == "app" {
            openAtLoginEnabled = SMAppService.mainApp.status == .enabled
        }
        if !UIShot.active {
            let ws = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
                appObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.refreshStaleCallApps()
                })
            }
        }
    }

    func refreshStaleCallApps() {
        guard !UIShot.active else { return }
        let apps = VirtualCam.currentStaleCallApps(defaults: defaults)
        if apps != staleCallApps { staleCallApps = apps }
        let activatedAt = defaults.double(forKey: VirtualCam.extensionActivatedAtKey)
        let dismissedAt = defaults.double(forKey: Self.staleHintDismissedAtKey)
        staleHintDismissed = apps.isEmpty ? false : (activatedAt > 0 && dismissedAt >= activatedAt)
    }

    func dismissStaleCallHint() {
        staleHintDismissed = true
        let activatedAt = defaults.double(forKey: VirtualCam.extensionActivatedAtKey)
        if activatedAt > 0 { defaults.set(activatedAt, forKey: Self.staleHintDismissedAtKey) }
    }

    func formattedStaleCallApps() -> String {
        let top = Array(staleCallApps.prefix(3))
        if top.count <= 1 { return top.first ?? "" }
        return top.dropLast().joined(separator: ", ") + L10n.t("effects.and") + top.last!
    }

    func reloadRooms() {
        guard !readOnly else { return }
        let found = discoverInstalledRooms()
        rooms = found + RoomCatalog.comingSoon(excluding: found)
        roomPictures = Dictionary(uniqueKeysWithValues: found.compactMap { room in
            RoomCatalog.picture(for: room).map { (room.id, $0) }
        })
    }

    func openUserRoomsFolder() {
        guard !readOnly else { return }
        let folder = RoomCatalog.userRoomsURL
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func pickRoom(_ room: RoomInfo) {
        guard !readOnly, let engine, let directory = room.directory else { return }
        if !on { setOn(true) }
        // A room is loading: keep the newest choice and load it next, so no click is lost and nothing is locked.
        if loadingRoom { queuedRoom = room.id == loadingRoomID ? nil : room; return }
        guard room.id != roomID else { return }
        // A test clip names one room in its header and is replayed with that room.
        guard !ClipUI.shared.recording else { flash(Notice(id: "room-load", symbol: "record.circle", text: L10n.t("notice.stop_clip_for_room"))); return }
        loadingRoom = true; loadingRoomID = room.id
        engine.switchRoom(to: directory) { [weak self] loaded in
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingRoom = false; self.loadingRoomID = nil
                defer { if let next = self.queuedRoom { self.queuedRoom = nil; self.pickRoom(next) } }
                if loaded {
                    self.roomID = room.id
                    RoomCatalog.remember(room, defaults: self.defaults)
                    usage.record("room_picked", ["room": room.id])
                } else {
                    self.flash(Notice(id: "room-load", symbol: "exclamationmark.circle", text: L10n.f("notice.room_load_failed", room.localizedName)))
                }
            }
        }
    }

    var currentCamera: CameraChoice? { cameras.first { $0.id == current } }

    func show(_ n: Notice?) {
        guard n != notice else { return }
        notice = n
        if let n {          // a transient line is announced, so VoiceOver users hear it too
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: n.text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    /// A short line of our own (a test clip saved), gone after 4 s unless the engine has put up its own notice meanwhile.
    func flash(_ n: Notice) {
        show(n)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in if self?.notice == n { self?.notice = nil } }
    }

    /// Read the camera list and the engine's state again. The engine's values are read on its queue.
    func refresh() {
        guard let engine else { return }
        cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
        callCamera = engine.vcam.setup
        callCameraLive = engine.vcam.state == "enviando"
        callCameraUsedOnce = defaults.bool(forKey: VirtualCam.usedInCallKey)
        callHintDismissed = defaults.bool(forKey: Self.callHintDismissedKey)
        loginOfferDismissed = defaults.bool(forKey: Self.loginOfferDismissedKey)
        if !UIShot.active && Bundle.main.bundleURL.pathExtension == "app" {
            openAtLoginEnabled = SMAppService.mainApp.status == .enabled
        }
        refreshStaleCallApps()
        let all = Engine.cameras().map(CameraChoice.init), fallback = readOnly ? engine.preferredCamera()?.uniqueID ?? "" : ""
        engine.queue.async { [weak self] in
            let zoom = engine.stage?.zoom.target ?? 1
            let id = engine.cameraID, on = engine.matched
            DispatchQueue.main.async {
                guard let s = self else { return }
                let cur = id.isEmpty ? fallback : id
                if s.cameras != all { s.cameras = all }
                if s.current != cur { s.current = cur }
                if s.engineCamera != id { s.engineCamera = id; s.zoom = zoom }
                if s.on != on { s.on = on }
            }
        }
    }

    func pick(_ id: String) {
        guard !readOnly, let engine, let dev = Engine.cameras().first(where: { $0.uniqueID == id }) else { return }
        engine.queue.async { [weak self] in
            if !engine.useCamera(dev) { logLine("camera: could not open \(dev.localizedName)") }
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    func setZoom(_ value: Double) {
        let cameraID = engineCamera
        guard !readOnly, !cameraID.isEmpty, let engine else { return }
        let value = ManualZoom.clamp(value)
        guard value != zoom else { return }
        zoom = value
        engine.queue.async {
            guard engine.cameraID == cameraID, let st = engine.stage else { return }
            st.zoom.set(value, at: CACurrentMediaTime(), head: engine.headInPicture)
            ManualZoom.save(value, for: cameraID, defaults: self.defaults)
            ManualZoom.save(focus: st.zoom.focus, for: cameraID, defaults: self.defaults)
        }
    }

    /// The owner drags the picture to place it: right and down as shares of the window. ended: the choice is saved for this camera.
    func pan(right: Double, down: Double, ended: Bool) {
        guard !readOnly, let engine, zoom > 1 else { return }
        engine.queue.async { [weak self] in
            guard let self, let st = engine.stage else { return }
            st.zoom.pan(right: right, down: down)
            if ended { ManualZoom.save(focus: st.zoom.focus, for: engine.cameraID, defaults: self.defaults) }
        }
    }

    /// Read the room, the light and the camera again, as when the camera first opens. For a Mac moved to another room or light.
    func recalibrate() {
        guard !readOnly, let engine else { return }
        engine.queue.async { [weak self] in
            engine.onCalibrated = { self?.flash(Notice(id: "recalibrated", symbol: "checkmark.circle", text: L10n.t("notice.recalibrated"))) }
            engine.recalibrate()
        }
        flash(Notice(id: "recalibrate", symbol: "arrow.clockwise", text: L10n.t("notice.recalibrating")))
    }

    /// Why calls do not get the room, in words for the main window. nil: calls are fine, or this copy has no camera for calls.
    @MainActor var callsProblem: String? {
        if callCamera == .notIncluded || callCamera == .installing { return nil }
        if !AppAccount.shared.mayUseCallCamera { return L10n.t("notice.calls_locked") }
        switch callCamera {
        case .needsApproval: return L10n.t("notice.calls_needs_approval")
        case .needsRestart: return L10n.t("notice.calls_needs_restart")
        case .notInstalled: return L10n.t("notice.calls_not_installed")
        default: return nil
        }
    }

    func restartCallCamera() {
        guard !readOnly, let engine else { return }
        engine.vcam.restart()
        refresh()
        flash(Notice(id: "vcam-restart", symbol: "arrow.clockwise", text: L10n.t("notice.calls_restarting")))
    }

    /// True when the app is running outside `/Applications` with an embedded call camera extension.
    var needsMoveToApplications: Bool {
        guard !UIShot.active else { return false }
        let hasExt = VirtualCam.embeddedExtensionID(in: Bundle.main.bundleURL) != nil
        return AppInstallLocation.needsMoveToApplications(bundleURL: Bundle.main.bundleURL, hasEmbeddedExtension: hasExt)
    }

    /// True whenever an actionable onboarding/recovery notice is up (kept visible even when the pointer leaves the window).
    @MainActor var hasActiveCallsNotice: Bool {
        if callsProblem != nil { return true }
        guard callCamera == .ready, AppAccount.shared.mayUseCallCamera else { return false }
        if !staleCallApps.isEmpty && !staleHintDismissed { return true }
        if !callCameraUsedOnce && !callHintDismissed { return true }
        return false
    }

    func dismissCallHint() {
        callHintDismissed = true
        defaults.set(true, forKey: Self.callHintDismissedKey)
    }

    /// Gentle one-click offer after the user's first real video call to keep Little Set ready after reboot.
    @MainActor var canShowLoginOffer: Bool {
        guard callCamera == .ready, AppAccount.shared.mayUseCallCamera else { return false }
        guard callCameraUsedOnce, !openAtLoginEnabled, !loginOfferDismissed, !needsMoveToApplications else { return false }
        return UIShot.active || Bundle.main.bundleURL.pathExtension == "app"
    }

    func enableOpenAtLogin() {
        if !UIShot.active && Bundle.main.bundleURL.pathExtension == "app" {
            do {
                try SMAppService.mainApp.register()
            } catch {
                logLine("login item offer register failed: \(error)")
            }
            openAtLoginEnabled = SMAppService.mainApp.status == .enabled
        } else {
            openAtLoginEnabled = true
        }
        loginOfferDismissed = true
        defaults.set(true, forKey: Self.loginOfferDismissedKey)
        if openAtLoginEnabled {
            flash(Notice(id: "login-enabled", symbol: "checkmark.circle", text: L10n.t("notice.login_enabled_done")))
        }
    }

    func dismissLoginOffer() {
        loginOfferDismissed = true
        defaults.set(true, forKey: Self.loginOfferDismissedKey)
    }

    /// Turn the room effect on or off while retaining the camera's manual zoom.
    func setOn(_ value: Bool) {
        guard on != value else { return }
        on = value
        guard !readOnly else { return }
        engine?.queue.async { [weak self] in self?.engine?.matched = value }
    }

    func toggle() {
        setOn(!on)
    }

    /// The controls show while the pointer moves over the window and fade 3 s after it rests, 1 s after it leaves, as the controls
    /// of a video player do. Glass over the moving picture is drawn again for every camera frame; hidden, it costs nothing.
    /// Never with VoiceOver on, and not while the pointer rests on the controls themselves. A timer in the default run loop mode
    /// does not fire while a menu is open, so an open camera menu never loses its button.
    func pointerMoved(overControls: Bool) {
        if idle { idle = false }
        idleTimer?.invalidate(); idleTimer = nil
        if !overControls { hideLater(3) }
    }
    func pointerLeft() { idleTimer?.invalidate(); hideLater(1) }
    func showControlsNow() { pointerMoved(overControls: false) }
    private func hideLater(_ s: TimeInterval) {
        idleTimer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in
            guard let self, !NSWorkspace.shared.isVoiceOverEnabled else { return }
            self.idle = true
        }
    }

    /// Cameras come and go; keys of the bench (V, space, K) also change what is shown here.
    func watch() {
        refresh()
        for n in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                // the engine switches cameras on its own queue first: read a moment later
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.refresh() }
            }
        }
        engine?.onControlsChange = { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        engine?.vcam.onStateChange = { [weak self] in
            self?.refresh()
            let streaming = self?.engine?.vcam.state == "enviando"
            Task { @MainActor in AppUpdater.shared.notifyCallStreamingChanged(isStreaming: streaming) }
        }
    }
}

// MARK: Glass helpers

extension View {
    /// A glass shape (Clips.swift uses it for the recording badge).
    func glass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
    }
}

extension Glass {
    /// Glass for controls that float over the live picture: the system's regular Liquid Glass, untinted (the owner's choice, 25 Nov).
    static var overPicture: Glass { .regular }
}

// MARK: Main window

/// Everything drawn over the live picture. The picture itself is the engine's display layer underneath.
struct MainOverlay: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        ZStack {
            if model.controlsVisible && !model.idle { MainControls().transition(.opacity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The notices lie over the top of the picture and take no height from the controls.
        .overlay(alignment: .top) {
            // They keep clear of the three window buttons at any window width: 68 more points on each side.
            VStack(spacing: 8) {
                if model.cameraAccess == .denied || model.cameraAccess == .restricted {
                    CameraAccessNotice()
                } else if let n = model.notice {
                    Label(n.text, systemImage: n.symbol)
                        .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.tail)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .glassEffect(.regular, in: .capsule)
                        .allowsHitTesting(false)
                }
                // A system video effect the app cannot switch off (SystemEffects.swift). Its button must stay clickable.
                SystemEffectsNotice()
                // Active onboarding or recovery notices stay readable even when the pointer leaves
                // the window (e.g. to open System Settings, Zoom, Meet, or WhatsApp).
                if model.hasActiveCallsNotice || (model.controlsVisible && !model.idle) {
                    CallsNotice().transition(.opacity)
                }
            }
            .padding(.horizontal, 68)
        }
        .animation(.easeOut(duration: 0.25), value: model.idle)
        .overlay(alignment: .topTrailing) { RecordingPill(compact: model.notice != nil) }      // while a test clip is recorded (Clips.swift)
        .padding(16)
        .background { PictureDrag() }                  // behind the controls: a drag on the picture itself moves it
        .ignoresSafeArea()                             // the picture and the controls run under the title bar
    }
}

/// With zoom above 1x, a drag on the picture moves it under the pointer, up to the picture's edge.
struct PictureDrag: View {
    @Environment(AppUIModel.self) private var model
    @State private var last = CGSize.zero

    var body: some View {
        GeometryReader { box in
            Color.clear.contentShape(.rect)
                .pointerStyle(model.zoom > 1 ? .grabIdle : .default)
                .gesture(DragGesture(minimumDistance: 2)
                    .onChanged { drag in
                        move(drag.translation, in: box.size, ended: false)
                    }
                    .onEnded { drag in
                        move(drag.translation, in: box.size, ended: true)
                        last = .zero
                    })
        }
    }

    private func move(_ to: CGSize, in size: CGSize, ended: Bool) {
        guard size.width > 0, size.height > 0 else { return }
        // Match the drag direction to whether the local preview is mirrored.
        let sign = model.mirrorPreview ? -1.0 : 1.0
        model.pan(right: sign * (to.width - last.width) / size.width, down: (to.height - last.height) / size.height, ended: ended)
        last = to
    }
}

/// A line over the picture with one button that fixes it, as SystemEffectsNotice.
struct ActionNotice: View {
    let text: String, symbol: String, button: String
    let action: () -> Void
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            Label(text, systemImage: symbol)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Button(button, action: action)
                .buttonBorderShape(.capsule)
                .fixedSize()
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("install.not_now"))
            }
        }
        .font(.callout.weight(.medium))
        .padding(.leading, 16).padding(.trailing, onDismiss == nil ? 10 : 8).padding(.vertical, 9)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// macOS does not let the app use the camera. "No camera found" would be false here.
struct CameraAccessNotice: View {
    var body: some View {
        let _ = LanguageStore.shared.revision
        ActionNotice(text: L10n.t("notice.camera_access_off"), symbol: "video.slash", button: L10n.t("notice.open_system_settings")) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") { NSWorkspace.shared.open(url) }
        }
    }
}

/// The picture in this window always works. This says when calls do not get it, and where to fix that.
struct CallsNotice: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        let _ = LanguageStore.shared.revision
        if let text = model.callsProblem {
            // The button names what the owner gets, not the window it opens.
            if !AppAccount.shared.mayUseCallCamera {
                ActionNotice(text: text, symbol: "lock.fill", button: L10n.t("notice.unlock")) { SettingsWindow.show(model: model) }
            } else if model.callCamera == .needsApproval {
                VStack(alignment: .leading, spacing: 10) {
                    Label(text, systemImage: "hand.raised.fill")
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    // Visual cue matching macOS Sequoia/Tahoe's exact Extensions -> Little Set (i) -> Media Extension toggle.
                    HStack(spacing: 8) {
                        Image(systemName: "video.badge.checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("Little Set")
                            .font(.caption.weight(.semibold))
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                        Text(L10n.t("notice.approval_visual_ext"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: 26, height: 15)
                            .overlay(alignment: .trailing) {
                                Circle().fill(.white).frame(width: 11, height: 11).padding(2)
                            }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("notice.approval_step_1"))
                        Text(L10n.t("notice.approval_step_2"))
                        Text(L10n.t("notice.approval_step_3"))
                        Text(L10n.t("notice.approval_skip_bg"))
                            .foregroundStyle(Color.helpText)
                    }
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)
                    Button {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(url) }
                    } label: {
                        Text(L10n.t("notice.open_system_settings"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonBorderShape(.capsule)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .frame(maxWidth: 440)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else if model.callCamera == .needsRestart {
                ActionNotice(text: text, symbol: "arrow.clockwise", button: L10n.t("notice.restart_camera")) {
                    model.restartCallCamera()
                }
            } else if model.needsMoveToApplications {
                ActionNotice(text: L10n.t("settings.reason_applications"), symbol: "folder.badge.plus", button: L10n.t("install.move_button")) {
                    _ = AppInstallLocation.promptAndMoveIfNeeded()
                }
            } else {
                ActionNotice(text: text, symbol: "exclamationmark.circle", button: L10n.t("notice.fix")) { SettingsWindow.show(model: model) }
            }
        } else if model.callCamera == .ready, AppAccount.shared.mayUseCallCamera,
                  !model.staleCallApps.isEmpty, !model.staleHintDismissed {
            ActionNotice(text: L10n.f("notice.stale_call_apps", model.formattedStaleCallApps()),
                         symbol: "arrow.trianglehead.2.clockwise",
                         button: L10n.t("notice.got_it")) {
                model.dismissStaleCallHint()
            }
        } else if model.callCamera == .ready, AppAccount.shared.mayUseCallCamera,
                  !model.callCameraUsedOnce, !model.callHintDismissed {
            ActionNotice(text: L10n.t("notice.calls_pick_once"), symbol: "video.fill", button: L10n.t("notice.got_it")) {
                model.dismissCallHint()
            }
        } else if model.canShowLoginOffer, model.notice == nil, model.controlsVisible, !model.idle {
            ActionNotice(text: L10n.t("notice.login_offer"),
                         symbol: "power.circle",
                         button: L10n.t("notice.login_enable"),
                         action: { model.enableOpenAtLogin() },
                         onDismiss: { model.dismissLoginOffer() })
        } else if model.callCamera == .ready, AppAccount.shared.mayUseCallCamera,
                  model.notice == nil, model.controlsVisible, !model.idle {
            HStack(spacing: 7) {
                Circle()
                    .fill(model.callCameraLive ? Color.green : Color.green.opacity(0.85))
                    .frame(width: 7, height: 7)
                    .shadow(color: model.callCameraLive ? Color.green.opacity(0.55) : .clear, radius: 4)
                Text(L10n.t(model.callCameraLive ? "notice.calls_live_pill" : "notice.calls_ready_pill"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary.opacity(0.88))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            .allowsHitTesting(false)
        }
    }
}

/// While a test clip records: a red dot, the time, and a Stop button, top right (the window buttons are on the left). It stays
/// when the other controls fade. With a notice up only the dot, the time and Stop stay, so the two never overlap. Drawn over the
/// window only: it is not in the picture a call gets, and not in the clip.
struct RecordingPill: View {
    @Environment(AppUIModel.self) private var model
    @ObservedObject private var clip = ClipUI.shared
    let compact: Bool

    var body: some View {
        let _ = LanguageStore.shared.revision
        if clip.recording {
            let time = String(format: "%d:%02d", clip.seconds / 60, clip.seconds % 60)
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Circle().fill(Color.red).frame(width: 10, height: 10)
                        if !compact { Text(L10n.t("ui.recording")) }
                        Text(time).monospacedDigit().foregroundStyle(compact ? Color.primary : Color.secondary)
                    }
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 14).frame(height: 36)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.f("ui.recording_accessibility", clip.seconds))
                    Button { model.recordClip?() } label: { Label(L10n.t("ui.stop_recording"), systemImage: "stop.fill").labelStyle(.iconOnly) }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                        .help(L10n.t("ui.stop_recording"))
                }
            }
        }
    }
}

/// Watches the pointer over the picture for AppUIModel.pointerMoved. Takes no clicks: they go to the views as before.
final class PointerWatch: NSView {
    weak var model: AppUIModel?
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseMoved(with e: NSEvent) { report(e) }
    override func mouseEntered(with e: NSEvent) { report(e) }
    override func mouseExited(with e: NSEvent) { model?.pointerLeft() }
    private func report(_ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let bottom = p.y < 100
        let leftZoom = p.x < 92 && abs(p.y - bounds.height / 2) < 110
        let topRightSettings = p.x > bounds.width - 240 && p.y > bounds.height - 84
        let topCenterNotice = p.y > bounds.height - 96 && abs(p.x - bounds.width / 2) < 280
        model?.pointerMoved(overControls: bottom || leftZoom || topRightSettings || topCenterNotice)
    }
}

/// Sleek Liquid Glass badge shown next to Settings when Sparkle finds a verified newer version.
struct UpdateAvailablePill: View {
    @State private var hovered = false

    var body: some View {
        let _ = LanguageStore.shared.revision
        if let version = AppUpdater.shared.availableVersion {
            Button { AppUpdater.shared.checkForUpdates() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(L10n.t("ui.update_available"))
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .glassEffect(.overPicture.interactive(), in: .capsule)
                .scaleEffect(hovered ? 1.03 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hovered)
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .onHover { hovered = $0 }
            .accessibilityLabel(L10n.f("ui.update_available_help", version))
            .help(L10n.f("ui.update_available_help", version))
            .transition(.opacity.combined(with: .scale(scale: 0.94)))
        }
    }
}

/// Glass controls over the picture. One GlassEffectContainer, so the glass shapes sample and blend as one family.
struct MainControls: View {
    @Environment(AppUIModel.self) private var model
    @ObservedObject private var clip = ClipUI.shared
    @State private var hoveredTileLabel: String?

    var body: some View {
        let _ = LanguageStore.shared.revision
        let tileCount = model.rooms.count + 1
        let roomListWidth = CGFloat(max(0, tileCount * 80 - 8))
        GeometryReader { box in
            let compact = box.size.width < 760
            GlassEffectContainer(spacing: 12) {
                ZStack {
                    // Top-right: Update pill (when available) + Settings gear (hidden while dev clip recording pill occupies top-right).
                    if !clip.recording {
                        HStack(spacing: 10) {
                            UpdateAvailablePill()
                            SettingsButton()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }

                    // Left edge: slim vertical Zoom capsule.
                    ZoomControl()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

                    // Bottom center: Off tile + installed rooms in one centered Liquid Glass tray.
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            OffTile(selected: !model.on) {
                                model.setOn(false)
                            }
                            .onHover { inside in
                                let label = L10n.t("ui.off_tip")
                                if inside { hoveredTileLabel = label } else if hoveredTileLabel == label { hoveredTileLabel = nil }
                            }
                            ForEach(model.rooms) { room in
                                let label = room.available ? room.localizedName : L10n.f("ui.coming_soon_label", room.localizedName)
                                RoomTile(room: room, picture: model.roomPictures[room.id], selected: model.on && room.id == model.roomID,
                                         loading: room.id == model.loadingRoomID) {
                                    model.pickRoom(room)
                                }
                                .onHover { inside in
                                    if inside { hoveredTileLabel = label } else if hoveredTileLabel == label { hoveredTileLabel = nil }
                                }
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .frame(idealWidth: roomListWidth, maxWidth: min(roomListWidth, max(160, box.size.width - (compact ? 140 : 340))))
                    .frame(height: 45)
                    .padding(6)
                    .glassEffect(.overPicture, in: .rect(cornerRadius: 11, style: .continuous))     // 11 = tile radius 5 + padding 6: concentric
                    // The scroll view clips its tiles, so the hovered tile's name is drawn over the tray.
                    .barTip(hoveredTileLabel ?? "", edge: .top, shown: hoveredTileLabel != nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .zIndex(hoveredTileLabel != nil ? 3 : 1)

                    // Bottom corners: Camera left, Only Me / Everyone right (above tray so tooltips never clip behind it).
                    HStack(alignment: .bottom, spacing: 12) {
                        CameraPickerMenu(compact: compact)
                        Spacer(minLength: 0)
                        PeopleButton(compact: compact)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .zIndex(2)
                }
            }
        }
    }
}

/// Top-right circular Settings button using the same Liquid Glass family.
struct SettingsButton: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        let _ = LanguageStore.shared.revision
        Button { SettingsWindow.show(model: model) } label: {
            Image(systemName: "gearshape")
                .font(.body.weight(.medium))
                .frame(width: 24, height: 24)
        }
        .buttonBorderShape(.circle)
        .controlSize(.extraLarge)
        .buttonStyle(.glass)
        .accessibilityLabel(L10n.t("settings.title"))
        .barTip(L10n.t("settings.title"), edge: .leading)
    }
}

/// A name for a control, shown at once beside it while the pointer rests there. The system tooltip waits about two seconds and
/// did not show over the live picture.
struct BarTip: ViewModifier {
    let text: String, edge: Alignment
    var forced: Bool? = nil
    @State private var hovering = false
    @State private var shown = false

    func body(content: Content) -> some View {
        let visible = forced ?? (shown || UIShot.env["UI_TIPS"] == "1")
        content
            .onHover { hovering = $0; if !$0 { shown = false } }
            .task(id: hovering) {
                guard hovering else { return }
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { shown = true }
            }
            // A point on the control's edge; the label hangs from it on the far side, 8 points away.
            .overlay(alignment: edge) {
                Color.clear.frame(width: 0, height: 0).overlay(alignment: away) {
                    if visible, !text.isEmpty {
                        Text(text).font(.callout.weight(.medium)).lineLimit(1).fixedSize()
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.regularMaterial, in: .capsule)
                            .padding(edge == .leading ? .trailing : (edge == .trailing ? .leading : .bottom),
                                     (edge == .topLeading || edge == .topTrailing) ? 14 : 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .zIndex(visible ? 20 : 0)
    }

    private var away: Alignment {
        switch edge {
        case .leading: .trailing
        case .trailing: .leading
        case .topLeading: .bottomLeading
        case .topTrailing: .bottomTrailing
        default: .bottom
        }
    }
}

extension View {
    /// edge: .top above the control, .topLeading and .topTrailing above it and flush with that side, .leading to its left.
    func barTip(_ text: String, edge: Alignment = .top, shown: Bool? = nil) -> some View {
        modifier(BarTip(text: text, edge: edge, forced: shown.map { $0 || UIShot.env["UI_TIPS"] == "1" && !text.isEmpty }))
    }
}

/// Zoom, on the left edge: plus, the value, minus. A click on the value goes back to 1x.
struct ZoomControl: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        let _ = LanguageStore.shared.revision
        let value = model.zoom.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).precision(.fractionLength(1...2)))
        let low = model.zoom <= ManualZoom.range.lowerBound, high = model.zoom >= ManualZoom.range.upperBound
        let noCamera = model.engineCamera.isEmpty
        VStack(spacing: 0) {
            Button { model.setZoom(model.zoom + ManualZoom.step) } label: {
                Image(systemName: "plus").frame(width: 44, height: 44).contentShape(.rect)
            }
            .disabled(high).accessibilityLabel(L10n.t("ui.zoom_in")).barTip(noCamera ? L10n.t("ui.zoom_needs_camera") : L10n.t("ui.zoom_in"), edge: .trailing)
            Button { model.setZoom(1) } label: {
                Text("\(value)×").font(.callout.weight(.medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    .frame(width: 44, height: 36).contentShape(.rect)
            }
            .accessibilityLabel(L10n.f("ui.zoom_accessibility", value)).barTip(noCamera ? L10n.t("ui.zoom_needs_camera") : L10n.t("ui.reset_zoom"), edge: .trailing)
            Button { model.setZoom(model.zoom - ManualZoom.step) } label: {
                Image(systemName: "minus").frame(width: 44, height: 44).contentShape(.rect)
            }
            .disabled(low).accessibilityLabel(L10n.t("ui.zoom_out")).barTip(noCamera ? L10n.t("ui.zoom_needs_camera") : L10n.t("ui.zoom_out"), edge: .trailing)
        }
        .font(.body.weight(.medium))
        .buttonStyle(.plain)
        .padding(.vertical, 4)
        .glassEffect(.overPicture.interactive(), in: .capsule)
        .disabled(model.engineCamera.isEmpty)
    }
}

/// Who is in the picture: only the presenter, or everyone the camera sees. The button names the state it shows now.
struct PeopleButton: View {
    @Environment(AppUIModel.self) private var model
    var compact = false

    var body: some View {
        let _ = LanguageStore.shared.revision
        let onlyMe = model.hidePeopleBehind
        let title = L10n.t(onlyMe ? "ui.only_me" : "ui.everyone")
        let icon = onlyMe ? "person.fill" : "person.2.fill"
        Button { model.hidePeopleBehind.toggle() } label: {
            Group {
                if compact {
                    Image(systemName: icon).frame(width: 24, height: 24)
                } else {
                    Label(title, systemImage: icon).frame(height: 20)
                }
            }
            .font(.body.weight(.medium))
        }
        .buttonBorderShape(compact ? .circle : .capsule)
        .controlSize(.extraLarge)
        .buttonStyle(.glass)
        .accessibilityLabel(L10n.t("ui.people_accessibility"))
        .accessibilityValue(title)
        .barTip(L10n.t(onlyMe ? "ui.people_tip_only_me" : "ui.people_tip_everyone"), edge: .topTrailing)
    }
}

/// The camera menu: the cameras connected now, the chosen one checked.
struct CameraPickerMenu: View {
    @Environment(AppUIModel.self) private var model
    var compact = false

    var body: some View {
        let _ = LanguageStore.shared.revision
        let cur = model.currentCamera
        Menu {
            Picker(L10n.t("ui.camera"), selection: Binding(get: { model.current }, set: { model.pick($0) })) {
                ForEach(model.cameras) { Label($0.name, systemImage: $0.symbol).tag($0.id) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: compact ? 5 : 8) {
                if compact {
                    Image(systemName: cur?.symbol ?? "video.slash")
                } else {
                    Label(cur?.name ?? L10n.t("ui.no_camera"), systemImage: cur?.symbol ?? "video.slash")
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: 185)
                }
                Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .font(.body.weight(.medium))
            .padding(.horizontal, compact ? 13 : 16).frame(height: 44)
            .contentShape(.capsule)
            .glassEffect(.overPicture.interactive(), in: .capsule)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.cameras.isEmpty)
        .barTip(cur?.name ?? L10n.t("ui.camera"), edge: .topLeading)
    }
}

/// First tile in the room tray: turns the virtual room off to show the real camera background.
struct OffTile: View {
    let selected: Bool
    let pick: () -> Void

    var body: some View {
        let _ = LanguageStore.shared.revision
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Button(action: pick) {
            VStack(spacing: 2) {
                Image(systemName: "nosign").font(.callout.weight(.medium))
                Text(L10n.t("ui.off")).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.75))
            .frame(width: 72, height: 45)
            .background(Color.primary.opacity(selected ? 0.14 : 0.08))
            .clipShape(shape)
            .overlay { shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 2.5 : 0.5) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.t("menu.turn_room_off"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A room in the main window. Installed: its picture, a bright ring when chosen. Coming soon: its name and "Coming soon" on a plain
/// tile, not clickable.
struct RoomTile: View {
    let room: RoomInfo, picture: NSImage?, selected: Bool
    var loading = false
    let pick: () -> Void

    var body: some View {
        let _ = LanguageStore.shared.revision
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        let title = room.localizedName
        Button(action: pick) {
            Group {
                if room.available {
                    if let picture { Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill) }
                    else { Rectangle().fill(.gray.gradient) }
                } else {
                    VStack(spacing: 0) {
                        Text(title).font(.caption2.weight(.semibold))
                        Text(L10n.t("ui.coming_soon")).font(.caption2)
                    }
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(Color.helpText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.07))
                }
            }
            .frame(width: 72, height: 45)          // 45 high: a full-size target
            .overlay { if loading { ZStack { Color.black.opacity(0.35); ProgressView().controlSize(.small).tint(.white) } } }
            .clipShape(shape)
            .overlay { shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 2.5 : 0.5) }
        }
        .buttonStyle(.plain)
        .disabled(!room.available)
        .accessibilityLabel(room.available ? title : L10n.f("ui.coming_soon_label", title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

var uiModel: AppUIModel?
private var shellMenus: ShellMenus?

/// Turn the bench window into the product window. bench: the development views (status line, old notice, calibration map), taken out.
func installProductUI(_ d: AppDelegate, directory: String, picture: NSView, bench: [NSView]) {
    for v in bench { v.removeFromSuperview() }
    d.engine.map = nil; d.engine.hud = nil
    let w = d.window!
    w.styleMask.insert(.fullSizeContentView); w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden
    w.title = appDisplayName
    w.isReleasedWhenClosed = false                    // closing the window keeps the app (and the menu bar extra) alive
    w.collectionBehavior.insert(.fullScreenPrimary)
    w.contentAspectRatio = NSSize(width: 16, height: 9); w.contentMinSize = NSSize(width: 640, height: 360)
    w.setContentSize(NSSize(width: 880, height: 495)); w.center()

    let model = AppUIModel(engine: d.engine, setDir: directory); uiModel = model
    // Mirror the local preview layer when enabled; the virtual camera stream stays un-mirrored for call apps.
    func applyPreviewMirror(_ mirrored: Bool) {
        guard let display = d.engine.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.transform = mirrored ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        CATransaction.commit()
    }
    applyPreviewMirror(model.mirrorPreview)
    model.onMirrorPreviewChange = applyPreviewMirror
    if !isPackagedApp { model.recordClip = { [weak d] in if let d { toggleClipRecording(d) } } }      // the downloaded app has no test clips
    let watch = PointerWatch(frame: picture.bounds); watch.autoresizingMask = [.width, .height]; watch.model = model
    picture.addSubview(watch)
    let host = NSHostingView(rootView: MainOverlay().environment(model))
    host.sizingOptions = []                           // the window decides its size (16:9), not the controls
    host.frame = picture.bounds; host.autoresizingMask = [.width, .height]
    picture.addSubview(host)
    model.showControlsNow()
    d.engine.onNotice = { [weak model] n in model?.show(n) }
    MainActor.assumeIsolated {
        AppUpdater.shared.startIfEligible(
            isCallActive: { [weak d] in d?.engine.vcam.state == "enviando" },
            shouldDeferStartupCheck: { [weak model] in
                guard let model else { return false }
                return model.cameraAccess == .notDetermined || model.callCamera == .needsApproval
            }
        )
    }
    shellMenus = ShellMenus(model: model, delegate: d)
    if let window = d.window {
        func visibility(_ visible: Bool) {
            d.engine.queue.async { d.engine.previewVisible = visible; d.engine.updateCaptureDemand() }
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { _ in
            visibility(window.occlusionState.contains(.visible) && !window.isMiniaturized)
        }
        nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in visibility(false) }
        visibility(window.occlusionState.contains(.visible))
        // Back from the browser or System Settings: read the camera extension again, and pick up a purchase made in the browser
        // (signed in and not bought yet only, at most once a minute).
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak model] _ in
            model?.refresh()
            Task { @MainActor in await AppAccount.shared.refreshIfWaitingForPurchase() }
        }
    }
    model.watch()
    Task { @MainActor in
        AppAccount.startRenewal(isStreaming: { [weak d] in d?.engine.vcam.state == "enviando" })
    }
}

// ---------- capture mode: SHOT=<png>
// The real window, fed by a generated person instead of the camera (the photo of the landing page, the same one Synth.swift uses).
// The frames go in through Engine.ingest, as camera frames do. When the set is fitted and the picture is up, the window takes a
// picture of itself and the app exits. NOTICE=<id> forces that notice (see Notices.swift); without it none shows.
// SHOT_PHOTO=<file> another picture · SHOT_OFF=1 the on/off button off (the plain picture passes)
func startCapture(_ d: AppDelegate) -> Bool {
    let env = ProcessInfo.processInfo.environment
    guard let shot = env["SHOT"] else { return false }
    let photo = env["SHOT_PHOTO"] ?? URL(fileURLWithPath: platesDir).appendingPathComponent("../../web/public/photos/ba-before-2.webp").standardizedFileURL.path
    guard let src0 = CIImage(contentsOf: URL(fileURLWithPath: photo)) else { print("shot: cannot read \(photo)"); exit(2) }
    if env["NOTICE"] == nil { Notice.forced = "none" }          // no camera is open here: the "no camera" notice would be wrong
    let engine = d.engine
    engine.vcam.muted = true                                    // made-up frames must never reach a call
    uiModel?.readOnly = true; uiModel?.refresh()

    // the photo, filling 1280 x 720 without stretching
    let ext = CGRect(x: 0, y: 0, width: W, height: H), srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let s = max(W / src0.extent.width, H / src0.extent.height)
    let src = src0.transformed(by: CGAffineTransform(scaleX: s, y: s))
        .transformed(by: CGAffineTransform(translationX: (W - src0.extent.width * s) / 2, y: (H - src0.extent.height * s) / 2)).cropped(to: ext)
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, Int(W), Int(H), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
    guard let base = b else { exit(2) }
    CVBufferSetAttachment(base, kCVImageBufferCGColorSpaceKey, srgb, .shouldPropagate)
    ciContext.render(src, to: base, bounds: ext, colorSpace: srgb)

    let lock = NSLock()
    var shown = 0, procs: [Double] = [], busy = false, noticeNow: Notice? = nil, first = 0.0
    var slot: CMSampleBuffer?
    engine.onPresent = { _, _ in lock.lock(); shown += 1; if first == 0 { first = CACurrentMediaTime() }; lock.unlock() }
    engine.onTiming = { _, p, _ in lock.lock(); procs.append(p); lock.unlock() }
    let prev = engine.onNotice
    engine.onNotice = { n in prev?(n); noticeNow = n }
    engine.queue.async {
        engine.useSensors = false                               // the same picture in any room, with the lid at any angle
        if env["SHOT_OFF"] == "1" { engine.matched = false }
    }
    // SHOT_ZOOM=<value>: the zoom as the owner would set it, once the face is found.
    if let z = env["SHOT_ZOOM"].flatMap(Double.init) {
        engine.queue.asyncAfter(deadline: .now() + 6) {
            let eyes = engine.headInPicture
            engine.stage?.zoom.set(z, at: CACurrentMediaTime(), head: eyes)
            print("shot: zoom \(z), eyes \(eyes.map { String(format: "%.3f %.3f", $0.x, $0.y) } ?? "unknown")")
        }
    }
    DispatchQueue(label: "shot feeder").async {
        var i = 0
        let start = CACurrentMediaTime() + 0.5
        while true {
            let due = start + Double(i) / 30, now = CACurrentMediaTime()
            if due > now { Thread.sleep(forTimeInterval: due - now) }
            var fmt: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: base, formatDescriptionOut: &fmt)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30), decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            if let fmt { CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: base, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb) }
            i += 1
            guard let buf = sb else { continue }
            // as the camera does with late frames (and as Synth.swift does): one frame may wait while the last one is being cut out; a newer one replaces it
            lock.lock(); slot = buf; let go = !busy; if go { busy = true }; lock.unlock()
            if go { engine.camQueue.async {
                while true {
                    lock.lock(); let b = slot; slot = nil; if b == nil { busy = false }; lock.unlock()
                    guard let b else { break }
                    engine.ingest(b)
                }
            } }
        }
    }

    // Ready: frames on screen, the set fitted, and the forced notice up (or none wanted). Then a moment for the fade, and the picture.
    let began = CACurrentMediaTime(), wantNotice = Notice.named(Notice.forced ?? "") != nil
    var readyAt = 0.0, fitted = false
    Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { t in
        engine.queue.async { let c = !engine.calibrating || !engine.matched; DispatchQueue.main.async { fitted = c } }
        let now = CACurrentMediaTime()
        lock.lock(); let n = shown; lock.unlock()
        let late = now - began > 40
        if readyAt == 0, (n > 30 && fitted && (!wantNotice || noticeNow != nil)) || late {
            readyAt = now; if late { print("shot: not ready after 40 s (frames \(n), fitted \(fitted)); taking the picture anyway") }
        }
        guard readyAt > 0, now - readyAt > 2 else { return }
        t.invalidate()
        lock.lock(); let frames = shown, p = procs.suffix(120), t0 = first; lock.unlock()
        let mean = p.isEmpty ? 0 : p.reduce(0, +) / Double(p.count)
        print(String(format: "shot: %d frames in %.1f s (%.1f a second, fed at 30) · building a frame takes %.1f ms (last %d)", frames, now - t0, Double(frames) / max(now - t0, 0.001), mean, p.count))
        let w = d.window!
        print(String(format: "shot: window %.0f x %.0f pt, content %.0f x %.0f pt, scale %.0f", w.frame.width, w.frame.height, w.contentView?.bounds.width ?? 0, w.contentView?.bounds.height ?? 0, w.backingScaleFactor))
        let proc = Process(); proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); proc.arguments = ["-x", "-l", String(w.windowNumber), shot]
        try? proc.run(); proc.waitUntilExit(); exit(proc.terminationStatus)
    }
    return true
}
