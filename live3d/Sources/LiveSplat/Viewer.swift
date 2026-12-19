import AppKit
import SwiftUI
import AVFoundation

enum FirstRunTip: Equatable {
    static let seenKey = "firstRunViewerTipsSeen"

    case camera, waitingForPreview, rooms, finished

    init(seen: Bool) { self = seen ? .finished : .camera }

    mutating func requestedCamera() {
        if self == .camera { self = .waitingForPreview }
    }

    mutating func displayedPreview() {
        if self == .waitingForPreview { self = .rooms }
    }

    static func roomTextKey(shelfOpen: Bool) -> String {
        shelfOpen ? "ui.firstRunRoomsShelf" : "ui.firstRunRooms"
    }

    func visible(cameraAvailable: Bool, roomsAvailable: Bool) -> Self? {
        switch self {
        case .camera where cameraAvailable: .camera
        case .rooms where roomsAvailable: .rooms
        default: nil
        }
    }
}

enum ViewerLayout {
    static let shelfHeight: CGFloat = 176

    static func picture(in size: CGSize, expanded: Bool) -> CGSize {
        let available = max(0, size.height - (expanded ? shelfHeight : 0))
        return CGSize(width: size.width, height: available)
    }

    static func expanded(_ frame: NSRect, visible: NSRect) -> NSRect {
        let growth = min(shelfHeight, max(0, visible.height - frame.height))
        var result = frame
        result.size.height += growth
        result.origin.y = max(visible.minY, frame.minY - growth)
        return result
    }
}

/// AppKit owns the view frame. Only the video layer is mirrored, around its center.
final class PreviewSurfaceView: NSView {
    let videoLayer = AVSampleBufferDisplayLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(videoLayer)
        layoutVideo()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        layoutVideo()
    }

    func setMirrored(_ mirrored: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.transform = mirrored ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        CATransaction.commit()
    }

    private func layoutVideo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        videoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }
}

struct CameraSurface: NSViewRepresentable {
    let picture: PreviewSurfaceView
    func makeNSView(context: Context) -> PreviewSurfaceView { picture }
    func updateNSView(_ view: PreviewSurfaceView, context: Context) {}
}

func installViewer(_ window: NSWindow, model: AppUIModel, picture: PreviewSurfaceView) {
    picture.setMirrored(model.mirrorPreview)
    model.onMirrorPreviewChange = { [weak picture] in picture?.setMirrored($0) }
    window.contentView = nil
    let host = NSHostingController(rootView: Viewer { CameraSurface(picture: picture) }.environment(model))
    host.sizingOptions = []
    window.contentViewController = host
    configureViewer(window, model: model, width: 960)
}

func configureViewer(_ window: NSWindow, model: AppUIModel, width: CGFloat) {
    window.toolbarStyle = .unified
    window.contentMinSize = NSSize(width: 608, height: 342)
    let folded = width * 9 / 16
    let height = folded + (model.ui.stripOpen ? ViewerLayout.shelfHeight : 0)
    let limit = UIShot.active ? height : (window.screen?.visibleFrame.height ?? height)
    window.setContentSize(NSSize(width: width, height: min(height, limit)))
    model.viewer = window
    model.shelfGrowth = model.ui.stripOpen ? max(0, window.frame.height - folded) : 0
}

extension AppUIModel {
    /// Resize at the input event, before SwiftUI measures the next layout.
    /// Undo only the height we added, even if the user resized the open window.
    func resizeViewer(expanded: Bool) {
        guard let window = viewer else { return }
        guard !window.styleMask.contains(.fullScreen) else {
            shelfGrowth = 0
            shelfShift = 0
            return
        }
        let frame = window.frame
        let visible = UIShot.active ? frame.insetBy(dx: -200, dy: -200) : window.screen?.visibleFrame ?? frame
        if expanded {
            let target = ViewerLayout.expanded(frame, visible: visible)
            window.setFrame(target, display: false)
            shelfGrowth = window.frame.height - frame.height
            shelfShift = window.frame.maxY - frame.maxY
        } else {
            var target = frame
            target.size.height = max(window.contentMinSize.height, frame.height - shelfGrowth)
            target.origin.y = max(visible.minY, frame.maxY - shelfShift - target.height)
            shelfGrowth = 0
            shelfShift = 0
            window.setFrame(target, display: false)
        }
    }

    var canCreate: Bool { credits.pending == nil && (remotePreview == nil || remoteBuildStarted != nil) && !remotePreviewBusy }

    func beginRename(_ room: RoomInfo?) {
        guard let room, room.isUserOwned else { return }
        proposedName = room.name
        renameTarget = room
    }
}

struct Viewer<Picture: View>: View {
    @Environment(AppUIModel.self) private var model
    @ViewBuilder var picture: () -> Picture

    var body: some View {
        let _ = LanguageStore.shared.revision
        @Bindable var model = model
        GeometryReader { space in
            let size = ViewerLayout.picture(in: space.size, expanded: model.ui.stripOpen)
            VStack(spacing: 0) {
                ZStack {
                    picture().allowsHitTesting(false)
                    if model.cameraAccess != .authorized, let room = model.room {
                        EmptyRoom(room: room)
                    }
                    PictureDrag()
                    FocusPullSheet()
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .overlay(alignment: .bottom) { bottom(size: size) }
                .overlay(alignment: .top) { notices }
                if model.ui.stripOpen { RoomShelf(width: space.size.width, showFirstRunTip: tip == .rooms) }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    model.pointerMoved(overControls: point.y < 110 || point.y > size.height - 84)
                case .ended:
                    model.pointerLeft()
                }
            }
        }
        .ignoresSafeArea()
        .toolbar {
            if model.creationStatus != .idle && model.composer == nil && model.variantPicker == nil {
                ToolbarItem(placement: .automatic) { CreationButton() }
            }
            ToolbarSpacer(.flexible, placement: .automatic)
            if model.callCameraLive || model.showsGuide ||
                (model.controlsVisible && model.cameraAccess == .authorized && model.callCamera != .notIncluded) {
                ToolbarItem(placement: .primaryAction) { CallsButton() }
                ToolbarSpacer(.fixed)
            }
            if model.controlsVisible && model.cameraAccess == .authorized {
                ToolbarItem(placement: .primaryAction) {
                    Button(L10n.t("ui.camera"), systemImage: "video") { model.showsCamera.toggle() }
                        .popover(isPresented: $model.showsCamera, arrowEdge: .bottom) { CameraOptions() }
                }
            }
        }
        .task(id: model.readOnly ? nil : AppAccount.shared.claims?.sub) {
            guard !model.readOnly, !UIShot.active else { return }
            model.remoteRoomsRemaining = nil
            model.remotePacks = []
            if AppAccount.shared.mayUseCallCamera { await model.refreshRemoteRooms() }
        }
        .onChange(of: model.roomID) { _, _ in finishRoomTip() }
        .onChange(of: model.callCameraLive) { _, live in if live { finishRoomTip() } }
        .onChange(of: model.cameraAccess) { _, access in
            if access == .denied || access == .restricted { finishRoomTip() }
        }
        .sheet(isPresented: $model.showsCallsSheet) { CallsSheet() }
        .sheet(isPresented: Binding(get: { model.composer != nil || model.remotePreview != nil || model.showBuyRooms ||
            model.creationNotice != nil }, set: { if !$0 { _ = model.escapeKey() } })) {
            RoomSheet()
        }
        .alert(L10n.t("maker.name"), isPresented: Binding(get: { model.renameTarget != nil }, set: { if !$0 { model.renameTarget = nil } }),
               presenting: model.renameTarget) { room in
            TextField(L10n.t("maker.name"), text: $model.proposedName)
            Button(L10n.t("maker.cancel"), role: .cancel) {}
            Button(L10n.t("maker.save")) { model.renameRoom(room, to: model.proposedName) }
                .disabled(model.proposedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert(L10n.f("maker.confirmDelete", model.deleteTarget?.name ?? ""),
               isPresented: Binding(get: { model.deleteTarget != nil }, set: { if !$0 { model.deleteTarget = nil } }),
               presenting: model.deleteTarget) { room in
            Button(L10n.t("maker.cancel"), role: .cancel) {}
            Button(L10n.t("maker.remove"), role: .destructive) { model.confirmDelete(room) }
        } message: { _ in
            if model.maker is RemoteRoomMaker { Text(L10n.t("maker.deleteBoth")) }
        }
    }

    @ViewBuilder private func bottom(size: CGSize) -> some View {
        if model.cameraAccess == .notDetermined {
            VStack(spacing: 8) {
                if tip == .camera { FirstRunTipChip(message: "ui.firstRunCamera") }
                Button(L10n.t("ui.previewCamera"), systemImage: "video") {
                    guard let request = model.requestCamera else { return }
                    model.firstRunTip.requestedCamera()
                    if model.firstRunTip == .waitingForPreview {
                        model.defaults.set(true, forKey: FirstRunTip.seenKey)
                    }
                    model.requestCamera = nil
                    request()
                }
                .buttonStyle(.glass).controlSize(.extraLarge).disabled(model.requestCamera == nil)
            }
            .padding(.bottom, 20)
        } else if model.variantPicker != nil {
            let layout = model.creationLayout
            let panel = layout.frame(.picker, in: size)
            VStack(spacing: CreationLayout.pickerGap) {
                VariantPickerCard(panel: panel.size)
                RoomControl(compact: true)
            }
            .padding(.bottom, 14)
        } else if model.controlsVisible && !model.ui.stripOpen {
            VStack(spacing: 8) {
                if tip == .rooms { FirstRunTipChip(message: FirstRunTip.roomTextKey(shelfOpen: false)) }
                RoomControl()
            }
            .padding(.bottom, 20)
        }
    }

    private var tip: FirstRunTip? {
        guard !UIShot.active, !model.readOnly, !model.callCameraLive, !model.showsCallsSheet,
              !model.showsGuide, !model.showsCamera, !ClipUI.shared.recording,
              model.notice == nil, model.creationStatus == .idle, model.composer == nil,
              model.variantPicker == nil, model.remotePreview == nil, !model.remotePreviewBusy,
              model.creationNotice == nil, !model.showBuyRooms, model.renameTarget == nil,
              model.deleteTarget == nil else { return nil }
        return model.firstRunTip.visible(
            cameraAvailable: model.cameraAccess == .notDetermined && model.requestCamera != nil,
            roomsAvailable: model.cameraAccess == .authorized && model.on && !model.loadingRoom
                && !model.focusPulling && model.filteredRooms.contains { $0.id != model.roomID }
        )
    }

    private func finishRoomTip() {
        if model.firstRunTip == .waitingForPreview || model.firstRunTip == .rooms {
            model.firstRunTip = .finished
        }
    }

    private var notices: some View {
        VStack(spacing: 8) {
            RecordingPill(compact: model.notice != nil)
            if model.cameraAccess == .denied || model.cameraAccess == .restricted {
                CameraAccessNotice()
            } else if let n = model.notice {
                Label(n.text, systemImage: n.symbol)
                    .font(.callout.weight(.medium)).lineLimit(2)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .glassEffect(.regular).allowsHitTesting(false)
            }
            SystemEffectsNotice()
            if model.controlsVisible && !model.idle { UpdateAvailablePill() }
        }
        .padding(.horizontal, 24).padding(.top, 60)
    }
}

private struct FirstRunTipChip: View {
    @Environment(AppUIModel.self) private var model
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Text(L10n.t(message)).font(.callout.weight(.medium))
            Button {
                model.firstRunTip = .finished
                model.defaults.set(true, forKey: FirstRunTip.seenKey)
            } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
                    .frame(width: 24, height: 24).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("ui.dismissFirstRunTip"))
            .help(L10n.t("ui.dismissFirstRunTip"))
        }
        .padding(.leading, 12).padding(.trailing, 5).padding(.vertical, 2)
        .glassEffect(.regular)
    }
}

private struct EmptyRoom: View {
    let room: RoomInfo
    @State private var image: NSImage?
    var body: some View {
        Color.black.overlay {
            if let image { Image(nsImage: image).resizable().scaledToFill() }
        }
        .task(id: room.id) { image = RoomCatalog.picture(for: room, thumbnail: false) }
    }
}

private struct RoomControl: View {
    @Environment(AppUIModel.self) private var model
    var compact = false

    var body: some View {
        HStack(spacing: 0) {
            arrow(-1)
            Button { model.togglePill() } label: {
                HStack(spacing: 9) {
                    if !model.on {
                        Image(systemName: "rectangle.slash")
                        Text(L10n.t("ui.room_off"))
                    } else {
                        if let image = model.roomPictures[model.roomID] {
                            Image(nsImage: image).resizable().scaledToFill()
                                .frame(width: 40, height: compact ? 22 : 28).clipShape(.rect(cornerRadius: 7))
                        }
                        Text(model.room?.displayTitle ?? L10n.t("ui.rooms")).lineLimit(1).frame(maxWidth: 200)
                    }
                    Image(systemName: "chevron.up").font(.caption.bold()).foregroundStyle(.secondary)
                }
                .font(.headline)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .help(L10n.t("ui.show_rooms"))
            arrow(1)
        }
        .buttonStyle(.plain).padding(.horizontal, 4)
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: compact ? 32 : 48)
        .glassEffect(.regular)
    }

    private func arrow(_ delta: Int) -> some View {
        Button { model.stepRoom(delta) } label: {
            Label(L10n.t(delta < 0 ? "ui.previous_room" : "ui.next_room"),
                  systemImage: delta < 0 ? "chevron.left" : "chevron.right")
                .labelStyle(.iconOnly).frame(width: 40, height: compact ? 32 : 48).contentShape(.rect)
        }
        .disabled(model.filteredRooms.isEmpty || (model.filteredRooms.count == 1 && model.filteredRooms.first?.id == model.roomID))
    }
}

extension RoomInfo {
    var displayTitle: String { isUserOwned ? name : localizedName.capitalized }
}

struct RoomShelf: View {
    @Environment(AppUIModel.self) private var model
    let width: CGFloat
    var showFirstRunTip = false

    nonisolated static func tileWidth(_ width: CGFloat) -> CGFloat { width < 900 ? 172 : (width - 100) / 6 }

    var body: some View {
        @Bindable var model = model
        let rooms = model.filteredRooms
        VStack(spacing: 13) {
            HStack(spacing: 12) {
                Picker(L10n.t("ui.rooms"), selection: $model.roomsFilter) {
                    Text(L10n.t("ui.included")).tag(AppUIModel.RoomsFilter.included)
                    Text(L10n.t("ui.yours")).tag(AppUIModel.RoomsFilter.yours)
                }.labelsHidden().pickerStyle(.segmented).frame(minWidth: 152).fixedSize()
                if showFirstRunTip {
                    FirstRunTipChip(message: FirstRunTip.roomTextKey(shelfOpen: true))
                }
                Spacer(minLength: 0)
                if model.roomsFilter == .yours {
                    Menu(model.balanceLabel) {
                        if model.maker is RemoteRoomMaker && !AppAccount.shared.mayUseCallCamera {
                            Button(L10n.t(AppAccount.shared.isSignedIn ? "account.buy" : "account.sign_in")) {
                                SettingsWindow.show(model: model, account: true)
                            }
                        } else {
                            Button(L10n.t("ui.buyMore")) { model.openBuyRooms() }
                        }
                    }.fixedSize().task { await model.refreshRemoteRooms() }
                }
                Button(L10n.t("ui.newRoom"), systemImage: "plus") { model.openComposer(.create) }
                    .disabled(!model.canCreate)
                Button(L10n.t("ui.hide_rooms"), systemImage: "chevron.down") { model.closeStrip() }
                    .labelStyle(.iconOnly).buttonBorderShape(.circle).controlSize(.large)
            }.padding(.horizontal, 20)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(rooms) { room in
                            RoomTile(room: room, width: Self.tileWidth(width)).id(room.id)
                        }
                    }.padding(.horizontal, 20).padding(.vertical, 5)
                }
                .frame(minHeight: 112) // Keep the header in place on an empty tab.
                .scrollIndicators(.hidden)
                .overlay {
                    if rooms.isEmpty { Text(L10n.t("ui.your_rooms_empty")).foregroundStyle(.secondary) }
                }
                .task {
                    // Wait for the native scroll view to establish its document bounds.
                    await Task.yield()
                    if !Task.isCancelled { proxy.scrollTo(model.roomID, anchor: .center) }
                }
                .onChange(of: width) { _, _ in proxy.scrollTo(model.ui.focusedRoom ?? model.roomID) }
                .onChange(of: model.ui.focusedRoom ?? model.roomID) { _, id in proxy.scrollTo(id) }
                .onChange(of: rooms.map(\.id)) { _, ids in
                    if let id = ids.contains(model.roomID) ? model.roomID : ids.first { proxy.scrollTo(id) }
                }
            }
        }
        .frame(width: width, height: ViewerLayout.shelfHeight)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct RoomTile: View {
    @Environment(AppUIModel.self) private var model
    let room: RoomInfo
    let width: CGFloat

    var body: some View {
        let current = model.on && model.roomID == room.id
        let focused = model.ui.focusedRoom == room.id
        Button { model.selectRoom(room.id) } label: {
            VStack(spacing: 7) {
                Group {
                    if let picture = model.roomPictures[room.id] {
                        Image(nsImage: picture).resizable().scaledToFill()
                    } else { Color.secondary.opacity(0.2).overlay { Image(systemName: room.symbol) } }
                }
                .frame(width: width, height: 80).clipShape(.rect(cornerRadius: 10))
                .overlay {
                    if current || focused || model.ui.highlighted == room.id {
                        RoundedRectangle(cornerRadius: 13)
                            .stroke(current || focused ? Color.accentColor : .secondary,
                                    style: StrokeStyle(lineWidth: current ? 3 : 2, dash: focused && !current ? [5] : []))
                            .padding(-3)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if current {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 18, weight: .medium))
                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor).padding(6)
                    }
                }
                .overlay { if model.loadingRoomID == room.id { ProgressView().controlSize(.small) } }
                Text(room.displayTitle).font(.callout).fontWeight(current ? .semibold : .regular)
                    .lineLimit(1).frame(width: width)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(room.displayTitle)
        .accessibilityAddTraits(current ? .isSelected : [])
        .help(room.displayTitle)
        .onHover { model.hoverTile($0 ? room.id : nil) }
        .contextMenu { if room.isUserOwned { actions } }
        .overlay(alignment: .topTrailing) {
            if room.isUserOwned {
                Menu { actions } label: {
                    Image(systemName: "ellipsis.circle.fill").font(.system(size: 19))
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.65))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(L10n.t("ui.more")).padding(6)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        Button(L10n.t("maker.rename")) { model.beginRename(room) }
        Button(L10n.t("ui.copy")) { model.openComposer(.edit(room)) }.disabled(!model.canCreate)
        Button(L10n.t("maker.delete"), role: .destructive) { model.deleteTarget = room }
    }
}

private struct CameraOptions: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            Picker(L10n.t("ui.camera"), selection: Binding(get: { model.current }, set: model.pick)) {
                if model.current.isEmpty { Text(L10n.t("ui.no_camera")).tag("") }
                ForEach(model.cameras) { camera in Text(camera.name).tag(camera.id) }
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text(L10n.t("ui.people")).font(.headline)
                Picker(L10n.t("ui.people"), selection: $model.hidePeopleBehind) {
                    Text(L10n.t("ui.only_me")).tag(true)
                    Text(L10n.t("ui.everyone")).tag(false)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
            }
            VStack(spacing: 4) {
                framingHeader("ui.zoom_camera", symbol: "crop",
                              value: model.zoom.formatted(.number.precision(.fractionLength(0...2))) + "×")
                Slider(value: Binding(get: { model.zoom }, set: model.setZoom), in: ManualZoom.range)
                    .accessibilityLabel(L10n.t("ui.zoom_camera")).disabled(model.engineCamera.isEmpty)
            }
            framingSlider("ui.zoom_background", symbol: "photo", value: model.layerFraming.backgroundScale(cameraScale: model.zoom),
                          range: 1...(model.zoom * LayerFraming.roomRange.upperBound), reset: model.zoom) {
                model.setLayerFraming(room: $0 / model.zoom)
            }
            framingSlider("ui.zoom_person", symbol: "person.crop.square", value: model.layerFraming.person, range: LayerFraming.personRange, reset: 1) {
                model.setLayerFraming(person: $0)
            }
            Divider()
            HStack {
                Text(L10n.t("settings.mirror_preview"))
                Spacer()
                Toggle(L10n.t("settings.mirror_preview"), isOn: $model.mirrorPreview)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            Text(L10n.t("settings.mirror_preview_help")).font(.callout).foregroundStyle(.secondary).padding(.top, -10)
        }.padding(18).frame(width: 292)
    }

    private func framingHeader(_ key: String, symbol: String, value: String, canReset: Bool = false,
                               reset: (() -> Void)? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(L10n.t(key)).font(.headline)
            Spacer(minLength: 4)
            Text(value).foregroundStyle(.secondary).monospacedDigit()
            if let reset {
                Button(action: reset) {
                    Image(systemName: "arrow.counterclockwise").frame(width: 18)
                }
                .buttonStyle(.plain)
                .help(L10n.t("ui.zoom_reset"))
                .accessibilityLabel(L10n.f("ui.zoom_reset_named", L10n.t(key)))
                .disabled(!canReset)
            } else {
                Color.clear.frame(width: 18, height: 0).accessibilityHidden(true)
            }
        }
    }

    private func framingSlider(_ key: String, symbol: String, value: Double, range: ClosedRange<Double>, reset: Double,
                               set: @escaping (Double) -> Void) -> some View {
        VStack(spacing: 4) {
            framingHeader(key, symbol: symbol,
                          value: value.formatted(.percent.precision(.fractionLength(0))),
                          canReset: value != reset) {
                set(reset)
            }
            Slider(value: Binding(get: { value }, set: set), in: range, step: 0.01)
                .accessibilityLabel(L10n.t(key))
        }
        .disabled(model.engineCamera.isEmpty)
    }
}
