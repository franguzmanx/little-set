// The rooms interface of the main window: the picture is the interface. At rest only the room's name shows, in a small glass capsule
// at the bottom. A click on it raises a glass strip of rooms (about 23% of the window height); a room under the pointer is shown
// live until the pointer leaves the strip, a click keeps it. Arrows at the sides and the ← → keys change rooms. The `···` button at
// the top right holds what is changed less often: camera, who is in the picture, zoom, room off, Settings. A "Live in <app>" badge
// shows at the top left while a call gets the picture.
//
// RoomsUIState is the whole behaviour as a value with no AppKit in it (RoomTests/RoomsUIStateTests). AppUIModel owns one and carries
// out its actions on the engine. The views below only read it and send it events.
import AppKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: State

/// What the rooms interface shows and what it asks the engine to do. One event in, at most one action out.
struct RoomsUIState: Equatable {
    enum Action: Equatable {
        case show(String)       // show this room in the picture for now (a preview, or back to the kept room); nothing is saved
        case commit(String)     // the owner chose this room: load it, remember it
    }

    /// Rooms that can be shown, in strip order. Coming-soon rooms are not here.
    private(set) var rooms: [String]
    /// The room the owner chose (and the one calls get).
    var committed: String
    /// The room shown for now because the pointer rests on its tile.
    private(set) var previewing: String?
    private(set) var stripOpen = false
    private(set) var menuOpen = false
    /// The call camera is sending: nothing may change the room on its own.
    private(set) var callLive = false

    init(rooms: [String], committed: String) {
        self.rooms = rooms; self.committed = committed
    }

    /// The room the picture should show now.
    var shown: String { previewing ?? committed }
    /// The left and right arrows show on window hover, never with the strip or the menu open.
    var arrowsAllowed: Bool { !stripOpen && !menuOpen && rooms.count > 1 }

    mutating func setRooms(_ ids: [String]) -> Action? {
        rooms = ids
        if let p = previewing, !ids.contains(p) { return endPreview() }
        return nil
    }

    /// The room-name capsule: opens or closes the strip. Opening it closes the `···` menu.
    mutating func togglePill() -> Action? {
        menuOpen = false
        if stripOpen { return closeStrip() }
        stripOpen = true
        return nil
    }

    mutating func closeStrip() -> Action? {
        guard stripOpen else { return nil }
        stripOpen = false
        return endPreview()
    }

    /// The pointer rests on a tile. Never while a call gets the picture, never with the room off or a test clip recording
    /// (`allowed` false), and only for a room that can be shown.
    mutating func hover(_ id: String, allowed: Bool = true) -> Action? {
        guard stripOpen, !callLive, allowed, rooms.contains(id), id != shown else { return nil }
        previewing = id == committed ? nil : id
        return .show(id)
    }

    /// The pointer left the strip (or the strip closed): back to the kept room.
    mutating func endPreview() -> Action? {
        guard previewing != nil else { return nil }
        previewing = nil
        return .show(committed)
    }

    /// A click on a tile keeps that room and closes the strip.
    mutating func select(_ id: String) -> Action? {
        guard rooms.contains(id) else { return nil }
        stripOpen = false; menuOpen = false; previewing = nil
        committed = id
        return .commit(id)
    }

    /// The arrows and the ← → keys: the next or previous room, round at the ends. The strip stays as it is.
    mutating func step(_ delta: Int) -> Action? {
        guard !rooms.isEmpty, delta != 0 else { return nil }
        let n = rooms.count
        let i = rooms.firstIndex(of: committed) ?? (delta > 0 ? -1 : 0)
        let next = rooms[((i + delta) % n + n) % n]
        let wasPreviewing = previewing != nil
        previewing = nil
        guard next != committed else { return wasPreviewing ? .show(committed) : nil }
        committed = next
        return .commit(next)
    }

    /// The `···` button. Opening the menu closes the strip.
    mutating func toggleMenu() -> Action? {
        menuOpen.toggle()
        return menuOpen ? closeStrip() : nil
    }

    mutating func closeMenu() { menuOpen = false }

    /// Escape closes the menu first, then the strip. handled false: nothing was open, the key goes on (full screen uses it).
    mutating func escape() -> (handled: Bool, action: Action?) {
        if menuOpen { menuOpen = false; return (true, nil) }
        if stripOpen { return (true, closeStrip()) }
        return (false, nil)
    }

    /// A click on the picture itself closes whatever floats over it.
    mutating func dismissAll() -> Action? {
        menuOpen = false
        return closeStrip()
    }

    /// A call starts while a room is previewed: the call gets the kept room at once, and no new preview starts until it ends.
    mutating func setCallLive(_ live: Bool) -> Action? {
        callLive = live
        return live ? endPreview() : nil
    }
}

// MARK: Live badge

enum LiveBadge {
    /// Apps that exist only for calls. A browser is not here: one is always open, so it says nothing about the call.
    static let callApps: [String: String] = [
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams2": "Teams",
        "com.microsoft.teams": "Teams",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.hnc.Discord": "Discord",
        "net.whatsapp.WhatsApp": "WhatsApp",
        "com.gather.GatherV2": "Gather",
        "com.gather.Gather": "Gather",
        "com.apple.FaceTime": "FaceTime",
        "Cisco-Systems.Spark": "Webex",
        "com.skype.skype": "Skype",
    ]

    /// The name for "Live in <app>". macOS does not say which app reads a camera, so this is a guess that is only made when it is
    /// safe: exactly one call app runs. Otherwise nil, and the badge says "Live".
    static func appName(runningBundleIDs: [String]) -> String? {
        let names = Set(runningBundleIDs.compactMap { callApps[$0] })
        return names.count == 1 ? names.first : nil
    }

    static func currentAppName() -> String? {
        if let forced = UIShot.env["LIVE_APP"] { return forced.isEmpty ? nil : forced }
        return appName(runningBundleIDs: NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }
}

// MARK: Focus pull

/// The room change in the window: the picture goes soft for a moment and comes back sharp in the new room (about 350 ms), as a
/// lens pulling focus. A sheet of the system's blur material over the picture fades in, the new room lands under it, and it fades
/// out: a blur and a crossfade in one. It is drawn over the window only; the picture a call gets is never touched.
/// (A Core Image blur on the video layer itself turned the whole window white in the window server: not used.)
enum FocusPull {
    static let rise: TimeInterval = 0.12        // soft, then the new room lands under it (Engine.switchRoom swapDelay)
    static let fall: TimeInterval = 0.23        // back to sharp
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// The sheet FocusPull fades in and out, under every control.
struct FocusPullSheet: View {
    @Environment(AppUIModel.self) private var model
    var body: some View {
        Rectangle().fill(.ultraThinMaterial)
            .opacity(model.focusPulling ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: Views

/// Everything of the rooms interface over the picture: the capsule, the strip, the arrows, `···` and its menu, the live badge.
struct RoomsChrome: View {
    @Environment(AppUIModel.self) private var model

    static func stripHeight(for size: CGSize) -> CGFloat { (size.height * 0.23).rounded() }
    static func tileWidth(for size: CGSize) -> CGFloat { max(104, (size.width * 0.155).rounded()) }

    var body: some View {
        let _ = LanguageStore.shared.revision
        let ui = model.ui
        let hovering = model.controlsVisible && !model.idle
        GeometryReader { box in
            let size = box.size
            let strip = Self.stripHeight(for: size)
            ZStack {
                // Top left: live in a call. Clear of the window's three buttons.
                if model.callCameraLive {
                    LiveBadgeView(app: model.liveAppName)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.leading, 84).padding(.top, 9)
                        .transition(.opacity)
                }

                if model.controlsVisible {
                    // Left and right arrows: on window hover, never over the open strip.
                    if hovering && ui.arrowsAllowed && model.composer == nil {
                        HStack {
                            ArrowButton(delta: -1)
                            Spacer(minLength: 0)
                            ArrowButton(delta: 1)
                        }
                        .padding(.horizontal, 12)
                        .frame(maxHeight: .infinity)
                        .transition(.opacity)
                    }

                    if ui.menuOpen {
                        RoomsMenu()
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(.trailing, 12).padding(.top, 56)
                            .transition(.scale(scale: 0.9, anchor: .topTrailing).combined(with: .opacity))
                            .zIndex(5)
                    }

                    // Bottom: the strip, and the capsule above it.
                    if ui.stripOpen && model.composer == nil {
                        RoomStrip(height: strip, tileWidth: Self.tileWidth(for: size), maxWidth: size.width - 20)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, 10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    VStack(spacing: 8) {
                        if let message = model.creationNotice {
                            HStack {
                                Text(message).font(.callout)
                                Button { model.creationNotice = nil } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).accessibilityLabel(L10n.t("maker.dismiss"))
                            }
                            .padding(.horizontal, 14).padding(.vertical, 8).roomGlass(Capsule())
                        }
                        if let mode = model.composer {
                            RoomComposer(mode: mode).id(mode.editing)
                                .frame(width: min(460, size.width * 0.90))
                        } else { CreationPill() }
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, model.composer != nil ? size.height * 0.12 : (ui.stripOpen ? strip + 20 : 14))
                }

                // Top right: the recording pill (development builds, stays with the controls hidden), the update pill, `···`.
                HStack(spacing: 10) {
                    RecordingPill(compact: model.notice != nil)
                    if model.controlsVisible && (hovering || ui.menuOpen) {
                        UpdateAvailablePill()
                        MoreButton().transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.trailing, 12).padding(.top, 10)
            }
            .frame(width: size.width, height: size.height)
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: ui.stripOpen)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: ui.menuOpen)
        .animation(.easeOut(duration: 0.2), value: hovering)
        .animation(.easeOut(duration: 0.25), value: model.callCameraLive)
    }
}

/// The room's name in a glass capsule. ▴ the strip is closed, ▾ it is open.
struct RoomPill: View {
    @Environment(AppUIModel.self) private var model
    @State private var hovered = false

    var body: some View {
        let _ = LanguageStore.shared.revision
        let open = model.ui.stripOpen
        let name = model.on ? (model.room?.localizedName ?? L10n.t("ui.rooms")) : L10n.t("ui.room_off")
        Button { model.togglePill() } label: {
            HStack(spacing: 7) {
                if model.loadingRoomID != nil {
                    ProgressView().controlSize(.mini)
                }
                Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Image(systemName: open ? "chevron.down" : "chevron.up")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 15).frame(height: 32)
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
            .scaleEffect(hovered ? 1.04 : 1)
            .animation(.easeOut(duration: 0.16), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(L10n.t("ui.rooms"))
        .accessibilityValue(name)
        .accessibilityHint(L10n.t(open ? "ui.hide_rooms" : "ui.show_rooms"))
        .help(L10n.t(open ? "ui.hide_rooms" : "ui.show_rooms"))
    }
}

private extension View {
    @ViewBuilder func roomGlass<S: Shape>(_ shape: S) -> some View {
        if #available(macOS 26, *) { glassEffect(.regular, in: shape) }
        else { background(.regularMaterial, in: shape) }
    }
}

private struct CreationPill: View {
    @Environment(AppUIModel.self) var model

    var body: some View {
        switch model.creationStatus {
        case .idle: RoomPill()
        case .ready:
            Button(L10n.t("maker.ready")) { model.tryCreatedRoom() }
                .buttonStyle(.plain).font(.callout.weight(.semibold))
                .padding(.horizontal, 16).frame(height: 32).roomGlass(Capsule())
        case .countdown(let second): working(L10n.f("maker.countdown", second), nil)
        case .working(let editing, let fraction): working(L10n.t(editing ? "maker.changing" : "maker.making"), fraction)
        }
    }

    private func working(_ label: String, _ fraction: Double?) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.mini)
            Text(label).font(.callout.weight(.semibold))
            Button { model.cancelRoomCreation() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel(L10n.t("maker.cancel"))
        }
        .padding(.horizontal, 14).frame(height: 32).roomGlass(Capsule())
    }
}

private struct RoomComposer: View {
    @Environment(AppUIModel.self) var model
    let mode: AppUIModel.Composer
    @State private var prompt = ""
    @State private var photo: RoomPhotoInput?
    @State private var dropID = UUID()
    @State private var showingPhoto = UIShot.active && UIShot.env["UI_STATE"] == "photo"
    @FocusState private var focused: Bool
    private static let photoTypes: [UTType] = [.png, .jpeg, .heic]

    private var photoLabel: String {
        switch photo {
        case .file(let url): return url.lastPathComponent
        case .image: return L10n.t("maker.photoAdded")
        default: return L10n.t("maker.guidance")
        }
    }

    var body: some View {
        let left = model.credits.previewRoomCreditsRemaining
        let total = model.credits.previewRoomCreditsTotal
        let count = left == 0 ? L10n.f("maker.zero", total) : L10n.f("maker.count", total - left + 1, total)
        VStack(spacing: 9) {
            TextField(L10n.t(mode.editing ? "maker.editPrompt" : "maker.prompt"), text: $prompt)
                .textFieldStyle(.plain).focused($focused).onSubmit(submit)
                .padding(.horizontal, 15).padding(.vertical, 10)
                .background(.primary.opacity(0.09), in: .capsule)
            if showingPhoto {
                Text(photoLabel).font(.callout)
                    .lineLimit(2)
                HStack {
                    Button(L10n.t("maker.take")) { model.submitRoom(prompt: prompt, photo: .camera) }.disabled(left == 0)
                    Button(L10n.t("maker.choose")) { choosePhoto() }
                }
            }
            HStack {
                if mode.editing || showingPhoto {
                    Button(L10n.t("maker.cancel")) { model.composer = nil }
                } else {
                    Button(L10n.t("maker.usePhoto")) { showingPhoto = true }
                }
                Spacer(minLength: 4)
                Button { submit() } label: {
                    Text(left == 0 ? count : L10n.t(mode.editing ? "maker.changeIt" : "maker.make") + " · " + count)
                        .font(.callout.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                        .foregroundStyle(.black).background(.white.opacity(0.94), in: .capsule)
                }
                .disabled(left == 0)
            }
            .buttonStyle(.plain)
        }
        .padding(14).roomGlass(RoundedRectangle(cornerRadius: 26))
        .onAppear { focused = true }
        .onExitCommand { model.composer = nil }
        .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in
            guard !mode.editing, let provider = providers.first else { return false }
            let file = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let type = file ? UTType.fileURL : .image
            let request = UUID()
            dropID = request
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { bytes, _ in
                let input: RoomPhotoInput?
                if file, let bytes, let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL,
                   let kind = UTType(filenameExtension: url.pathExtension), Self.photoTypes.contains(where: { kind.conforms(to: $0) }) {
                    input = .file(url)
                } else if !file, let bytes { input = .image(bytes) }
                else { input = nil }
                DispatchQueue.main.async {
                    guard dropID == request else { return }
                    if let input { photo = input; showingPhoto = true }
                    else { model.creationNotice = L10n.t("maker.photoTypes") }
                }
            }
            return true
        }
        .onDisappear { dropID = UUID() }
    }

    private func submit() {
        guard model.credits.previewRoomCreditsRemaining > 0 else { return }
        model.submitRoom(prompt: prompt, photo: photo)
    }

    private func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.photoTypes
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            if response == .OK, let url = panel.url { dropID = UUID(); photo = .file(url) }
        }
    }
}

/// Personal and installed rooms share a horizontally scrolling strip.
struct RoomStrip: View {
    @Environment(AppUIModel.self) private var model
    let height: CGFloat, tileWidth: CGFloat, maxWidth: CGFloat

    var body: some View {
        let rooms = model.rooms
        let tileHeight = (tileWidth * 9 / 16).rounded()
        // Each tile carries 3 points around it for the selection ring (StripTile).
        let content = CGFloat(rooms.count + 1) * (tileWidth + 6) + CGFloat(rooms.count) * 8 + 20
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Button { model.openComposer(.create) } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "plus").font(.headline)
                        Text(L10n.t("maker.new")).font(.caption.weight(.semibold))
                    }
                    .frame(width: tileWidth, height: tileHeight)
                    .background(.white.opacity(0.14), in: .rect(cornerRadius: 11))
                    .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.25)) }
                    .padding(3)
                }
                .buttonStyle(.plain)
                ForEach(rooms) { room in
                    StripTile(room: room, picture: model.roomPictures[room.id], width: tileWidth, height: tileHeight,
                              selected: model.on && room.id == model.roomID,
                              loading: room.id == model.loadingRoomID)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: height)
        }
        .scrollIndicators(.never)
        .frame(width: min(content, maxWidth), height: height)
        .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
        .onHover { inside in if !inside { model.leaveStrip() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("ui.rooms"))
    }
}

/// One room in the strip: its picture, its name at the bottom left, a white ring when it is the kept room.
struct StripTile: View {
    @Environment(AppUIModel.self) private var model
    let room: RoomInfo, picture: NSImage?
    let width: CGFloat, height: CGFloat
    let selected: Bool, loading: Bool
    @State private var hovered = false

    @State private var renaming = false
    @State private var deleting = false
    @State private var name = ""

    var body: some View {
        let _ = LanguageStore.shared.revision
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let title = room.localizedName
        Button { model.selectRoom(room.id) } label: {
            ZStack(alignment: .bottomLeading) {
                Group {
                    if room.available {
                        if let picture { Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill) }
                        else { Rectangle().fill(.gray.gradient) }
                    } else {
                        Rectangle().fill(Color.primary.opacity(0.08))
                    }
                }
                .frame(width: width, height: height)
                .clipped()
                LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 11, weight: .semibold))
                    if !room.available { Text(L10n.t("ui.coming_soon")).font(.system(size: 10)) }
                }
                .lineLimit(1)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
                .padding(.leading, 8).padding(.bottom, 6)
                if loading {
                    ZStack { Color.black.opacity(0.3); ProgressView().controlSize(.small).tint(.white) }
                }
            }
            .frame(width: width, height: height)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.22), lineWidth: 1) }
            // White ring with a soft dark edge, so it reads on light glass as well as dark.
            .overlay { if selected { shape.inset(by: -3).strokeBorder(.white, lineWidth: 2).shadow(color: .black.opacity(0.45), radius: 1.5) } }
            .padding(3)
            .scaleEffect(hovered && room.available ? 1.03 : 1)
            .animation(.easeOut(duration: 0.18), value: hovered)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!room.available)
        .overlay(alignment: .topTrailing) {
            if hovered && room.isUserOwned {
                Button(L10n.t("maker.change")) { model.openComposer(.edit(room)) }
                    .font(.caption2.weight(.semibold)).buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule).tint(.black.opacity(0.65)).padding(7)
            }
        }
        .contextMenu {
            if room.isUserOwned {
                Button(L10n.t("maker.change")) { model.openComposer(.edit(room)) }
                Button(L10n.t("maker.rename")) { name = room.name; renaming = true }
                Button(L10n.t("maker.delete"), role: .destructive) { deleting = true }
            }
        }
        .alert(L10n.t("maker.rename"), isPresented: $renaming) {
            TextField(L10n.t("maker.name"), text: $name)
            Button(L10n.t("maker.cancel"), role: .cancel) {}
            Button(L10n.t("maker.save")) { model.renameRoom(room, to: name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert(L10n.f("maker.confirmDelete", title), isPresented: $deleting) {
            Button(L10n.t("maker.cancel"), role: .cancel) {}
            Button(L10n.t("maker.remove"), role: .destructive) { model.confirmDelete(room) }
        }
        .onHover { hovered = $0 }
        // A short rest on the tile before the room is shown, so a pointer sweeping across the strip does not load every room.
        .task(id: hovered) {
            guard hovered, room.available else { return }
            try? await Task.sleep(for: .milliseconds(160))
            if !Task.isCancelled { model.hoverTile(room.id) }
        }
        .accessibilityLabel(room.available ? title : L10n.f("ui.coming_soon_label", title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// ‹ and › at the sides of the window.
struct ArrowButton: View {
    @Environment(AppUIModel.self) private var model
    let delta: Int

    var body: some View {
        let _ = LanguageStore.shared.revision
        let label = L10n.t(delta < 0 ? "ui.previous_room" : "ui.next_room")
        Button { model.stepRoom(delta) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 24, height: 24)
        }
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .buttonStyle(.glass)
        .accessibilityLabel(label)
        .help(label)
    }
}

/// `···` at the top right.
struct MoreButton: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        let _ = LanguageStore.shared.revision
        Button { model.toggleMenu() } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .bold))
                .frame(width: 24, height: 24)
        }
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .buttonStyle(.glass)
        .accessibilityLabel(L10n.t("ui.more"))
        .help(L10n.t("ui.more"))
    }
}

/// The menu under `···`: camera, who is in the picture, zoom, room off, Settings. Everything the old window had on its edges.
struct RoomsMenu: View {
    @Environment(AppUIModel.self) private var model

    /// The steps of the zoom control: ManualZoom's own range (1x to 1.5x), so no step promises more than the picture can do.
    static let zoomSteps: [Double] = [ManualZoom.range.lowerBound, 1.25, ManualZoom.range.upperBound]

    var body: some View {
        let _ = LanguageStore.shared.revision
        VStack(alignment: .leading, spacing: 2) {
            MenuHeading(L10n.t("ui.camera"))
            if model.cameras.isEmpty {
                MenuRow(title: L10n.t("ui.no_camera"), enabled: false) {}
            } else {
                ForEach(model.cameras) { cam in
                    MenuRow(title: cam.name, symbol: cam.symbol, checked: cam.id == model.current) {
                        model.pick(cam.id)
                    }
                }
            }

            MenuHeading(L10n.t("ui.who_in_picture"))
            GlassSegments(label: L10n.t("ui.people_accessibility"),
                          options: [(true, L10n.t("ui.only_me")), (false, L10n.t("ui.everyone"))],
                          selection: model.hidePeopleBehind) { model.hidePeopleBehind = $0 }
                .padding(.horizontal, 6).padding(.bottom, 4)

            MenuHeading(L10n.t("ui.zoom"))
            GlassSegments(label: L10n.t("ui.zoom"), options: Self.zoomSteps.map { ($0, Self.label($0)) },
                          selection: Self.nearestStep(model.zoom)) { model.setZoom($0) }
                .padding(.horizontal, 6).padding(.bottom, 4)
                .disabled(model.engineCamera.isEmpty)
                .help(model.engineCamera.isEmpty ? L10n.t("ui.zoom_needs_camera") : "")

            Divider().padding(.horizontal, 6).padding(.vertical, 4)
            MenuRow(title: L10n.t(model.on ? "menu.turn_room_off" : "menu.turn_room_on")) {
                model.closeMenu(); model.toggle()
            }
            MenuRow(title: L10n.t("menu.settings"), shortcut: "⌘,") {
                model.closeMenu(); SettingsWindow.show(model: model)
            }
        }
        .padding(8)
        .frame(width: 236)
        .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
    }

    static func nearestStep(_ zoom: Double) -> Double {
        zoomSteps.min { abs($0 - zoom) < abs($1 - zoom) } ?? 1
    }

    static func label(_ v: Double) -> String {
        v.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).precision(.fractionLength(0...2))) + "×"
    }
}

/// A choice of two or three in the menu: a sunken glass track and a bright thumb on the chosen one, as in the approved mock. The
/// system segmented control drew its chosen segment too faint over the glass to read.
private struct GlassSegments<Value: Hashable>: View {
    let label: String
    let options: [(Value, String)]
    let selection: Value
    let choose: (Value) -> Void
    @Environment(\.isEnabled) private var enabled
    @Namespace private var thumb

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { value, title in
                let on = value == selection
                Button { choose(value) } label: {
                    Text(title)
                        .font(.system(size: 12, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Color.black.opacity(0.85) : Color.primary.opacity(0.85))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity).frame(height: 24)
                        .background {
                            if on {
                                Capsule().fill(.white.opacity(0.92))
                                    .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.black.opacity(0.22), in: .capsule)
        .overlay { Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 0.5) }
        .opacity(enabled ? 1 : 0.5)
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

private struct MenuHeading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold)).kerning(0.4)
            .foregroundStyle(Color.helpText)
            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct MenuRow: View {
    let title: String
    var symbol: String? = nil
    var checked = false
    var shortcut: String? = nil
    var enabled = true
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol).font(.system(size: 12)).frame(width: 16) }
                Text(title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                if checked { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)) }
                if let shortcut { Text(shortcut).foregroundStyle(Color.helpText) }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10).frame(height: 28)
            .contentShape(.rect)
            .background(hovered && enabled ? Color.primary.opacity(0.12) : .clear, in: .rect(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

/// Top left while a call gets the picture: a green dot and "Live in Zoom" (or "Live" when the app is not known).
struct LiveBadgeView: View {
    let app: String?

    var body: some View {
        let _ = LanguageStore.shared.revision
        let text = app.map { L10n.f("ui.live_in", $0) } ?? L10n.t("ui.live")
        HStack(spacing: 6) {
            Circle().fill(Color.green).frame(width: 7, height: 7)
                .shadow(color: .green.opacity(0.6), radius: 3)
            Text(text).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 10).frame(height: 24)
        .glassEffect(.regular, in: .capsule)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}
