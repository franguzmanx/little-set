// The product window: the live picture fills the window under a hidden title bar, and the picture is the interface. At rest only the
// room's name floats at the bottom in a Liquid Glass capsule; the room strip, the arrows, the `···` menu and the live badge are in
// RoomsUI.swift. Notices sit in a capsule at the top. Settings (ShellSettings.swift), the menus and the menu bar extra
// (ShellMenus.swift) use the same model.
//
// BENCH=1 (or a set without a 3D stage) keeps the development window as it was: status line, calibration map, key hints in the title.
// SHOT=<png> is the capture mode at the end of this file: no camera, a generated person, one picture of the window, exit.
// UI_SHOT=<png> is the off-screen interface capture (ShellShot.swift): a still picture, no engine, nothing on screen.
import AppKit
import ImageIO
import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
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

protocol RoomSwitching {
    func switchRoom(to directory: URL, swapDelay: TimeInterval, willSwap: (() -> Void)?, completion: @escaping (Bool) -> Void)
}

extension Engine: RoomSwitching {}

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
    var callCameraLive = false {
        didSet {
            guard callCameraLive != oldValue else { return }
            if callCameraLive { liveAppName = LiveBadge.currentAppName() }
        }
    }
    var liveAppName: String?                                  // "Live in <app>": a known call app, or nil for "Live"
    /// The rooms interface: room list, hover ring, menu (RoomsUI.swift).
    private(set) var ui: RoomsUIState
    /// The room the engine shows now. Hover never changes it; only a kept choice does.
    private(set) var shownRoomID: String
    /// The room change's focus pull is under way (RoomsUI.swift FocusPull).
    private(set) var focusPulling = false
    @ObservationIgnored private var pendingLoad: RoomInfo?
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
    private(set) var loadingRoomID: String?   // the tile that shows progress (a kept room, not a preview)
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

    enum Composer: Equatable {
        case create, edit(RoomInfo)
        var editing: Bool { if case .edit = self { return true }; return false }
    }
    enum CreationStatus: Equatable {
        case idle, countdown(Int), working(editing: Bool, stage: RoomCreationStage?, fraction: Double?), ready(String)
    }
    /// "Use a photo of your room": the versions to pick from (RoomsUI.swift VariantPickerCard).
    struct VariantPickerState: Equatable {
        var tiles: [RoomVariant] = []        // the versions that passed the identity gate so far; "Keep it as it is" comes at the end
        var sessionDir = ""                  // known from the first version, confirmed by the done line
        var aspect: CGFloat = 4.0 / 5.0      // the room's shape: 4:5 for a tall photo, 16:9 otherwise
        var finished = false                 // all versions are in: a click now builds the room
    }
    /// What the composer holds. It lives here, not in the view, so a failed or closed request can be edited and sent again.
    struct RoomDraft {
        var prompt = ""
        var photo: RoomPhotoInput?
    }
    static let roomPhotoTypes: [UTType] = [.png, .jpeg, .heic]
    var composer: Composer?
    var draft = RoomDraft()
    @ObservationIgnored private var draftMode: Composer?
    /// The last request sent, for Try again.
    @ObservationIgnored private var lastRequest: (mode: Composer, prompt: String, photo: RoomPhotoInput?)?
    var creationStatus: CreationStatus = .idle
    var creationFraction: Double? {
        if case .working(_, _, let fraction) = creationStatus { return fraction }
        return nil
    }
    var creationNotice: CreationNotice?
    /// Non-nil from the moment a photo is sent until a version is clicked or the owner cancels.
    var variantPicker: VariantPickerState?
    var variantImages: [String: NSImage] = [:]
    /// Server-side two-stage preview session state ("Preview First, Then Build") when using RemoteRoomMaker.
    struct RemotePreviewUIState: Equatable {
        var sessionId: String
        var previews: [RemoteRoomPreviewItem]
        var selectedPreviewId: String
        var previewsUsed: Int
        var maxPreviews: Int
        var roomsRemaining: Int
        var kind: String
        var sourceRoomURL: URL?

        var selectedPreview: RemoteRoomPreviewItem? {
            previews.first(where: { $0.previewId == selectedPreviewId }) ?? previews.last
        }
        var canReroll: Bool { previewsUsed < maxPreviews }
    }
    enum RoomsFilter: String, Equatable { case all, yours }
    var roomsFilter: RoomsFilter = .all
    var remoteRoomsRemaining: Int? = nil
    var remotePacks: [RemoteRoomPackOption] = []
    var remotePreview: RemotePreviewUIState? = nil
    var remotePreviewConfirming = false
    var remotePreviewBusy = false
    var remotePreviewEditPrompt = ""
    var showBuyRooms = false
    var displayedRoomsRemaining: Int { remoteRoomsRemaining ?? credits.previewRoomCreditsRemaining }
    var displayedRemotePacks: [RemoteRoomPackOption] {
        if !remotePacks.isEmpty { return remotePacks }
        return [
            RemoteRoomPackOption(id: "pack_5", label: L10n.t("rooms.buy.pack5.title"), rooms: 5, priceUsd: 9.99),
            RemoteRoomPackOption(id: "pack_15", label: L10n.t("rooms.buy.pack15.title"), rooms: 15, priceUsd: 24.99),
        ]
    }
    var userOwnedRooms: [RoomInfo] { rooms.filter(\.isUserOwned) }
    /// The session of the version being built. roomgen deletes it once the room exists; a failure or a cancel deletes it here.
    @ObservationIgnored private var buildingVariantSession: String?
    /// Where the creation panels sit (RoomsUI.swift CreationLayout).
    var creationLayout = CreationLayout.current
    let credits: RoomCreationStore
    @ObservationIgnored let maker: any RoomMaker
    @ObservationIgnored var takeRoomPhoto: (() async throws -> Data)?
    @ObservationIgnored let ownedRoot: URL
    @ObservationIgnored private let roomSwitcher: (any RoomSwitching)?
    @ObservationIgnored private let readCatalog: () -> [RoomInfo]
    @ObservationIgnored private var creationTask: Task<Void, Never>?

    init(engine: Engine?, setDir: String, defaults: UserDefaults = .standard,
         maker: any RoomMaker = defaultRoomMaker, ownedRoot: URL = userRooms,
         readCatalog: @escaping () -> [RoomInfo] = discoverInstalledRooms, roomSwitcher: (any RoomSwitching)? = nil) {
        self.roomSwitcher = roomSwitcher ?? engine
        if let engine { takeRoomPhoto = { try await engine.roomCameraPhoto.take() } }
        self.maker = maker
        self.ownedRoot = ownedRoot
        self.readCatalog = readCatalog
        credits = RoomCreationStore(defaults: defaults)
        let installedRooms = readCatalog()
        self.engine = engine; self.defaults = defaults
        let startID = RoomCatalog.id(for: URL(fileURLWithPath: setDir))
        roomID = startID; shownRoomID = startID
        rooms = installedRooms + RoomCatalog.comingSoon(excluding: installedRooms)
        roomPictures = Dictionary(uniqueKeysWithValues: installedRooms.compactMap { room in
            RoomCatalog.picture(for: room).map { (room.id, $0) }
        })
        ui = RoomsUIState(rooms: installedRooms.filter(\.available).map(\.id), committed: startID)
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
        if callCameraLive { let name = LiveBadge.currentAppName(); if name != liveAppName { liveAppName = name } }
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
        let found = readCatalog()
        applyCatalog(found, pictures: Dictionary(uniqueKeysWithValues: found.compactMap { room in
            RoomCatalog.picture(for: room).map { (room.id, $0) }
        }))
    }

    private func applyCatalog(_ found: [RoomInfo], pictures: [String: NSImage]) {
        rooms = found + RoomCatalog.comingSoon(excluding: found)
        roomPictures = pictures
        ui.setRooms(found.filter(\.available).map(\.id))
    }

    /// Interface capture only (ShellShot.swift): rooms and pictures given by hand, the strip and menu open or closed, the focus pull held.
    func setForShot(rooms list: [RoomInfo], pictures: [String: NSImage], committed: String, stripOpen: Bool, menuOpen: Bool, pulling: Bool = false) {
        guard UIShot.active else { return }
        focusPulling = pulling
        rooms = list; roomPictures = pictures; roomID = committed; shownRoomID = committed
        ui = RoomsUIState(rooms: list.filter(\.available).map(\.id), committed: committed)
        if stripOpen { ui.togglePill() }
        if menuOpen { ui.toggleMenu() }
    }

    func openUserRoomsFolder() {
        guard !readOnly else { return }
        let folder = ownedRoot
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    /// The owner chose a room (strip, arrows, keys, Room menu, menu bar extra): load it and remember it.
    func pickRoom(_ room: RoomInfo) {
        guard !readOnly, roomSwitcher != nil, room.directory != nil else { return }
        if !on { setOn(true) }
        if loadingRoom { pendingLoad = room; return }
        guard room.id != roomID || shownRoomID != roomID else { syncCommitted(); return }
        // A test clip names one room in its header and is replayed with that room.
        guard !ClipUI.shared.recording else {
            flash(Notice(id: "room-load", symbol: "record.circle", text: L10n.t("notice.stop_clip_for_room")))
            syncCommitted(); return
        }
        load(room)
    }

    /// A room is loading while another is chosen: the newest choice loads next, so no click is lost and nothing is locked.
    private func load(_ room: RoomInfo, completion: ((Bool) -> Void)? = nil) {
        guard let roomSwitcher, let directory = room.directory else { return }
        loadingRoom = true; loadingRoomID = room.id
        let pull = !FocusPull.reduceMotion
        roomSwitcher.switchRoom(to: directory, swapDelay: pull ? FocusPull.rise : 0, willSwap: { [weak self] in
            guard pull else { return }
            withAnimation(.easeIn(duration: FocusPull.rise)) { self?.focusPulling = true }
        }) { [weak self] loaded in
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingRoom = false; self.loadingRoomID = nil
                if self.focusPulling { withAnimation(.easeOut(duration: FocusPull.fall)) { self.focusPulling = false } }
                if loaded {
                    self.shownRoomID = room.id
                    self.roomID = room.id
                    RoomCatalog.remember(room, defaults: self.defaults)
                    usage.record("room_picked", ["room": room.id])
                } else {
                    self.flash(Notice(id: "room-load", symbol: "exclamationmark.circle", text: L10n.f("notice.room_load_failed", room.localizedName)))
                }
                self.syncCommitted()
                completion?(loaded)
                if let next = self.pendingLoad {
                    self.pendingLoad = nil
                    self.pickRoom(next)
                }
            }
        }
    }

    /// The strip's kept room follows the room really kept (a failed or refused load leaves the old one).
    private func syncCommitted() {
        if !loadingRoom, ui.committed != roomID, pendingLoad == nil { ui.committed = roomID }
    }

    /// Carry out what the rooms interface asks for.
    private func perform(_ action: RoomsUIState.Action?) {
        if case .commit(let id)? = action, let room = rooms.first(where: { $0.id == id }) { pickRoom(room) }
    }

    // Events from the rooms interface (RoomsUI.swift) and the keys (main.swift).
    func togglePill() { withAnimation(CreationLayout.panelSpring) { ui.togglePill() } }
    func toggleMenu() { ui.toggleMenu() }
    func closeMenu() { ui.closeMenu() }
    func closeStrip() { withAnimation(CreationLayout.panelSpring) { ui.closeStrip() } }
    func selectRoom(_ id: String) { perform(withAnimation(CreationLayout.panelSpring) { ui.select(id) }) }
    func stepRoom(_ delta: Int) { perform(ui.step(delta)) }
    /// A click on the picture: closes the room list, the menu, a finished-room offer and the composer (its draft is kept).
    func dismissFloating() {
        if case .ready = creationStatus { creationStatus = .idle }
        withAnimation(CreationLayout.panelSpring) {
            composer = nil
            ui.dismissAll()
        }
    }
    /// The pointer is over a tile (nil: over none). Only the tile's ring follows it: hover never changes the room (L020).
    func hoverTile(_ id: String?) { ui.hover(id) }
    /// Escape: true when it closed something.
    func escapeKey() -> Bool {
        if showBuyRooms { withAnimation(CreationLayout.panelSpring) { showBuyRooms = false }; return true }
        if remotePreviewConfirming { withAnimation(CreationLayout.panelSpring) { remotePreviewConfirming = false }; return true }
        if remotePreview != nil { withAnimation(CreationLayout.panelSpring) { dismissRemotePreview() }; return true }
        if composer != nil { withAnimation(CreationLayout.panelSpring) { composer = nil }; return true }
        if case .ready = creationStatus { creationStatus = .idle; return true }
        if creationNotice != nil { creationNotice = nil; return true }
        var handled = false
        withAnimation(CreationLayout.panelSpring) { handled = ui.escape() }
        return handled
    }

    func openBuyRooms() {
        syncRemoteRoomsRemaining()
        withAnimation(CreationLayout.panelSpring) {
            ui.dismissAll()
            composer = nil
            creationNotice = nil
            showBuyRooms = true
        }
    }

    func dismissBuyRooms() {
        withAnimation(CreationLayout.panelSpring) { showBuyRooms = false }
    }

    @MainActor func buyRoomPack(_ packId: String?) {
        guard !readOnly else { return }
        if let remote = maker as? RemoteRoomMaker {
            var comps = URLComponents(url: remote.configuration.apiBase.appendingPathComponent("account"), resolvingAgainstBaseURL: false)
            if let packId, !packId.isEmpty {
                comps?.queryItems = [URLQueryItem(name: "pack", value: packId)]
            }
            if let url = comps?.url {
                NSWorkspace.shared.open(url)
                return
            }
        }
        if let url = AppAccount.shared.accountPageURL { NSWorkspace.shared.open(url) }
    }

    /// Close the composer. What was written stays in the draft for the next time.
    func dismissComposer() { withAnimation(CreationLayout.panelSpring) { composer = nil } }

    /// keepDraft: reopen with what was written last time for this kind of request (Edit description after a failure).
    func openComposer(_ mode: Composer, keepDraft: Bool = false) {
        guard credits.pending == nil else { return }
        if case .edit(let room) = mode, !room.isUserOwned { return }
        if !keepDraft || draftMode != mode { draft = RoomDraft() }
        draftMode = mode
        if case .ready = creationStatus { creationStatus = .idle }
        creationNotice = nil
        creationStatus = .idle
        syncRemoteRoomsRemaining()
        if !readOnly, maker is RemoteRoomMaker {
            Task { @MainActor [weak self] in await self?.refreshRemoteBalance() }
        }
        withAnimation(CreationLayout.panelSpring) {
            ui.dismissAll()
            composer = mode
        }
    }

    /// A button of the failure notice.
    @MainActor func performNoticeAction(_ action: CreationNotice.Action) {
        switch action {
        case .dismiss: creationNotice = nil
        case .openLog:
            guard !readOnly else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: outDir).appendingPathComponent("live.log"))
        case .retry:
            guard let last = lastRequest else { creationNotice = nil; return }
            openComposer(last.mode, keepDraft: true)
            draft.prompt = last.prompt
            submitRoom(prompt: last.prompt, photo: last.photo)
        case .editDescription:
            openComposer(lastRequest?.mode ?? .create, keepDraft: true)
            if let last = lastRequest { draft.prompt = last.prompt }
        case .choosePhoto:
            openComposer(.create, keepDraft: true)
            draft.photo = nil
            chooseRoomPhoto()
        case .upgrade:
            creationNotice = nil
            openBuyRooms()
        case .signIn:
            creationNotice = nil
            guard !readOnly else { return }
            SettingsWindow.show(model: self)
        }
    }

    /// Choose a photo of the room from disk. It is attached to the draft; Make room sends it.
    @MainActor func chooseRoomPhoto() {
        guard !readOnly, !UIShot.active else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.roomPhotoTypes
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url { self?.draft.photo = .file(url) }
        }
    }

    @MainActor func submitRoom(prompt: String, photo: RoomPhotoInput? = nil) {
        guard let mode = composer, credits.pending == nil else { return }
        lastRequest = (mode, prompt, photo)
        if maker is ComingSoonRoomMaker {
            reportCreationError(RoomMakerError.comingSoon)
            return
        }
        if photo == nil, prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reportCreationError(RoomMakerError.emptyPrompt)
            return
        }
        let job: PendingRoomCreation
        do { job = try credits.reserve(capture: photo?.needsTemporaryFile == true) }
        catch { reportCreationError(error); return }
        withAnimation(CreationLayout.panelSpring) { composer = nil }
        if case .camera = photo { creationStatus = .countdown(3) }
        else { creationStatus = .working(editing: mode.editing, stage: nil, fraction: nil) }
        creationTask = Task { @MainActor in
            guard !Task.isCancelled, credits.pending?.id == job.id else { return }
            do {
                var input: URL?
                switch photo {
                case .file(let url): input = url
                case .camera, .image:
                    guard let captured = job.tempPhoto else { throw RoomMakerError.generationFailed("") }
                    let bytes: Data
                    if case .image(let data) = photo {
                        bytes = try await RoomPhotoInput.jpeg(from: data)
                    } else {
                        for second in (1...3).reversed() {
                            creationStatus = .countdown(second)
                            try await Task.sleep(for: .seconds(1))
                        }
                        guard let takeRoomPhoto else { throw RoomMakerError.generationFailed("") }
                        bytes = try await takeRoomPhoto()
                    }
                    try await RoomPhotoInput.save(bytes, to: captured)
                    try Task.checkCancellation()
                    input = captured
                    creationStatus = .working(editing: false, stage: nil, fraction: nil)
                case nil: break
                }
                let progress: RoomProgressHandler = { update in
                    Task { @MainActor in
                        guard self.credits.pending?.id == job.id else { return }
                        // The pill never goes back to an earlier stage, and keeps its stage on a line without one.
                        var shown: RoomCreationStage?
                        if case .working(_, let stage, _) = self.creationStatus { shown = stage }
                        let stage = [shown, update.stage].compactMap { $0 }.max()
                        self.creationStatus = .working(editing: mode.editing, stage: stage, fraction: update.fraction)
                    }
                }
                if let remote = maker as? RemoteRoomMaker {
                    let session: RemoteRoomPreviewSession
                    let sourceURL: URL?
                    switch mode {
                    case .edit(let room):
                        guard let source = room.directory else { throw RoomMakerError.generationFailed("") }
                        sourceURL = source
                        session = try await remote.createEditPreview(sourceRoomURL: source, prompt: prompt)
                    case .create:
                        sourceURL = nil
                        if let input {
                            session = try await remote.createPreview(
                                photoURL: input,
                                hint: prompt.isEmpty ? nil : prompt,
                                improved: false
                            )
                        } else {
                            session = try await remote.createPreview(prompt: prompt)
                        }
                    }
                    try Task.checkCancellation()
                    guard credits.pending?.id == job.id else { return }
                    if let captured = job.tempPhoto { try? FileManager.default.removeItem(at: captured) }
                    credits.finish(job.id, charge: false)
                    let remaining = session.roomsRemaining ?? remoteRoomsRemaining ?? displayedRoomsRemaining
                    remotePreviewConfirming = false
                    remotePreviewEditPrompt = ""
                    remotePreview = RemotePreviewUIState(
                        sessionId: session.sessionId,
                        previews: session.previews,
                        selectedPreviewId: session.latestPreview.previewId,
                        previewsUsed: session.previewsUsed,
                        maxPreviews: session.maxPreviews,
                        roomsRemaining: remaining,
                        kind: session.kind,
                        sourceRoomURL: sourceURL
                    )
                    if let left = session.roomsRemaining { remoteRoomsRemaining = left }
                    syncRemoteRoomsRemaining()
                    creationStatus = .idle
                    creationTask = nil
                    return
                }
                let result: CreatedRoomResult
                switch mode {
                case .edit(let room):
                    guard let source = room.directory else { throw RoomMakerError.generationFailed("") }
                    result = try await maker.editRoom(sourceRoomURL: source, prompt: prompt, progress: progress)
                case .create:
                    if let input {
                        if maker.supportsPhotoVariants {
                            // A photo of the owner's room: first the versions to pick from (pickVariant builds the chosen one).
                            let manifest = try await makeVariants(photoURL: input, hint: prompt, job: job, progress: progress)
                            try Task.checkCancellation()
                            guard credits.pending?.id == job.id else { return }
                            // The session holds roomgen's cleaned copy now: a raw camera frame or dropped picture is not kept.
                            if let captured = job.tempPhoto { try? FileManager.default.removeItem(at: captured) }
                            showVariants(manifest)
                            creationTask = nil
                            return
                        }
                        result = try await maker.createRoom(photoURL: input, hint: prompt.isEmpty ? nil : prompt, progress: progress)
                    } else {
                        result = try await maker.createRoom(prompt: prompt, progress: progress)
                    }
                }
                try Task.checkCancellation()
                guard try await installCreatedRoom(result, job: job) else { return }
            } catch {
                guard credits.pending?.id == job.id else { return }
                credits.finish(job.id, charge: false)
                syncRemoteRoomsRemaining()
                closeVariants()
                creationStatus = .idle
                reportCreationError(error)
            }
            creationTask = nil
        }
    }

    /// Puts a room roomgen just made into the list and settles the reservation. False: the request was cancelled meanwhile.
    @MainActor private func installCreatedRoom(_ result: CreatedRoomResult, job: PendingRoomCreation) async throws -> Bool {
        guard credits.pending?.id == job.id else { return false }
        let catalog = readCatalog
        let knownPictures = roomPictures
        let (found, pictures) = await Task.detached(priority: .utility) {
            let found = catalog()
            let pictures = Dictionary(uniqueKeysWithValues: found.compactMap { room in
                (knownPictures[room.id] ?? RoomCatalog.picture(for: room)).map { (room.id, $0) }
            })
            return (found, pictures)
        }.value
        guard credits.pending?.id == job.id else { return false }
        applyCatalog(found, pictures: pictures)
        guard let created = rooms.first(where: { $0.directory?.standardizedFileURL.path == result.directory.standardizedFileURL.path }) else {
            throw RoomMakerError.generationFailed("")
        }
        credits.finish(job.id, charge: result.chargesCredit)
        syncRemoteRoomsRemaining()
        draft = RoomDraft(); lastRequest = nil
        creationStatus = .ready(created.id)
        return true
    }

    /// The Cancel button of the wait card and of the versions picker. The local generator stops at once and the reserved creation
    /// comes back; a versions session (it holds a cleaned copy of the photo) is deleted. A gateway call that was already sent may
    /// still be billed to Little Set; the owner is never charged.
    func cancelRoomCreation() {
        guard let job = credits.pending else { closeVariants(); remotePreview = nil; return }
        let choosing = variantPicker?.finished == true
        RoomMakerLog.write(String(format: "room maker: owner pressed Cancel %@after %.1f s; reservation returned",
                                  choosing ? "on the versions without choosing " : "", Date().timeIntervalSince(job.startedAt)))
        creationTask?.cancel()
        maker.cancelCurrentJob()
        credits.finish(job.id, charge: false)
        syncRemoteRoomsRemaining()
        creationTask = nil
        creationStatus = .idle
        remotePreview = nil
        closeVariants()
    }

    // MARK: Two-stage remote room preview ("Preview First, Then Build")

    func syncRemoteRoomsRemaining() {
        guard let remote = maker as? RemoteRoomMaker else { return }
        if let left = remote.lastKnownRoomsRemaining {
            remoteRoomsRemaining = left
        }
        let packs = remote.lastKnownPacks
        if !packs.isEmpty {
            remotePacks = packs
        }
    }

    @MainActor func refreshRemoteBalance() async {
        guard let remote = maker as? RemoteRoomMaker else { return }
        if let balance = try? await remote.fetchBalance() {
            remoteRoomsRemaining = balance.roomsRemaining
            if !balance.packs.isEmpty { remotePacks = balance.packs }
        }
    }

    @MainActor func requestRemotePreview(prompt: String, photo: RoomPhotoInput? = nil, improved: Bool = false) async {
        guard let remote = maker as? RemoteRoomMaker else { return }
        creationNotice = nil
        remotePreviewBusy = true
        defer { remotePreviewBusy = false }
        do {
            let session: RemoteRoomPreviewSession
            let sourceURL: URL?
            if case .edit(let room) = composer, let dir = room.directory {
                sourceURL = dir
                session = try await remote.createEditPreview(sourceRoomURL: dir, prompt: prompt)
            } else if case .file(let photoURL) = photo {
                sourceURL = nil
                session = try await remote.createPreview(
                    photoURL: photoURL,
                    hint: prompt.isEmpty ? nil : prompt,
                    improved: improved
                )
            } else {
                sourceURL = nil
                session = try await remote.createPreview(prompt: prompt)
            }
            let remaining = session.roomsRemaining ?? remoteRoomsRemaining ?? displayedRoomsRemaining
            remotePreviewConfirming = false
            remotePreviewEditPrompt = ""
            remotePreview = RemotePreviewUIState(
                sessionId: session.sessionId,
                previews: session.previews,
                selectedPreviewId: session.latestPreview.previewId,
                previewsUsed: session.previewsUsed,
                maxPreviews: session.maxPreviews,
                roomsRemaining: remaining,
                kind: session.kind,
                sourceRoomURL: sourceURL
            )
            if let left = session.roomsRemaining { remoteRoomsRemaining = left }
            syncRemoteRoomsRemaining()
            withAnimation(CreationLayout.panelSpring) { composer = nil }
        } catch {
            syncRemoteRoomsRemaining()
            reportCreationError(error)
        }
    }

    @MainActor func rerollRemotePreview(prompt: String? = nil) async {
        guard let remote = maker as? RemoteRoomMaker, let active = remotePreview, !remotePreviewBusy else { return }
        creationNotice = nil
        remotePreviewBusy = true
        defer { remotePreviewBusy = false }
        do {
            let session = try await remote.rerollPreview(sessionId: active.sessionId, prompt: prompt)
            let remaining = session.roomsRemaining ?? active.roomsRemaining
            remotePreviewConfirming = false
            remotePreview = RemotePreviewUIState(
                sessionId: session.sessionId,
                previews: session.previews,
                selectedPreviewId: session.latestPreview.previewId,
                previewsUsed: session.previewsUsed,
                maxPreviews: session.maxPreviews,
                roomsRemaining: remaining,
                kind: session.kind,
                sourceRoomURL: active.sourceRoomURL
            )
            if let left = session.roomsRemaining { remoteRoomsRemaining = left }
            syncRemoteRoomsRemaining()
        } catch {
            syncRemoteRoomsRemaining()
            reportCreationError(error)
        }
    }

    @MainActor func editRemotePreview(instruction: String) async {
        guard let remote = maker as? RemoteRoomMaker, let active = remotePreview, !remotePreviewBusy else { return }
        creationNotice = nil
        remotePreviewBusy = true
        defer { remotePreviewBusy = false }
        do {
            let session = try await remote.editPreview(
                sessionId: active.sessionId,
                basePreviewId: active.selectedPreviewId,
                editPrompt: instruction
            )
            let remaining = session.roomsRemaining ?? active.roomsRemaining
            remotePreviewConfirming = false
            remotePreviewEditPrompt = ""
            remotePreview = RemotePreviewUIState(
                sessionId: session.sessionId,
                previews: session.previews,
                selectedPreviewId: session.latestPreview.previewId,
                previewsUsed: session.previewsUsed,
                maxPreviews: session.maxPreviews,
                roomsRemaining: remaining,
                kind: session.kind,
                sourceRoomURL: active.sourceRoomURL
            )
            if let left = session.roomsRemaining { remoteRoomsRemaining = left }
            syncRemoteRoomsRemaining()
        } catch {
            syncRemoteRoomsRemaining()
            reportCreationError(error)
        }
    }

    @MainActor func confirmRemotePreviewBuild() {
        guard let remote = maker as? RemoteRoomMaker, let active = remotePreview, credits.pending == nil else { return }
        let job: PendingRoomCreation
        do { job = try credits.reserve(capture: false) }
        catch { reportCreationError(error); return }
        let editing = active.kind == "edit"
        let sessionId = active.sessionId
        let previewId = active.selectedPreviewId
        remotePreview = nil
        remotePreviewConfirming = false
        remotePreviewEditPrompt = ""
        withAnimation(CreationLayout.panelSpring) { composer = nil }
        creationStatus = .working(editing: editing, stage: .checking, fraction: 0.05)
        creationTask = Task { @MainActor in
            guard !Task.isCancelled, credits.pending?.id == job.id else { return }
            do {
                let progress: RoomProgressHandler = { update in
                    Task { @MainActor in
                        guard self.credits.pending?.id == job.id else { return }
                        var shown: RoomCreationStage?
                        if case .working(_, let stage, _) = self.creationStatus { shown = stage }
                        let stage = [shown, update.stage].compactMap { $0 }.max()
                        self.creationStatus = .working(editing: editing, stage: stage, fraction: update.fraction)
                    }
                }
                let result = try await remote.buildRoom(
                    sessionId: sessionId,
                    previewId: previewId,
                    progress: progress
                )
                try Task.checkCancellation()
                guard try await installCreatedRoom(result, job: job) else { return }
            } catch {
                guard credits.pending?.id == job.id else { return }
                credits.finish(job.id, charge: false)
                syncRemoteRoomsRemaining()
                creationStatus = .idle
                reportCreationError(error)
            }
            creationTask = nil
        }
    }

    func dismissRemotePreview() {
        remotePreview = nil
        remotePreviewConfirming = false
        remotePreviewEditPrompt = ""
    }

    // MARK: Versions of the owner's room ("Use a photo of your room")

    /// Step 1: roomgen checks the photo (nobody in it) and makes the improved versions. Each one appears in the picker as soon as
    /// it passed the identity gate.
    @MainActor private func makeVariants(photoURL: URL, hint: String, job: PendingRoomCreation,
                                         progress: @escaping RoomProgressHandler) async throws -> VariantManifest {
        withAnimation(CreationLayout.panelSpring) {
            variantImages = [:]
            variantPicker = VariantPickerState(aspect: Self.roomAspect(photoURL))
        }
        RoomMakerLog.write("room maker: versions requested for a photo" + (hint.isEmpty ? "" : " with a hint (\(hint.count) chars)"))
        return try await maker.generateVariants(photoURL: photoURL, hint: hint, onVariant: { variant in
            Task { @MainActor in self.addVariant(variant, job: job.id) }
        }, progress: progress)
    }

    @MainActor private func addVariant(_ variant: RoomVariant, job: UUID) {
        guard credits.pending?.id == job, var picker = variantPicker, !picker.finished else { return }
        if picker.sessionDir.isEmpty, let image = variant.imagePath {          // <session>/<id>.png: Cancel can delete it now
            picker.sessionDir = URL(fileURLWithPath: image).deletingLastPathComponent().path
        }
        if variant.pickable, variant.id != RoomVariant.originalID, !picker.tiles.contains(where: { $0.id == variant.id }) {
            loadVariantImage(variant)
            picker.tiles = RoomVariant.ordered(picker.tiles + [variant])
        }
        variantPicker = picker
    }

    @MainActor private func showVariants(_ manifest: VariantManifest) {
        guard variantPicker != nil else { return }
        let tiles = manifest.tiles
        tiles.forEach(loadVariantImage)
        var picker = VariantPickerState(tiles: tiles, sessionDir: manifest.sessionDir, finished: true)
        if let aspect = Self.aspect(manifest.aspect) { picker.aspect = aspect }
        variantPicker = picker
        creationStatus = .idle
        RoomMakerLog.write("room maker: versions ready to pick: \(tiles.map(\.id).joined(separator: ", ")) (session \(URL(fileURLWithPath: manifest.sessionDir).lastPathComponent), "
                           + String(format: "%d calls, US$%.4f, %.1f s)", manifest.calls, manifest.costUSD, manifest.seconds))
    }

    @MainActor private func loadVariantImage(_ variant: RoomVariant) {
        guard variantImages[variant.id] == nil, let path = variant.thumbPath ?? variant.imagePath,
              let image = NSImage(contentsOfFile: path) else { return }
        variantImages[variant.id] = image
    }

    /// Step 2: a click on a version builds the room from it (or from the photo as it is). Hover never gets here.
    @MainActor func pickVariant(_ id: String) {
        guard let picker = variantPicker, picker.finished, picker.tiles.contains(where: { $0.id == id }),
              let job = credits.pending else { return }
        let sessionDir = picker.sessionDir
        RoomMakerLog.write("room maker: owner picked version \(id) (session \(URL(fileURLWithPath: sessionDir).lastPathComponent))")
        buildingVariantSession = sessionDir
        withAnimation(CreationLayout.panelSpring) {
            variantPicker = nil
            variantImages = [:]
        }
        creationStatus = .working(editing: false, stage: nil, fraction: nil)
        creationTask = Task { @MainActor in
            guard !Task.isCancelled, credits.pending?.id == job.id else { return }
            do {
                let progress: RoomProgressHandler = { update in
                    Task { @MainActor in
                        guard self.credits.pending?.id == job.id else { return }
                        var shown: RoomCreationStage?
                        if case .working(_, let stage, _) = self.creationStatus { shown = stage }
                        let stage = [shown, update.stage].compactMap { $0 }.max()
                        self.creationStatus = .working(editing: false, stage: stage, fraction: update.fraction)
                    }
                }
                let result = try await maker.buildVariant(id: id, sessionDir: sessionDir, progress: progress)
                try Task.checkCancellation()
                buildingVariantSession = nil                                    // roomgen removed the session with the room in place
                guard try await installCreatedRoom(result, job: job) else { return }
                if case .ready(let created) = creationStatus {
                    RoomMakerLog.write("room maker: room \(created) made from version \(id)")
                }
            } catch {
                guard credits.pending?.id == job.id else { return }
                credits.finish(job.id, charge: false)
                closeVariants()
                creationStatus = .idle
                reportCreationError(error)
            }
            creationTask = nil
        }
    }

    /// Closes the picker and deletes any versions session still on disk.
    func closeVariants() {
        let sessions = Set([variantPicker?.sessionDir, buildingVariantSession].compactMap { $0 }.filter { !$0.isEmpty })
        if variantPicker != nil { withAnimation(CreationLayout.panelSpring) { variantPicker = nil } }
        variantImages = [:]
        buildingVariantSession = nil
        for session in sessions { maker.discardVariants(sessionDir: session) }
    }

    /// The shape roomgen gives the room: a tall photo (width / height <= 0.9) stays 4:5, any other becomes 16:9.
    static func roomAspect(_ photo: URL) -> CGFloat {
        guard let source = CGImageSourceCreateWithURL(photo as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return 4.0 / 5.0 }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let ratio = orientation >= 5 ? h / w : w / h                            // EXIF 5 to 8: the picture is turned a quarter
        return ratio <= 0.9 ? 4.0 / 5.0 : 16.0 / 9.0
    }

    static func aspect(_ text: String) -> CGFloat? {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
        return parts[0] / parts[1]
    }

    func tryCreatedRoom() {
        guard case .ready(let id) = creationStatus else { return }
        creationStatus = .idle
        selectRoom(id)
    }

    private func reportCreationError(_ error: Error) {
        guard let notice = CreationNotice.failure(error) else { return }
        // roomgen's own failures are logged in detail by the maker; this line also covers what fails before it runs.
        RoomMakerLog.write("room maker: notice \(notice.cause.rawValue) shown for \(SecretScrubber.scrub(String(describing: error)))")
        creationNotice = notice
    }

    func renameRoom(_ room: RoomInfo, to name: String) {
        do { try RoomCatalog.rename(room, to: name, under: ownedRoot); reloadRooms() }
        catch { creationNotice = CreationNotice(text: L10n.t("maker.renameFailed")) }
    }

    func confirmDelete(_ room: RoomInfo) {
        guard room.isUserOwned, let directory = room.directory, RoomCatalog.owns(directory, under: ownedRoot),
              !loadingRoom, credits.pending == nil else { creationNotice = CreationNotice(text: L10n.t("maker.deleteFailed")); return }
        let remove = {
            do { try RoomCatalog.delete(room, under: self.ownedRoot); self.reloadRooms() }
            catch { self.creationNotice = CreationNotice(text: L10n.t("maker.deleteFailed")) }
        }
        if roomID == room.id || shownRoomID == room.id {
            let fallback = rooms.first { $0.id == roomID && $0.id != room.id } ?? rooms.first { $0.available && $0.id != room.id }
            guard let fallback, roomSwitcher != nil, !ClipUI.shared.recording else { creationNotice = CreationNotice(text: L10n.t("maker.deleteFailed")); return }
            _ = ui.select(fallback.id)
            load(fallback) { loaded in
                if loaded { remove() }
                else { self.creationNotice = CreationNotice(text: L10n.t("maker.deleteFailed")) }
            }
        } else { remove() }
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
            FocusPullSheet().padding(-16)              // the room change, over the picture and under every control
            // Not padded: the strip, the arrows and `···` measure themselves from the window's edges (RoomsUI.swift).
            RoomsChrome().padding(-16)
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
        .padding(16)
        .background { PictureDrag() }                  // behind the controls: a drag on the picture moves it, a click closes the strip and menu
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
                .onTapGesture { model.dismissFloating() }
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
        } else if model.callCamera == .ready, AppAccount.shared.mayUseCallCamera, !model.callCameraLive,
                  model.notice == nil, model.controlsVisible, !model.idle {
            // Ready, on hover. While a call gets the picture the "Live in <app>" badge says so instead (RoomsUI.swift).
            HStack(spacing: 7) {
                Circle()
                    .fill(Color.green.opacity(0.85))
                    .frame(width: 7, height: 7)
                Text(L10n.t("notice.calls_ready_pill"))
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
        // Where the rooms interface sits (RoomsUI.swift): the capsule at the bottom, the room-making panels where CreationLayout
        // puts them, the arrows at the sides, `···` top right. CreationLayout measures from the top left.
        let flipped = CGPoint(x: p.x, y: bounds.height - p.y)
        let layout = model?.creationLayout ?? .recommended
        let bottom = p.y < 60 || CreationLayout.Panel.allCases.contains { layout.frame($0, in: bounds.size).contains(flipped) }
        let arrows = (p.x < 64 || p.x > bounds.width - 64) && abs(p.y - bounds.height / 2) < 40
        let topRight = p.x > bounds.width - 240 && p.y > bounds.height - 84
        let topCenterNotice = p.y > bounds.height - 96 && abs(p.x - bounds.width / 2) < 280
        model?.pointerMoved(overControls: bottom || arrows || topRight || topCenterNotice)
    }
}

/// Sleek Liquid Glass badge shown next to `···` when Sparkle finds a verified newer version.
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
    if let proofPrompt = ProcessInfo.processInfo.environment["LITTLESET_DEV_PROOF_PROMPT"], !proofPrompt.isEmpty {
        let proofDir = ProcessInfo.processInfo.environment["LITTLESET_DEV_PROOF_DIR"]
        Task { @MainActor in
            func capture(_ name: String) {
                guard let proofDir, !proofDir.isEmpty, let window = d.window else { return }
                let out = URL(fileURLWithPath: proofDir).appendingPathComponent(name).path
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-l", String(window.windowNumber), out]
                try? proc.run(); proc.waitUntilExit()
                RoomMakerLog.write("room maker: dev-proof captured \(name) status=\(proc.terminationStatus)")
            }
            try? await Task.sleep(for: .seconds(4))
            model.openComposer(.create)
            model.draft.prompt = proofPrompt
            try? await Task.sleep(for: .seconds(1))
            capture("a4-0-composer.png")
            model.submitRoom(prompt: proofPrompt)
            var shotWait = false
            for _ in 0..<420 {
                try? await Task.sleep(for: .seconds(1))
                if !shotWait, case .working(_, let stage, _) = model.creationStatus, stage != nil {
                    try? await Task.sleep(for: .seconds(2))
                    capture("a4-1-waiting.png")
                    shotWait = true
                }
                if case .ready(let createdID) = model.creationStatus {
                    if !shotWait { capture("a4-1-waiting.png") }
                    model.tryCreatedRoom()
                    try? await Task.sleep(for: .seconds(6))
                    capture("a4-2-selected.png")
                    RoomMakerLog.write("room maker: dev-proof completed selected=\(model.roomID) created=\(createdID)")
                    NSApp.terminate(nil)
                    return
                }
                if let notice = model.creationNotice, model.creationStatus == .idle {
                    capture("a4-failed.png")
                    RoomMakerLog.write("room maker: dev-proof failed cause=\(notice.cause.rawValue) title=\(notice.title)")
                    NSApp.terminate(nil)
                    return
                }
            }
            RoomMakerLog.write("room maker: dev-proof timed out after 420 s")
            NSApp.terminate(nil)
        }
    }
    // Development proof of the photo flow (L019), off unless LITTLESET_DEV_PROOF_PHOTO is set: the real composer, RoomMaker and
    // roomgen, photo -> versions -> LITTLESET_DEV_PROOF_VARIANT (default makeover) -> the new room selected. Every step goes to
    // live.log; with LITTLESET_DEV_PROOF_DIR the window is captured at each step.
    if let proofPhoto = ProcessInfo.processInfo.environment["LITTLESET_DEV_PROOF_PHOTO"], !proofPhoto.isEmpty {
        let environment = ProcessInfo.processInfo.environment
        let proofVariant = environment["LITTLESET_DEV_PROOF_VARIANT"].flatMap { RoomVariant.buildableIDs.contains($0) ? $0 : nil } ?? "makeover"
        let proofDir = environment["LITTLESET_DEV_PROOF_DIR"]
        Task { @MainActor in
            func say(_ line: String) { RoomMakerLog.write("room maker: dev-proof-photo " + line) }
            @MainActor func capture(_ name: String) {
                guard let proofDir, !proofDir.isEmpty, let window = d.window else { return }
                let out = URL(fileURLWithPath: proofDir).appendingPathComponent(name).path
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-o", "-l", String(window.windowNumber), out]
                try? proc.run(); proc.waitUntilExit()
                say("captured \(name) status=\(proc.terminationStatus)")
            }
            @MainActor func finish(_ line: String) { say(line); NSApp.terminate(nil) }
            try? await Task.sleep(for: .seconds(4))
            let photoURL = URL(fileURLWithPath: proofPhoto)
            say("start photo=\(photoURL.lastPathComponent) variant=\(proofVariant)")
            model.openComposer(.create)
            model.draft.photo = .file(photoURL)
            try? await Task.sleep(for: .seconds(1))
            capture("photo-0-composer.png")
            model.submitRoom(prompt: "", photo: .file(photoURL))
            var shotLoading = false, picked = false, lastStage: RoomCreationStage?, lastTiles = 0
            for _ in 0..<600 {
                try? await Task.sleep(for: .seconds(1))
                if case .working(_, let stage, _) = model.creationStatus, let stage, stage != lastStage {
                    lastStage = stage; say("stage \(stage.rawValue)")
                }
                if let picker = model.variantPicker {
                    if picker.tiles.count != lastTiles {
                        lastTiles = picker.tiles.count
                        say("tiles \(picker.tiles.map(\.id).joined(separator: ",")) session=\(picker.sessionDir)")
                    }
                    if !shotLoading, !picker.finished, !picker.tiles.isEmpty { capture("photo-1-loading.png"); shotLoading = true }
                    if picker.finished, !picked {
                        try? await Task.sleep(for: .seconds(1))
                        capture("photo-2-picker.png")
                        guard picker.tiles.contains(where: { $0.id == proofVariant }) else {
                            return finish("failed: version \(proofVariant) is not offered (tiles \(picker.tiles.map(\.id)))")
                        }
                        say("session=\(picker.sessionDir) picking=\(proofVariant)")
                        picked = true
                        model.pickVariant(proofVariant)
                    }
                }
                if case .ready(let createdID) = model.creationStatus {
                    model.tryCreatedRoom()
                    try? await Task.sleep(for: .seconds(6))
                    capture("photo-3-selected.png")
                    return finish("completed variant=\(proofVariant) room_id=\(createdID) selected=\(model.roomID)")
                }
                if model.variantPicker == nil, let notice = model.creationNotice, model.creationStatus == .idle {
                    capture("photo-failed.png")
                    return finish("failed cause=\(notice.cause.rawValue) title=\(notice.title)")
                }
            }
            finish("timed out after 600 s")
        }
    }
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
