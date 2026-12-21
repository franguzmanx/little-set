// The product window hosts the camera layer and the room shelf in one SwiftUI hierarchy.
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
    private(set) var layerFraming = LayerFraming()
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
    var idle = false                          // the pointer has rested (or left the window): the update prompt hides until it moves
    var cameraAccess: AVAuthorizationStatus = .notDetermined
    var callCamera: VirtualCam.Setup = .notInstalled          // Settings: what the camera extension reports
    var callCameraLive = false
    var showsCamera = false
    var showsGuide = false
    var showsResult = false
    var showsCallsSheet = false
    var renameTarget: RoomInfo?
    var deleteTarget: RoomInfo?
    var proposedName = ""
    @ObservationIgnored weak var viewer: NSWindow?
    var requestCamera: (() -> Void)?
    @ObservationIgnored var shelfGrowth: CGFloat = 0
    @ObservationIgnored var shelfShift: CGFloat = 0
    private(set) var ui: RoomsUIState {
        didSet {
            if ui.stripOpen != oldValue.stripOpen { resizeViewer(expanded: ui.stripOpen) }
        }
    }
    /// The room the engine shows now. Hover never changes it; only a kept choice does.
    private(set) var shownRoomID: String
    /// The room change's focus pull is under way (RoomsUI.swift FocusPull).
    private(set) var focusPulling = false
    @ObservationIgnored private var pendingLoad: RoomInfo?
    var firstRunTip: FirstRunTip
    var openAtLoginEnabled = false
    var staleCallApps: [String] = []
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
        var photos: [RoomPhotoInput] = []
        var photo: RoomPhotoInput? {
            get { photos.first }
            set { photos = newValue.map { [$0] } ?? [] }
        }
        var threePreviews = false
        var displayName = ""
        var hasManualRoomName = false
    }
    static let roomPhotoTypes: [UTType] = [.png, .jpeg, .heic, .heif, .webP]
    var roomPhotoLimit: Int { maker is RemoteRoomMaker ? 3 : 1 }
    var canChangeRoomPhotos: Bool {
        composer == .create && credits.pending == nil && !readOnly && !UIShot.active
    }

    private struct PreviewDraftKey: Equatable {
        let mode: Composer
        let prompt: String
        let photos: [RoomPhotoInput]
        let count: Int
    }

    private var initialPreview: (key: PreviewDraftKey, attempt: RemoteRoomMaker.InitialPreviewAttempt)?

    var canRecoverInitialPreview: Bool {
        guard let composer, let initialPreview else { return false }
        return initialPreview.key == PreviewDraftKey(mode: composer, prompt: draft.prompt,
                                                      photos: draft.photos, count: draft.threePreviews ? 3 : 1)
    }

    var composer: Composer?
    var draft = RoomDraft()
    @ObservationIgnored private var draftMode: Composer?
    /// The last request sent, for Try again.
    @ObservationIgnored private var lastRequest: (mode: Composer, prompt: String, photo: RoomPhotoInput?)?
    var creationStatus: CreationStatus = .idle {
        didSet {
            if oldValue != creationStatus {
                readyNoticeTask?.cancel()
                readyNoticeTask = nil
            }
        }
    }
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
        var referenceUsesPalette = false

        var selectedPreview: RemoteRoomPreviewItem? {
            previews.first(where: { $0.previewId == selectedPreviewId }) ?? previews.last
        }
        var previewsRemaining: Int { max(0, maxPreviews - previewsUsed) }
        var canEdit: Bool { previewsRemaining > 0 }
        var canReroll: Bool { canEdit }

        mutating func append(_ session: RemoteRoomPreviewSession) {
            for item in session.previews where !previews.contains(where: { $0.previewId == item.previewId }) {
                previews.append(item)
            }
            selectedPreviewId = session.latestPreview.previewId
            previewsUsed = session.previewsUsed
            maxPreviews = session.maxPreviews
            roomsRemaining = session.roomsRemaining ?? roomsRemaining
        }
    }
    enum RoomsFilter: String, Equatable { case included, yours }
    var roomsFilter: RoomsFilter = .included {
        didSet { if oldValue != roomsFilter { ui.resetFocus() } }
    }
    var filteredRooms: [RoomInfo] { rooms(in: roomsFilter) }
    func rooms(in filter: RoomsFilter) -> [RoomInfo] {
        rooms.filter { $0.available && $0.isUserOwned == (filter == .yours) }
    }
    var balanceLabel: String {
        if maker is RemoteRoomMaker && remoteRoomsRemaining == nil { return L10n.t("rooms.buy.title") }
        let count = displayedRoomsRemaining
        return count == 1 ? L10n.t("maker.roomsLeftOne") : L10n.f("maker.roomsLeft", count)
    }
    var remoteRoomsRemaining: Int? = nil
    var remotePacks: [RemoteRoomPackOption] = []
    var remotePreview: RemotePreviewUIState? = nil
    var remotePreviewBusy = false
    var remoteBuildStarted: Date?
    var remoteBuildFailed = false
    var remoteBuildUnconfirmed = false
    var hasPendingRemotePreviewEdit: Bool {
        !remotePreviewEditPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var composerSubmitLabel: String {
        if creationNotice?.actions.contains(.retry) == true { return L10n.t("maker.action.retry") }
        return L10n.t(maker is RemoteRoomMaker ? "ui.preview" : "maker.make")
    }

    @MainActor func submitComposerDraft() {
        submitRoom(prompt: draft.prompt, photos: draft.photos)
    }
    @ObservationIgnored private var readyNoticeTask: Task<Void, Never>?
    var remotePreviewEditPrompt = ""
    var showBuyRooms = false
    var checkoutBusy = false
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
        firstRunTip = FirstRunTip(seen: defaults.bool(forKey: FirstRunTip.seenKey))
        let startID = RoomCatalog.id(for: URL(fileURLWithPath: setDir))
        roomID = startID; shownRoomID = startID
        rooms = installedRooms + RoomCatalog.comingSoon(excluding: installedRooms)
        roomPictures = Dictionary(uniqueKeysWithValues: installedRooms.compactMap { room in
            RoomCatalog.picture(for: room).map { (room.id, $0) }
        })
        ui = RoomsUIState(rooms: installedRooms.filter(\.available).map(\.id), committed: startID)
        roomsFilter = installedRooms.contains { $0.id == startID && $0.isUserOwned } ? .yours : .included
        showInMenuBar = defaults.object(forKey: "showInMenuBar") as? Bool ?? true
        mirrorPreview = defaults.object(forKey: Self.mirrorPreviewKey) as? Bool ?? true
        hidePeopleBehind = defaults.object(forKey: Engine.hideOthersKey) as? Bool ?? true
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
    func setForShot(rooms list: [RoomInfo], pictures: [String: NSImage], committed: String, stripOpen: Bool, pulling: Bool = false) {
        guard UIShot.active else { return }
        focusPulling = pulling
        rooms = list; roomPictures = pictures; roomID = committed; shownRoomID = committed
        ui = RoomsUIState(rooms: list.filter(\.available).map(\.id), committed: committed)
        if stripOpen { ui.togglePill() }
        roomsFilter = room?.isUserOwned == true ? .yours : .included
    }

    func openUserRoomsFolder() {
        guard !readOnly else { return }
        let folder = ownedRoot
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    /// All room pickers, including keyboard navigation, come through here.
    func pickRoom(_ room: RoomInfo) {
        guard !readOnly || UIShot.active, roomSwitcher != nil else { return }
        guard room.available, rooms.contains(room) else { syncCommitted(); return }
        if loadingRoom { pendingLoad = room; return }
        if on && room.id == roomID && shownRoomID == roomID {
            syncCommitted()
            return
        }
        guard sendingVideo else {
            applyRoom(room)
            return
        }
        // The shelf optimistically commits clicks and arrow keys. Keep the current
        // selection until this particular room has been approved.
        syncCommitted()
        confirmCallChange(to: room) { [weak self] in
            self?.applyRoom(room)
        }
    }

    private func applyRoom(_ room: RoomInfo) {
        dismissReadyNotice()
        roomsFilter = room.isUserOwned ? .yours : .included
        guard room.id != roomID || shownRoomID != roomID else {
            setOn(true)
            syncCommitted()
            return
        }
        // A test clip names one room in its header and is replayed with that room.
        guard !ClipUI.shared.recording else {
            flash(Notice(id: "room-load", symbol: "record.circle", text: L10n.t("notice.stop_clip_for_room")))
            syncCommitted(); return
        }
        // If the effect is off, don't flash the previous room while decoding the new one.
        let activateAfterLoad = !on
        load(room) { [weak self] loaded in
            if loaded && activateAfterLoad { self?.setOn(true) }
        }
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
    func togglePill() {
        controlsVisible = true
        idle = false
        ui.togglePill()
    }

    func closeStrip() { dismissReadyNotice(); ui.closeStrip() }
    func selectRoom(_ id: String) { perform(ui.select(id)) }
    func stepRoom(_ delta: Int) {
        let ids = filteredRooms.map(\.id)
        perform(ui.step(delta, within: ids))
    }
    func applyFocusedRoom() {
        if let id = ui.focusedRoom { selectRoom(id) }
    }
    func hoverTile(_ id: String?) { ui.hover(id) }
    func escapeKey() -> Bool {
        if remotePreviewBusy || (remoteBuildStarted != nil && credits.pending != nil) { return true }
        if showBuyRooms { dismissBuyRooms(); return true }
        if case .ready = creationStatus, remoteBuildStarted != nil { dismissReadyNotice(); return true }
        if remotePreview != nil { cancelRemotePreviewReview(); return true }
        if composer != nil { dismissComposer(); return true }
        if creationNotice != nil { creationNotice = nil; return true }
        return ui.escape()
    }

    func openBuyRooms() {
        syncRemoteRoomsRemaining()
        refreshBalanceAfterChange()
        withAnimation(CreationLayout.panelSpring) {
            composer = nil
            creationNotice = nil
            showBuyRooms = true
        }
    }

    func dismissBuyRooms() {
        withAnimation(CreationLayout.panelSpring) { showBuyRooms = false }
    }

    @MainActor func buyRoomPack(_ packId: String) async throws {
        guard !readOnly, !checkoutBusy else { throw RoomMakerError.conflict }
        checkoutBusy = true
        defer { checkoutBusy = false }
        let url: URL
        if let remote = maker as? RemoteRoomMaker {
            url = try await remote.checkout(packId: packId)
        } else if let page = AppAccount.shared.accountPageURL {
            url = page
        } else {
            throw RoomMakerError.signInRequired
        }
        guard NSWorkspace.shared.open(url) else { throw RoomMakerError.networkUnavailable("") }
    }

    /// Close the composer. What was written stays in the draft for the next time.
    func dismissComposer() {
        initialPreview = nil
        composer = nil
        creationNotice = nil
    }

    /// keepDraft: reopen with what was written last time for this kind of request (Edit description after a failure).
    func openComposer(_ mode: Composer, keepDraft: Bool = true) {
        dismissReadyNotice()
        guard credits.pending == nil, remotePreview == nil, !remotePreviewBusy else { return }
        if case .edit(let room) = mode, !room.isUserOwned { return }
        initialPreview = nil
        if !keepDraft || draftMode != mode { draft = RoomDraft() }
        draftMode = mode
        creationNotice = nil
        creationStatus = .idle
        syncRemoteRoomsRemaining()
        refreshBalanceAfterChange()
        withAnimation(CreationLayout.panelSpring) {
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
            if composer != nil {
                submitComposerDraft()
            } else if let last = lastRequest, remotePreview == nil {
                openComposer(last.mode, keepDraft: true)
                if maker is RemoteRoomMaker { submitComposerDraft() }
                else { submitRoom(prompt: last.prompt, photo: last.photo) }
            }
        case .editDescription:
            openComposer(lastRequest?.mode ?? .create, keepDraft: true)
            if let last = lastRequest { draft.prompt = last.prompt }
        case .choosePhoto:
            openComposer(.create, keepDraft: true)
            if draft.photos.count <= 1 {
                draft.photo = nil
                chooseRoomPhoto()
            } else {
                creationNotice = CreationNotice(text: L10n.t("maker.reference.replace"))
            }
        case .upgrade:
            creationNotice = nil
            if maker is RemoteRoomMaker && !AppAccount.shared.mayUseCallCamera {
                dismissComposer()
                SettingsWindow.show(model: self, account: true)
            } else { openBuyRooms() }
        case .signIn:
            dismissComposer()
            guard !readOnly else { return }
            SettingsWindow.show(model: self, account: true)
        }
    }

    /// Choose a photo of the room from disk. It is attached to the draft; Make room sends it.
    @MainActor func chooseRoomPhoto() {
        guard canChangeRoomPhotos, roomPhotoLimit == 1 || draft.photos.count < roomPhotoLimit else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.roomPhotoTypes
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = roomPhotoLimit > 1
        panel.begin { [weak self] response in
            if response == .OK { self?.attachRoomPhotos(panel.urls.map(RoomPhotoInput.file)) }
        }
    }

    @MainActor func attachRoomPhotos(_ photos: [RoomPhotoInput]) {
        guard canChangeRoomPhotos, !photos.isEmpty else { return }
        let selection = roomPhotoLimit == 1 ? photos : draft.photos + photos
        guard selection.count <= roomPhotoLimit else {
            creationNotice = CreationNotice(text: L10n.t("maker.reference.limit"))
            return
        }
        creationNotice = nil
        draft.photos = selection
    }

    @MainActor func submitRoom(prompt: String, photo: RoomPhotoInput? = nil) {
        submitRoom(prompt: prompt, photos: photo.map { [$0] } ?? [])
    }

    @MainActor private func submitRoom(prompt: String, photos: [RoomPhotoInput]) {
        guard let mode = composer, credits.pending == nil else { return }
        creationNotice = nil
        let photo = photos.first
        let count = draft.threePreviews ? 3 : 1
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
        let remote = maker as? RemoteRoomMaker
        do { job = try credits.reserve(capture: remote == nil && photo?.needsTemporaryFile == true, remote: remote != nil) }
        catch { reportCreationError(error); return }
        if !(maker is RemoteRoomMaker) { composer = nil }
        if case .camera = photo {
            if maker is RemoteRoomMaker { draft.photo = nil }
            composer = nil
            creationStatus = .countdown(3)
        } else {
            creationStatus = .working(editing: mode.editing, stage: nil, fraction: nil)
        }
        creationTask = Task { @MainActor in
            guard !Task.isCancelled, credits.pending?.id == job.id else { return }
            do {
                var reference = photo
                var references = photos
                var input: URL?
                if case .camera = photo {
                    for second in (1...3).reversed() {
                        creationStatus = .countdown(second)
                        try await Task.sleep(for: .seconds(1))
                    }
                    guard let takeRoomPhoto else { throw RoomMakerError.generationFailed("") }
                    let bytes = try await takeRoomPhoto()
                    try Task.checkCancellation()
                    reference = .image(bytes)
                    references = [.image(bytes)]
                    if remote != nil { draft.photos = references }
                    creationStatus = .working(editing: false, stage: nil, fraction: nil)
                }
                if remote == nil {
                    switch reference {
                    case .file(let url): input = url
                    case .image(let data):
                        guard let captured = job.tempPhoto else { throw RoomMakerError.generationFailed("") }
                        let bytes: Data
                        if case .camera = photo { bytes = data }
                        else { bytes = try await RoomPhotoInput.jpeg(from: data) }
                        try await RoomPhotoInput.save(bytes, to: captured)
                        try Task.checkCancellation()
                        input = captured
                    default: break
                    }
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
                if let remote {
                    let session: RemoteRoomPreviewSession
                    let sourceURL: URL?
                    let key = PreviewDraftKey(mode: mode, prompt: prompt, photos: references, count: count)
                    let attempt: RemoteRoomMaker.InitialPreviewAttempt
                    if let initialPreview, initialPreview.key == key {
                        attempt = initialPreview.attempt
                    } else {
                        attempt = RemoteRoomMaker.InitialPreviewAttempt()
                        initialPreview = (key, attempt)
                    }
                    switch mode {
                    case .edit(let room):
                        guard let source = room.directory else { throw RoomMakerError.generationFailed("") }
                        sourceURL = source
                        session = try await remote.createEditPreview(sourceRoomURL: source, prompt: prompt, attempt: attempt)
                    case .create:
                        sourceURL = nil
                        if references.isEmpty {
                            session = try await remote.createPreview(prompt: prompt, count: count, attempt: attempt)
                        } else {
                            session = try await remote.createReferencePreview(
                                photos: references,
                                hint: prompt.isEmpty ? nil : prompt,
                                count: count,
                                attempt: attempt
                            )
                        }
                    }
                    try Task.checkCancellation()
                    guard credits.pending?.id == job.id else { return }
                    initialPreview = nil
                    if let captured = job.tempPhoto { try? FileManager.default.removeItem(at: captured) }
                    credits.finish(job.id, charge: false)
                    let remaining = session.roomsRemaining ?? remoteRoomsRemaining ?? displayedRoomsRemaining
                    composer = nil
                    remotePreviewEditPrompt = ""
                    remotePreview = RemotePreviewUIState(
                        sessionId: session.sessionId,
                        previews: session.previews,
                        selectedPreviewId: session.latestPreview.previewId,
                        previewsUsed: session.previewsUsed,
                        maxPreviews: session.maxPreviews,
                        roomsRemaining: remaining,
                        kind: session.kind,
                        sourceRoomURL: sourceURL,
                        referenceUsesPalette: session.referenceUsesPalette
                    )
                    if !draft.hasManualRoomName && draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        draft.displayName = RoomTitle.suggest(prompt: prompt, variant: session.latestPreview.variantId)
                    }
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
                if (error as? RoomRequestFailure)?.retrySamePreview != true { initialPreview = nil }
                credits.finish(job.id, charge: false)
                syncRemoteRoomsRemaining()
                closeVariants()
                creationStatus = .idle
                if case .camera = photo, maker is RemoteRoomMaker { composer = mode }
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
        readyNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            self?.dismissReadyNotice()
        }
        return true
    }

    /// Close local progress immediately. The server reports the final balance after cancellation.
    func cancelRoomCreation() {
        initialPreview = nil
        guard let job = credits.pending else { closeVariants(); remotePreview = nil; return }
        RoomMakerLog.write("room maker: owner pressed Cancel")
        let pending = creationTask
        pending?.cancel()
        maker.cancelCurrentJob()
        credits.finish(job.id, charge: false)
        syncRemoteRoomsRemaining()
        creationTask = nil
        if let remote = maker as? RemoteRoomMaker {
            Task { @MainActor in
                await pending?.value
                await remote.waitForCancellation()
                await refreshRemoteRooms()
            }
        }
        creationStatus = .idle
        remoteBuildStarted = nil
        remoteBuildFailed = false
        remoteBuildUnconfirmed = false
        remotePreview = nil
        remotePreviewEditPrompt = ""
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

    private func refreshBalanceAfterChange() {
        guard !readOnly, maker is RemoteRoomMaker else { return }
        Task { @MainActor [weak self] in await self?.refreshRemoteBalance() }
    }

    @MainActor func refreshRemoteRooms() async {
        guard !readOnly, !UIShot.active, let remote = maker as? RemoteRoomMaker else { return }
        guard await refreshRemoteBalance() else { return }
        do {
            if try await !remote.syncLibrary().isEmpty { reloadRooms() }
        } catch {
            // Earlier downloads may have completed before a ticket failed or the budget ran out.
            reloadRooms()
        }
    }

    @discardableResult
    @MainActor func refreshRemoteBalance() async -> Bool {
        guard !readOnly, !UIShot.active, let remote = maker as? RemoteRoomMaker else { return false }
        if let balance = try? await remote.fetchBalance() {
            remoteRoomsRemaining = balance.roomsRemaining
            if !balance.packs.isEmpty { remotePacks = balance.packs }
            return true
        }
        if !(await remote.configuration.accountState()).plan.isUnlimited {
            remoteRoomsRemaining = nil
            remotePacks = []
        }
        return false
    }

    @MainActor func rerollRemotePreview(prompt: String? = nil) async {
        guard let remote = maker as? RemoteRoomMaker, let active = remotePreview, active.canEdit, !remoteBuildFailed, !remotePreviewBusy, remoteBuildStarted == nil else { return }
        creationNotice = nil
        remotePreviewBusy = true
        defer { remotePreviewBusy = false }
        do {
            let session = try await remote.rerollPreview(sessionId: active.sessionId, prompt: prompt)
            guard remotePreview?.sessionId == active.sessionId else { return }
            remotePreview?.append(session)
            remotePreviewEditPrompt = ""
            if let left = session.roomsRemaining { remoteRoomsRemaining = left }
            syncRemoteRoomsRemaining()
        } catch {
            syncRemoteRoomsRemaining()
            reportCreationError(error)
        }
    }

    @MainActor func editRemotePreview(instruction: String) async {
        guard let remote = maker as? RemoteRoomMaker, let active = remotePreview, active.canEdit, !remoteBuildFailed, !remotePreviewBusy, remoteBuildStarted == nil else { return }
        creationNotice = nil
        remotePreviewBusy = true
        defer { remotePreviewBusy = false }
        do {
            let session = try await remote.editPreview(
                sessionId: active.sessionId,
                basePreviewId: active.selectedPreviewId,
                editPrompt: instruction
            )
            guard remotePreview?.sessionId == active.sessionId else { return }
            remotePreview?.append(session)
            remotePreviewEditPrompt = ""
            if let left = session.roomsRemaining { remoteRoomsRemaining = left }
            syncRemoteRoomsRemaining()
        } catch {
            syncRemoteRoomsRemaining()
            reportCreationError(error)
        }
    }

    var suggestedRemoteRoomName: String {
        RoomTitle.suggest(prompt: draft.prompt, variant: remotePreview?.selectedPreview?.variantId)
    }

    var remoteReviewSubmitLabel: String {
        L10n.t(hasPendingRemotePreviewEdit ? "maker.preview.edit.apply" : "maker.confirm.build")
    }

    @MainActor func submitRemoteReview() async {
        if hasPendingRemotePreviewEdit {
            await editRemotePreview(instruction: remotePreviewEditPrompt)
        } else {
            confirmRemotePreviewBuild()
        }
    }

    @MainActor func confirmRemotePreviewBuild() {
        guard !remotePreviewBusy, let remote = maker as? RemoteRoomMaker, let active = remotePreview, active.selectedPreview != nil, !remoteBuildFailed, !hasPendingRemotePreviewEdit, remoteBuildStarted == nil, credits.pending == nil else { return }
        let job: PendingRoomCreation
        do { job = try credits.reserve(remote: true) }
        catch { reportCreationError(error); return }
        creationNotice = nil
        let editing = active.kind == "edit"
        let sessionId = active.sessionId
        let previewId = active.selectedPreviewId
        let displayName = draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard displayName.utf16.count <= 80 else {
            reportCreationError(RoomMakerError.promptTooLong(maxCharacters: 80))
            credits.finish(job.id, charge: false)
            return
        }
        let roomName = displayName.isEmpty ? suggestedRemoteRoomName : displayName
        remoteBuildFailed = false
        remoteBuildUnconfirmed = false
        remoteBuildStarted = .now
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
                    displayName: roomName,
                    progress: progress
                )
                try Task.checkCancellation()
                guard try await installCreatedRoom(result, job: job) else { return }
            } catch {
                guard credits.pending?.id == job.id else { return }
                credits.finish(job.id, charge: false)
                syncRemoteRoomsRemaining()
                remoteBuildStarted = nil
                remoteBuildFailed = true
                let outcome = error as? RoomRequestFailure
                remoteBuildUnconfirmed = outcome?.buildNotRunning != true
                creationStatus = .idle
                if remoteBuildUnconfirmed {
                    creationNotice = CreationNotice(cause: .connection, title: L10n.t("maker.build.unconfirmed"),
                                                    detail: L10n.t("maker.checkBalance"), actions: [])
                } else {
                    reportCreationError(error, building: true)
                }
            }
            creationTask = nil
        }
    }

    func cancelRemotePreviewReview() {
        guard !remotePreviewBusy, remoteBuildStarted == nil, let active = remotePreview,
              let remote = maker as? RemoteRoomMaker else { return }
        if remoteBuildFailed {
            dismissRemotePreview()
            return
        }
        remotePreviewBusy = true
        creationNotice = nil
        Task { @MainActor in
            do {
                try await remote.cancelPreviewSession(sessionId: active.sessionId)
                guard remotePreview?.sessionId == active.sessionId else { return }
                remotePreviewBusy = false
                syncRemoteRoomsRemaining()
                dismissRemotePreview()
            } catch {
                guard remotePreview?.sessionId == active.sessionId else { return }
                remotePreviewBusy = false
                creationNotice = CreationNotice(text: L10n.t("maker.preview.cancelFailed"))
            }
        }
    }

    func dismissRemotePreview() {
        guard !remotePreviewBusy, remoteBuildStarted == nil || credits.pending == nil else { return }
        remoteBuildStarted = nil
        remoteBuildFailed = false
        remoteBuildUnconfirmed = false
        remotePreview = nil
        remotePreviewEditPrompt = ""
        creationNotice = nil
        refreshBalanceAfterChange()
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

    func dismissReadyNotice() {
        guard case .ready = creationStatus else { return }
        creationStatus = .idle
        showsResult = false
        if remoteBuildStarted != nil { dismissRemotePreview() }
    }

    func restartRemoteRoomDraft() {
        guard remoteBuildFailed, !remoteBuildUnconfirmed, let mode = lastRequest?.mode else { return }
        dismissRemotePreview()
        openComposer(mode)
    }

    func tryCreatedRoom() {
        guard case .ready(let id) = creationStatus else { return }
        selectRoom(id)
    }

    private func reportCreationError(_ error: Error, building: Bool = false) {
        let isRemote = maker is RemoteRoomMaker
        guard let notice = CreationNotice.failure(error, remote: isRemote) else { return }
        RoomMakerLog.write("room maker: notice \(notice.cause.rawValue)")
        creationNotice = building
            ? CreationNotice(cause: notice.cause, title: L10n.t("maker.build.failed"),
                             detail: notice.detail, actions: notice.actions.filter { $0 != .retry })
            : notice
        if let reason = error as? RoomMakerError {
            switch reason {
            case .rateLimited, .retryAfter, .signInRequired, .upgradeRequired, .serviceUnavailable: return
            default: break
            }
        }
        refreshBalanceAfterChange()
    }

    func renameRoom(_ room: RoomInfo, to name: String) {
        do { try RoomCatalog.rename(room, to: name, under: ownedRoot); reloadRooms() }
        catch { creationNotice = CreationNotice(text: L10n.t("maker.renameFailed")) }
    }

    func confirmDelete(_ room: RoomInfo) {
        guard room.isUserOwned, let directory = room.directory, RoomCatalog.owns(directory, under: ownedRoot),
              !loadingRoom, credits.pending == nil else { creationNotice = CreationNotice(text: L10n.t("maker.deleteFailed")); return }
        let remove = {
            if let remote = self.maker as? RemoteRoomMaker {
                Task { @MainActor in
                    do {
                        try await remote.deleteRoom(room)
                        self.reloadRooms()
                    } catch {
                        self.creationNotice = CreationNotice(text: L10n.t("maker.deleteFailed"))
                    }
                }
                return
            }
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
        if !UIShot.active && Bundle.main.bundleURL.pathExtension == "app" {
            openAtLoginEnabled = SMAppService.mainApp.status == .enabled
        }
        refreshStaleCallApps()
        let all = cameraAccess == .authorized ? Engine.cameras().map(CameraChoice.init) : []
        let fallback = readOnly && cameraAccess == .authorized ? engine.preferredCamera()?.uniqueID ?? "" : ""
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
        guard !readOnly, cameraAccess == .authorized, let engine, let dev = Engine.cameras().first(where: { $0.uniqueID == id }) else { return }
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

    func setLayerFraming(room: Double? = nil, person: Double? = nil) {
        guard !readOnly, !engineCamera.isEmpty, let engine else { return }
        let framing = LayerFraming(room: room ?? layerFraming.room, person: person ?? layerFraming.person)
        guard framing != layerFraming else { return }
        layerFraming = framing
        engine.queue.async { engine.stage?.layerFraming = framing }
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

    func restartCallCamera() {
        guard !readOnly, let engine else { return }
        engine.vcam.restart()
        refresh()
    }

    /// True when the app is running outside `/Applications` with an embedded call camera extension.
    var needsMoveToApplications: Bool {
        guard !UIShot.active else { return false }
        let hasExt = VirtualCam.embeddedExtensionID(in: Bundle.main.bundleURL) != nil
        return AppInstallLocation.needsMoveToApplications(bundleURL: Bundle.main.bundleURL, hasEmbeddedExtension: hasExt)
    }

    /// Turn the room effect on or off while retaining the camera's manual zoom.
    func setOn(_ value: Bool) {
        guard on != value else { return }
        on = value
        guard !readOnly else { return }
        engine?.queue.async { [weak self] in self?.engine?.matched = value }
    }

    var sendingVideo: Bool {
        callCameraLive || engine?.vcam.state == "enviando"
    }

    func toggle() {
        guard sendingVideo else {
            setOn(!on)
            return
        }
        if on {
            confirmCallChange(to: nil) { [weak self] in self?.setOn(false) }
        } else if let room, !loadingRoom {
            confirmCallChange(to: room) { [weak self] in self?.setOn(true) }
        }
    }

    /// A nil target means revealing the real background. Only an explicit click
    /// on the second button may change the video being sent.
    private func confirmCallChange(to target: RoomInfo?, apply: @escaping () -> Void) {
        guard let viewer else { return }
        let parent: NSWindow
        if let sheet = viewer.attachedSheet {
            // A newly generated room can be selected inside the creation sheet.
            guard case .ready(let id) = creationStatus, id == target?.id,
                  remotePreview != nil, sheet.attachedSheet == nil else { return }
            parent = sheet
        } else {
            parent = viewer
        }
        if !UIShot.active {
            viewer.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        let alert = NSAlert()
        if let target {
            alert.messageText = L10n.f("calls.useRoom", target.displayTitle)
            alert.informativeText = L10n.t("calls.useRoomDetail")
            if let image = roomPictures[target.id] { alert.icon = image }
        } else {
            alert.messageText = L10n.t("calls.reveal")
            alert.informativeText = L10n.t("calls.revealDetail")
        }
        let cancel = alert.addButton(withTitle: L10n.t("maker.cancel"))
        alert.addButton(withTitle: L10n.t(target == nil ? "menu.turn_room_off" : "ui.useRoom"))
        let originalID = roomID
        let wasOn = on
        // Keep Escape available even when Cancel is the default Return button.
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak cancel] event in
            guard event.keyCode == 53, let cancel, let window = cancel.window,
                  event.window === window else { return event }
            cancel.performClick(nil)
            return nil
        }
        alert.beginSheetModal(for: parent) { [weak self] response in
            if let escape { NSEvent.removeMonitor(escape) }
            guard response == .alertSecondButtonReturn, let self,
                  self.roomID == originalID, self.on == wasOn else { return }
            if let target, !self.rooms.contains(target) || self.loadingRoom { return }
            apply()
        }
        // AppKit assigns the alert's shortcuts when the sheet opens.
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
    }

    /// Fade the update prompt after inactivity. The selector stays available until View > Hide Controls.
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

/// With zoom above 1x, a drag on the picture moves it under the pointer, up to the picture's edge.
struct PictureDrag: View {
    @Environment(AppUIModel.self) private var model
    @State private var last = CGSize.zero

    var body: some View {
        GeometryReader { box in
            Button { model.closeStrip() } label: {
                Color.clear.contentShape(.rect)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityHidden(true)
            .pointerStyle(model.zoom > 1 ? .grabIdle : .default)
            .highPriorityGesture(DragGesture(minimumDistance: 2)
                .onChanged { drag in
                    move(drag.translation, in: box.size, ended: false)
                }
                .onEnded { drag in
                    move(drag.translation, in: box.size, ended: true)
                    last = .zero
                }, isEnabled: model.zoom > 1)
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

/// A brief occlusion during a window transition should not restart capture
/// and discard exposure and matte history. Closing or minimizing stops immediately.
final class PreviewVisibility {
    private var pendingHide: DispatchWorkItem?
    private var visible: Bool?
    private let apply: (Bool) -> Void

    init(apply: @escaping (Bool) -> Void) { self.apply = apply }

    func update(_ show: Bool, immediate: Bool = false) {
        pendingHide?.cancel()
        pendingHide = nil
        guard visible != show else { return }
        if show || immediate || visible == nil {
            visible = show
            apply(show)
        } else {
            let hide = DispatchWorkItem { [weak self] in self?.update(false, immediate: true) }
            pendingHide = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: hide)
        }
    }
}

var uiModel: AppUIModel?
private var shellMenus: ShellMenus?

/// Turn the bench window into the product window. bench: the development views (status line, old notice, calibration map), taken out.
func installProductUI(_ d: AppDelegate, directory: String, picture: PreviewSurfaceView, bench: [NSView]) {
    for v in bench { v.removeFromSuperview() }
    d.engine.map = nil; d.engine.hud = nil
    let w = d.window!
    w.styleMask.insert(.fullSizeContentView); w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden
    w.title = appDisplayName
    w.isReleasedWhenClosed = false                    // closing the window keeps the app (and the menu bar extra) alive
    w.collectionBehavior.insert(.fullScreenPrimary)
    let model = AppUIModel(engine: d.engine, setDir: directory)
    uiModel = model
    model.cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
    if model.cameraAccess == .notDetermined { model.togglePill() }
    if !isPackagedApp { model.recordClip = { [weak d] in if let d { toggleClipRecording(d) } } }      // the downloaded app has no test clips
    installViewer(w, model: model, picture: picture)
    w.center()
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
        let visibility = PreviewVisibility { visible in
            d.engine.queue.async { d.engine.previewVisible = visible; d.engine.updateCaptureDemand() }
        }
        func updateVisibility(_ visible: Bool, immediate: Bool = false) {
            if isOfficialBuild {
                d.engine.queue.async { d.engine.playout.setPreviewWindowVisible(visible) }
            }
            visibility.update(visible, immediate: immediate)
        }
        let nc = NotificationCenter.default
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didDeminiaturizeNotification] {
            nc.addObserver(forName: name, object: window, queue: .main) { _ in
                updateVisibility(window.occlusionState.contains(.visible) && !window.isMiniaturized)
            }
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            nc.addObserver(forName: name, object: window, queue: .main) { _ in
                updateVisibility(false, immediate: true)
            }
        }
        updateVisibility(window.occlusionState.contains(.visible))
        // Back from the browser or System Settings: read the camera extension again, and pick up a purchase made in the browser
        // (signed in and not bought yet only, at most once a minute).
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak model] _ in
            model?.refresh()
            Task { @MainActor in
                await AppAccount.shared.refreshIfWaitingForPurchase()
                if AppAccount.shared.mayUseCallCamera { await model?.refreshRemoteRooms() }
            }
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
    let site = URL(fileURLWithPath: platesDir).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("web")
    let photo = env["SHOT_PHOTO"] ?? site.appendingPathComponent("public/photos/ba-before-2.webp").path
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
