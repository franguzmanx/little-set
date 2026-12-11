// The rooms interface of the main window: the picture is the interface. At rest only the room's name shows, in a small glass capsule
// at the bottom. A click on it opens the room list (where it opens depends on CreationLayout below). The pointer over a room tile
// only draws a soft ring on that tile: it never changes the room in the picture (L020). Only a click keeps a room. Arrows at the
// sides and the left and right keys change rooms. The `···` button at the top right holds what is changed less often: camera, who is
// in the picture, zoom, room off, Settings. A "Live in <app>" badge shows at the top left while a call gets the picture.
//
// Nothing here may cover the face. CreationLayout places every panel (room list, composer, wait card, failure notice) outside
// CreationLayout.faceZone, and RoomTests checks that for every layout at several window sizes.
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
        case commit(String)     // the owner chose this room: load it, remember it
    }

    /// Rooms that can be shown, in list order. Coming-soon rooms are not here.
    private(set) var rooms: [String]
    /// The room the owner chose: the one in the picture and the one calls get.
    var committed: String
    /// The tile under the pointer. It is drawn with a ring and nothing else: hover never changes the room (L020).
    private(set) var highlighted: String?
    private(set) var stripOpen = false
    private(set) var menuOpen = false

    init(rooms: [String], committed: String) {
        self.rooms = rooms; self.committed = committed
    }

    /// The room the picture shows. Always the kept room: there are no hover previews.
    var shown: String { committed }
    /// The left and right arrows show on window hover, never with the room list or the menu open.
    var arrowsAllowed: Bool { !stripOpen && !menuOpen && rooms.count > 1 }

    mutating func setRooms(_ ids: [String]) {
        rooms = ids
        if let h = highlighted, !ids.contains(h) { highlighted = nil }
    }

    /// The room-name capsule: opens or closes the room list. Opening it closes the `···` menu.
    mutating func togglePill() {
        menuOpen = false
        if stripOpen { closeStrip() } else { stripOpen = true }
    }

    mutating func closeStrip() {
        stripOpen = false
        highlighted = nil
    }

    /// The pointer moved onto a tile (or off every tile with nil). Only the ring moves.
    mutating func hover(_ id: String?) {
        highlighted = id.flatMap { stripOpen && rooms.contains($0) ? $0 : nil }
    }

    /// A click on a tile keeps that room and closes the list.
    mutating func select(_ id: String) -> Action? {
        guard rooms.contains(id) else { return nil }
        menuOpen = false
        closeStrip()
        committed = id
        return .commit(id)
    }

    /// The arrows and the left and right keys: the next or previous room, round at the ends. The list stays as it is.
    mutating func step(_ delta: Int) -> Action? {
        guard !rooms.isEmpty, delta != 0 else { return nil }
        let n = rooms.count
        let i = rooms.firstIndex(of: committed) ?? (delta > 0 ? -1 : 0)
        let next = rooms[((i + delta) % n + n) % n]
        guard next != committed else { return nil }
        committed = next
        return .commit(next)
    }

    /// The `···` button. Opening the menu closes the room list.
    mutating func toggleMenu() {
        menuOpen.toggle()
        if menuOpen { closeStrip() }
    }

    mutating func closeMenu() { menuOpen = false }

    /// Escape closes the menu first, then the list. false: nothing was open, the key goes on (full screen uses it).
    mutating func escape() -> Bool {
        if menuOpen { menuOpen = false; return true }
        if stripOpen { closeStrip(); return true }
        return false
    }

    /// A click on the picture itself closes whatever floats over it.
    mutating func dismissAll() {
        menuOpen = false
        closeStrip()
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

// MARK: Layout

/// Where the room list, the composer, the wait card and the failure notice sit. Three layouts exist so they can be compared in
/// the real app; LITTLESET_CREATION_UI_LAYOUT=bottom|side|corner picks one (development only), `side` is the default.
///   bottom: a full-width glass dock in the band under the chin.
///   side:   a glass rail on the right edge, beside the face, with a tall writing area and a vertical room list.
///   corner: a compact glass sheet in the bottom right corner, in the band under the chin.
/// Every frame stays outside faceZone at every window size (RoomTests/CreationLayoutTests).
enum CreationLayout: String, CaseIterable {
    case bottom, side, corner

    static let recommended: CreationLayout = .side
    static var current: CreationLayout {
        ProcessInfo.processInfo.environment["LITTLESET_CREATION_UI_LAYOUT"].flatMap(Self.init(rawValue:)) ?? recommended
    }
    /// One calm spring for every panel that comes and goes.
    static let panelSpring = Animation.spring(response: 0.42, dampingFraction: 0.9)
    static let margin: CGFloat = 12
    /// Clear of the `···` button and the update pill at the top right.
    static let topClearance: CGFloat = 56
    /// The versions tray: the space between it and the room pill under it, and between its top and the chin line.
    static let pickerGap: CGFloat = 6, chinClearance: CGFloat = 2

    enum Panel: CaseIterable { case rooms, composer, wait, notice, pill, picker }

    /// Where a centred presenter's head and face are: the middle 44% of the width, the top 70% of the height. Nothing goes here.
    static func faceZone(in size: CGSize) -> CGRect {
        CGRect(x: size.width * 0.28, y: 0, width: size.width * 0.44, height: size.height * 0.70)
    }

    /// The panel's frame in window points, top-left origin. The pill's frame is the space its capsule may use.
    func frame(_ panel: Panel, in size: CGSize) -> CGRect {
        let W = size.width, H = size.height, m = Self.margin
        let band = (H * 0.30 - m).rounded(.down)                    // under the chin: from 70% of the height down
        let pillHeight: CGFloat = 32, pillWidth = min(320, W - 2 * m)
        let centredPill = CGRect(x: (W - pillWidth) / 2, y: H - 14 - pillHeight, width: pillWidth, height: pillHeight)
        let railWidth = min(340, W * 0.28 - m).rounded(.down)
        let rail = CGRect(x: W - m - railWidth, y: Self.topClearance, width: railWidth, height: H - Self.topClearance - m)
        // The versions picker opens from the room pill (L027): a tray that grows up from the pill and stops under the chin line.
        // This is the space it may use; VariantPickerCard.cardFrame gives the card itself, bottom-aligned on the pill.
        if panel == .picker {
            let pill = frame(.pill, in: size)
            let top = (Self.faceZone(in: size).maxY + Self.chinClearance).rounded(.up)
            let bottom = pill.minY - Self.pickerGap
            return CGRect(x: m, y: top, width: W - 2 * m, height: max(0, bottom - top))
        }
        switch self {
        case .bottom:
            let dock = CGRect(x: m, y: H - m - band, width: W - 2 * m, height: band)
            switch panel {
            case .rooms: return dock
            case .composer: return centred(min(720, dock.width), in: dock)
            case .notice: return centred(min(600, dock.width), in: dock)
            case .wait: return CGRect(x: m, y: H - m - 64, width: W - 2 * m, height: 64)
            case .pill, .picker: return centredPill          // .picker is answered above
            }
        case .side:
            let w = rail.width, x = rail.minX, tall = rail.height
            switch panel {
            case .rooms, .picker: return rail
            case .composer: let h = min(tall, 320); return CGRect(x: x, y: H - m - h, width: w, height: h)
            case .notice: let h = min(tall, 240); return CGRect(x: x, y: H - m - h, width: w, height: h)
            case .wait: let h = min(tall, 124); return CGRect(x: x, y: H - m - h, width: w, height: h)
            case .pill: return centredPill
            }
        case .corner:
            let w = min(440, W * 0.46).rounded(.down), x = W - m - w
            let sheet = CGRect(x: x, y: H - m - band, width: w, height: band)
            switch panel {
            case .rooms, .composer, .notice: return sheet
            case .wait: return CGRect(x: x, y: H - m - 64, width: w, height: 64)
            case .pill, .picker: return CGRect(x: W - m - pillWidth, y: H - m - pillHeight, width: pillWidth, height: pillHeight)
            }
        }
    }

    private func centred(_ width: CGFloat, in r: CGRect) -> CGRect {
        CGRect(x: r.midX - width / 2, y: r.minY, width: width, height: r.height)
    }

    /// How a panel arrives and leaves: a short slide from its own edge and a fade, or a small grow from the corner.
    var transition: AnyTransition {
        switch self {
        case .bottom: return .offset(y: 28).combined(with: .opacity)
        case .side: return .offset(x: 36).combined(with: .opacity)
        case .corner: return .scale(scale: 0.94, anchor: .bottomTrailing).combined(with: .opacity)
        }
    }

    var pillAlignment: Alignment { self == .corner ? .trailing : .center }

    /// The room pill stays where it is in the side layout. In the other two the open panel takes its place, except the versions
    /// tray: it grows from the pill, so the pill stays under it.
    func showsPill(stripOpen: Bool, composing: Bool, busy: Bool, choosing: Bool = false) -> Bool {
        self == .side || (choosing && !composing) || !(stripOpen || composing || busy)
    }

    /// How the versions tray arrives and leaves: it grows up out of the pill.
    static let trayTransition: AnyTransition = .scale(scale: 0.9, anchor: .bottom).combined(with: .offset(y: 14)).combined(with: .opacity)
}

private extension View {
    /// Put the view in a window rectangle (top-left origin), aligned inside it.
    func place(_ r: CGRect, alignment: Alignment = .center) -> some View {
        frame(width: r.width, height: r.height, alignment: alignment).position(x: r.midX, y: r.midY)
    }

    @ViewBuilder func roomGlass<S: Shape>(_ shape: S) -> some View {
        if #available(macOS 26, *) { glassEffect(.regular, in: shape) }
        else { background(.regularMaterial, in: shape) }
    }
}

/// The main action of a panel: a bright capsule, as in the approved mock.
private struct PrimaryCapsule: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.black.opacity(0.88))
            .padding(.horizontal, 14).frame(height: 30)
            .background(.white.opacity(configuration.isPressed ? 0.78 : 0.95), in: .capsule)
            .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
    }
}

/// A quieter action: a light tinted capsule on the glass.
private struct SecondaryCapsule: ButtonStyle {
    var height: CGFloat = 30, fontSize: CGFloat = 13
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .medium))
            .padding(.horizontal, height < 30 ? 11 : 13).frame(height: height)
            .background(.white.opacity(configuration.isPressed ? 0.26 : 0.16), in: .capsule)
            .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.5) }
    }
}

// MARK: Views

/// Everything of the rooms interface over the picture: the capsule, the room list, the arrows, `···` and its menu, the live badge,
/// and the room-making panels.
struct RoomsChrome: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        let _ = LanguageStore.shared.revision
        let ui = model.ui
        let hovering = model.controlsVisible && !model.idle
        GeometryReader { box in
            let size = box.size
            ZStack {
                // Top left: live in a call. Clear of the window's three buttons.
                if model.callCameraLive {
                    LiveBadgeView(app: model.liveAppName)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.leading, 84).padding(.top, 9)
                        .transition(.opacity)
                }

                if model.controlsVisible {
                    // Left and right arrows: on window hover, never with a panel open (the versions tray included).
                    if hovering && ui.arrowsAllowed && model.composer == nil && model.variantPicker == nil && model.remotePreview == nil && !model.showBuyRooms {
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

                    CreationPanels(size: size)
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
        .animation(CreationLayout.panelSpring, value: ui.stripOpen)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: ui.menuOpen)
        .animation(.easeOut(duration: 0.2), value: hovering)
        .animation(.easeOut(duration: 0.25), value: model.callCameraLive)
    }
}

/// The room list, the composer, the wait card, the failure notice and the room pill, each in its CreationLayout frame.
private struct CreationPanels: View {
    @Environment(AppUIModel.self) private var model
    let size: CGSize

    var body: some View {
        let layout = model.creationLayout
        let ui = model.ui
        let composer = model.composer
        let previewActive = model.remotePreview != nil
        let buyOpen = model.showBuyRooms
        let busy = model.creationStatus != .idle || model.creationNotice != nil || model.variantPicker != nil || previewActive || buyOpen
        let choosing = model.variantPicker != nil && composer == nil && !previewActive && !buyOpen
        ZStack {
            if ui.stripOpen && composer == nil && model.variantPicker == nil && !previewActive && !buyOpen {
                let r = layout.frame(.rooms, in: size)
                RoomListPanel(layout: layout, size: r.size)
                    .place(r)
                    .transition(layout.transition)
            }
            if let composer, !previewActive, !buyOpen {
                let r = layout.frame(.composer, in: size)
                RoomComposer(mode: composer, layout: layout, size: r.size).id(composer.editing)
                    .place(r, alignment: .bottom)
                    .transition(layout.transition)
            }
            if let preview = model.remotePreview, !buyOpen {
                let cardW = min(size.width - 28, 760)
                let cardH = min(size.height - 84, 320)
                let r = CGRect(x: (size.width - cardW) / 2, y: size.height - 16 - cardH, width: cardW, height: cardH)
                RemotePreviewCard(preview: preview, width: r.width)
                    .fixedSize(horizontal: false, vertical: true)
                    .place(r, alignment: .bottom)
                    .transition(layout.transition)
            }
            if buyOpen {
                let cardW = min(size.width - 28, 660)
                let cardH = min(size.height - 84, 320)
                let r = CGRect(x: (size.width - cardW) / 2, y: size.height - 16 - cardH, width: cardW, height: cardH)
                BuyRoomsCard(width: r.width)
                    .fixedSize(horizontal: false, vertical: true)
                    .place(r, alignment: .bottom)
                    .transition(layout.transition)
            }
            if choosing {
                // The tray grows up from the room pill and stops under the chin line (L027).
                let r = layout.frame(.picker, in: size)
                VariantPickerCard(panel: r.size)
                    .place(r, alignment: VariantPickerCard.alignment(layout))
                    .transition(CreationLayout.trayTransition)
            }
            if composer == nil, model.variantPicker == nil, !previewActive, !buyOpen, let notice = model.creationNotice {
                let r = layout.frame(.notice, in: size)
                NoticeCard(notice: notice, layout: layout, width: r.width)
                    .place(r, alignment: layout == .side ? .bottom : (layout == .corner ? .bottomTrailing : .bottom))
                    .transition(layout.transition)
            } else if composer == nil, model.variantPicker == nil, !previewActive, !buyOpen, model.creationStatus != .idle {
                let r = layout.frame(.wait, in: size)
                CreationStatusCard(layout: layout, width: r.width)
                    .place(r, alignment: layout == .bottom ? .bottom : .bottomTrailing)
                    .transition(layout.transition)
            }
            if !previewActive && !buyOpen && layout.showsPill(stripOpen: ui.stripOpen, composing: composer != nil, busy: busy, choosing: choosing) {
                RoomPill()
                    .place(layout.frame(.pill, in: size), alignment: layout.pillAlignment)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .animation(CreationLayout.panelSpring, value: composer)
        .animation(CreationLayout.panelSpring, value: model.creationNotice)
        .animation(CreationLayout.panelSpring, value: model.creationStatus)
        .animation(CreationLayout.panelSpring, value: model.variantPicker == nil)
        .animation(CreationLayout.panelSpring, value: previewActive)
        .animation(CreationLayout.panelSpring, value: model.remotePreviewConfirming)
        .animation(CreationLayout.panelSpring, value: buyOpen)
    }
}

/// The room's name in a glass capsule. Up chevron: the list is closed; down: it is open, or the versions tray stands on the pill.
/// While the versions are on show the pill only anchors the tray: a click does nothing (the tray has its own Cancel).
struct RoomPill: View {
    @Environment(AppUIModel.self) private var model
    @State private var hovered = false

    var body: some View {
        let _ = LanguageStore.shared.revision
        let choosing = model.variantPicker != nil
        let open = model.ui.stripOpen || choosing
        let name = model.on ? (model.room?.localizedName ?? L10n.t("ui.rooms")) : L10n.t("ui.room_off")
        Button { if !choosing { model.togglePill() } } label: {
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
            .scaleEffect(hovered ? 1.03 : 1)
            .animation(.easeOut(duration: 0.16), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(L10n.t("ui.rooms"))
        .accessibilityValue(name)
        .accessibilityHint(L10n.t(model.ui.stripOpen ? "ui.hide_rooms" : "ui.show_rooms"))
        .help(L10n.t(model.ui.stripOpen ? "ui.hide_rooms" : "ui.show_rooms"))
    }
}

/// While a room is made: the thin system spinner, the real stage, the honest estimate, and a labelled Cancel that says what it
/// costs (nothing). Then the finished room's offer.
private struct CreationStatusCard: View {
    @Environment(AppUIModel.self) private var model
    let layout: CreationLayout
    let width: CGFloat

    var body: some View {
        let _ = LanguageStore.shared.revision
        switch model.creationStatus {
        case .idle: EmptyView()
        case .ready:
            Button(L10n.t("maker.ready")) { model.tryCreatedRoom() }
                .buttonStyle(PrimaryCapsule())
                .padding(6).roomGlass(Capsule())
        case .countdown(let second): card(L10n.f("maker.countdown", second), detail: nil)
        case .working(let editing, let stage, _):
            card(stage?.label(editing: editing) ?? L10n.t(editing ? "maker.changing" : "maker.making"), detail: L10n.t("maker.wait"))
        }
    }

    private func card(_ title: String, detail: String?) -> some View {
        let info = HStack(spacing: 11) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .contentTransition(.opacity)
                if let detail { Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
        let cancel = HStack(spacing: 8) {
            Button(L10n.t("maker.cancel")) { model.cancelRoomCreation() }
                .buttonStyle(SecondaryCapsule())
                .accessibilityLabel(L10n.t("maker.cancel") + ". " + L10n.t("maker.cancelFree"))
            Text(L10n.t("maker.cancelFree")).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { info; cancel }.fixedSize()
            VStack(alignment: .leading, spacing: 10) { info; cancel }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .frame(maxWidth: layout == .bottom ? nil : width, alignment: .leading)
        .frame(maxWidth: width)
        .roomGlass(.rect(cornerRadius: 22, style: .continuous))
        .animation(.easeInOut(duration: 0.3), value: title)
    }
}

/// After a failure: what happened, what to do, and the buttons that do it. Always says that nothing was charged.
private struct NoticeCard: View {
    @Environment(AppUIModel.self) private var model
    let notice: CreationNotice
    let layout: CreationLayout
    let width: CGFloat

    private var symbol: String {
        switch notice.cause {
        case .connection: return "wifi.exclamationmark"
        case .person: return "person.crop.rectangle"
        case .photo: return "photo"
        case .wording, .tooLong, .empty: return "text.bubble"
        case .upgrade: return "sparkles"
        case .signIn: return "person.crop.circle"
        case .rateLimit: return "clock"
        case .previewLimit: return "sparkles.rectangle.stack"
        default: return "exclamationmark.circle"
        }
    }

    var body: some View {
        let _ = LanguageStore.shared.revision
        let primary = notice.actions.first { $0 != .dismiss }
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(.yellow)
                Text(notice.title).font(.system(size: 14, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            }
            if let detail = notice.detail {
                Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let buttons = ForEach(notice.actions, id: \.self) { action in
                let title = CreationNotice.label(action)
                if action == primary {
                    Button(title) { model.performNoticeAction(action) }.buttonStyle(PrimaryCapsule())
                } else {
                    Button(title) { model.performNoticeAction(action) }.buttonStyle(SecondaryCapsule())
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }.fixedSize()
                VStack(alignment: .leading, spacing: 6) { buttons }
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(width: layout == .bottom ? min(width, 600) : width, alignment: .leading)
        .roomGlass(.rect(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// The composer: a big multi-line field, a photo menu, and Make room (Command-Return). Its text lives in the model's draft, so a
/// failed request comes back with Edit description. In the side rail everything stacks; in the bottom and corner bands, which are
/// short, the field sits on the left and the buttons on the right so the whole panel stays under the chin.
struct RoomComposer: View {
    @Environment(AppUIModel.self) private var model
    let mode: AppUIModel.Composer
    let layout: CreationLayout
    let size: CGSize
    @State private var dropID = UUID()
    @FocusState private var focused: Bool

    static let lineHeight: CGFloat = 19, fieldPad: CGFloat = 8, pad: CGFloat = 14, title: CGFloat = 16, button: CGFloat = 30, chip: CGFloat = 20
    static func isWide(_ layout: CreationLayout) -> Bool { layout != .side }
    static func isNarrow(_ size: CGSize) -> Bool { size.width < 330 }
    /// A band too short for the title row (the smallest windows): the title goes, the padding tightens, the count moves to a tooltip.
    static func isCompact(_ layout: CreationLayout, _ size: CGSize) -> Bool {
        isWide(layout) && size.height < 2 * pad + title + 8 + 2 * fieldPad + 3 * lineHeight
    }
    static func padding(_ layout: CreationLayout, _ size: CGSize) -> CGFloat { isCompact(layout, size) ? 10 : pad }
    static let buttonColumn: CGFloat = 2 * button + 8

    /// Lines of text the field shows, from the room the layout gives it: 3 or 4 in the bands, up to 7 in the side rail.
    static func lines(for layout: CreationLayout, panel size: CGSize, photo: Bool = false) -> Int {
        let fixed = chrome(for: layout, panel: size, photo: photo)
        let fit = Int(((size.height - fixed) / lineHeight).rounded(.down))
        return isWide(layout) ? max(2, min(4, fit)) : max(3, min(7, fit))
    }

    /// Everything but the text lines: padding, the title row, the field's own padding, the buttons when they sit below, and in the
    /// side rail the attached photo's own row.
    static func chrome(for layout: CreationLayout, panel size: CGSize, photo: Bool = false) -> CGFloat {
        if isWide(layout) { return (isCompact(layout, size) ? 2 * 10 : 2 * pad + title + 8) + 2 * fieldPad }
        return 2 * pad + title + 10 + (photo ? chip + 10 : 0) + 2 * fieldPad + 10 + (isNarrow(size) ? 2 * button + 8 : button)
    }

    /// The height the composer takes. It never grows past its panel, so it never reaches the face.
    static func height(for layout: CreationLayout, panel size: CGSize, photo: Bool = false) -> CGFloat {
        let text = CGFloat(lines(for: layout, panel: size, photo: photo)) * lineHeight
        guard isWide(layout) else { return chrome(for: layout, panel: size, photo: photo) + text }
        let field = text + 2 * fieldPad   // the field and the button column sit side by side; the taller one counts
        return chrome(for: layout, panel: size, photo: photo) - 2 * fieldPad + max(field, buttonColumn)
    }

    var body: some View {
        let _ = LanguageStore.shared.revision
        let left = model.displayedRoomsRemaining
        let total = model.credits.previewRoomCreditsTotal
        let count: String = {
            if let remoteLeft = model.remoteRoomsRemaining {
                if remoteLeft <= 0 { return L10n.t("maker.roomsZero") }
                if remoteLeft == 1 { return L10n.t("maker.roomsLeftOne") }
                return L10n.f("maker.roomsLeft", remoteLeft)
            }
            return left == 0 ? L10n.f("maker.zero", total) : L10n.f("maker.count", total - left + 1, total)
        }()
        let wide = Self.isWide(layout), narrow = Self.isNarrow(size), compact = Self.isCompact(layout, size)
        let titleRow = HStack(alignment: .center, spacing: 8) {
            Text(L10n.t(mode.editing ? "maker.title.edit" : "maker.title.new")).font(.system(size: 13, weight: .semibold))
            if wide, let name = photoName { PhotoChip(name: name) { model.draft.photo = nil } }
            Spacer(minLength: 6)
            Text(count).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(height: Self.title)
        let cancel = Button(L10n.t("maker.cancel")) { model.dismissComposer() }.buttonStyle(SecondaryCapsule())
        let make = Button { submit() } label: {
            HStack(spacing: 6) {
                Text(L10n.t(mode.editing ? "maker.changeIt" : "maker.make"))
                Text("⌘↩").font(.system(size: 11, weight: .medium)).opacity(0.5)
            }
        }
        .buttonStyle(PrimaryCapsule())
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(left == 0)
        .help(compact ? count : "")
        Group {
            if wide {
                VStack(alignment: .leading, spacing: 8) {
                    if !compact { titleRow }
                    HStack(alignment: .bottom, spacing: 10) {
                        field
                        VStack(alignment: .trailing, spacing: 8) {
                            HStack(spacing: 8) {
                                if !mode.editing { PhotoMenu(iconOnly: layout == .corner || compact, canTake: left > 0) }
                                cancel
                            }
                            make
                        }
                        .fixedSize()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    titleRow
                    if let name = photoName { PhotoChip(name: name) { model.draft.photo = nil } }
                    field
                    if narrow {
                        VStack(alignment: .trailing, spacing: 8) {
                            HStack(spacing: 8) { if !mode.editing { PhotoMenu(iconOnly: false, canTake: left > 0) }; Spacer(minLength: 0); cancel }
                            make
                        }
                    } else {
                        HStack(spacing: 8) {
                            if !mode.editing { PhotoMenu(iconOnly: false, canTake: left > 0) }
                            Spacer(minLength: 4)
                            cancel
                            make
                        }
                    }
                }
            }
        }
        .padding(Self.padding(layout, size))
        .frame(width: size.width)
        .roomGlass(.rect(cornerRadius: 24, style: .continuous))
        .onAppear { focused = !UIShot.active || UIShot.env["UI_FOCUS"] == "1" }
        .onExitCommand { model.dismissComposer() }
        .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in
            guard !mode.editing, let provider = providers.first else { return false }
            let file = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let type = file ? UTType.fileURL : .image
            let request = UUID()
            dropID = request
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { bytes, _ in
                let input: RoomPhotoInput?
                if file, let bytes, let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL,
                   let kind = UTType(filenameExtension: url.pathExtension),
                   AppUIModel.roomPhotoTypes.contains(where: { kind.conforms(to: $0) }) {
                    input = .file(url)
                } else if !file, let bytes { input = .image(bytes) }
                else { input = nil }
                DispatchQueue.main.async {
                    guard dropID == request else { return }
                    if let input { model.draft.photo = input }
                    else { model.creationNotice = CreationNotice(text: L10n.t("maker.photoTypes")) }
                }
            }
            return true
        }
        .onDisappear { dropID = UUID() }
    }

    /// The text field: a plain editor with an exact height, so every line it promises is drawn. Return adds a line;
    /// Command-Return makes the room.
    private var field: some View {
        @Bindable var model = model
        let n = Self.lines(for: layout, panel: size, photo: model.draft.photo != nil)
        return ZStack(alignment: .topLeading) {
            TextEditor(text: $model.draft.prompt)
                .font(.system(size: 15))
                .scrollContentBackground(.hidden)
                .textEditorStyle(.plain)
                .focused($focused)
            if model.draft.prompt.isEmpty {
                Text(L10n.t(mode.editing ? "maker.editPrompt" : "maker.prompt"))
                    .font(.system(size: 15)).foregroundStyle(.tertiary)
                    .lineLimit(n).padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: CGFloat(n) * Self.lineHeight, alignment: .topLeading)
        .padding(.leading, 7).padding(.trailing, 28).padding(.vertical, Self.fieldPad)
        .background(.black.opacity(0.24), in: .rect(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(focused ? 0.35 : 0.12), lineWidth: 1) }
        .overlay(alignment: .topTrailing) {
            if !model.draft.prompt.isEmpty {
                Button { model.draft.prompt = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).padding(9)
                .accessibilityLabel(L10n.t("maker.clear")).help(L10n.t("maker.clear"))
            }
        }
    }

    private var photoName: String? {
        switch model.draft.photo {
        case .file(let url): return url.lastPathComponent
        case .image: return L10n.t("maker.photoAdded")
        default: return nil
        }
    }

    private func submit() {
        guard model.displayedRoomsRemaining > 0 else { return }
        model.submitRoom(prompt: model.draft.prompt, photo: model.draft.photo)
    }
}

/// Photo, as a native menu: take one now (step out of the picture first), or choose a file. The capsule is drawn around the menu.
private struct PhotoMenu: View {
    @Environment(AppUIModel.self) private var model
    let iconOnly: Bool
    let canTake: Bool

    var body: some View {
        Menu {
            Section(L10n.t("maker.guidance")) {
                Button(L10n.t("maker.take")) { model.submitRoom(prompt: model.draft.prompt, photo: .camera) }.disabled(!canTake)
                Button(L10n.t("maker.choose")) { model.chooseRoomPhoto() }
            }
            if model.draft.photo != nil {
                Button(L10n.t("maker.removePhoto")) { model.draft.photo = nil }
            }
        } label: {
            // A filled picture says a photo is attached, where the title row with its chip has no room.
            let icon = model.draft.photo == nil ? "photo" : "photo.fill"
            if iconOnly { Image(systemName: icon) } else { Label(L10n.t("maker.photo"), systemImage: icon) }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, iconOnly ? 10 : 13).frame(height: RoomComposer.button)
        .background(.white.opacity(0.16), in: .capsule)
        .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.5) }
        .help(L10n.t("maker.usePhoto"))
        .accessibilityLabel(L10n.t("maker.usePhoto"))
    }
}

/// The attached photo, in the title row, with a way to take it off.
private struct PhotoChip: View {
    let name: String
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "photo").font(.system(size: 10.5))
            Text(Self.short(name)).font(.system(size: 11.5, weight: .medium)).lineLimit(1).fixedSize()
            Button(action: remove) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel(L10n.t("maker.removePhoto")).help(L10n.t("maker.removePhoto"))
        }
        .padding(.horizontal, 8).frame(height: RoomComposer.chip)
        .background(.white.opacity(0.14), in: .capsule)
    }

    /// A long file name keeps its start and its extension: "a-very-long-na...room.jpg".
    static func short(_ name: String, max: Int = 22) -> String {
        guard name.count > max else { return name }
        let tail = (max - 3) / 2, head = max - 3 - tail
        return String(name.prefix(head)) + "..." + String(name.suffix(tail))
    }
}

/// The room list: New room first, then every room. A row in the bottom and corner layouts, a column in the side rail.
struct RoomListPanel: View {
    @Environment(AppUIModel.self) private var model
    let layout: CreationLayout
    let size: CGSize
    private static let pad: CGFloat = 12, header: CGFloat = 20, gap: CGFloat = 8, ring: CGFloat = 4

    /// The tile size the panel gives: a 16:9 picture that fills the row's height or the column's width.
    static func tileSize(for layout: CreationLayout, panel size: CGSize) -> CGSize {
        if layout == .side {
            let w = (size.width - 2 * pad - 2 * ring).rounded(.down)
            return CGSize(width: w, height: (w * 9 / 16).rounded())
        }
        let h = (size.height - 2 * pad - header - gap - 2 * ring).rounded(.down)
        return CGSize(width: (h * 16 / 9).rounded(), height: h)
    }

    var body: some View {
        let _ = LanguageStore.shared.revision
        let tile = Self.tileSize(for: layout, panel: size)
        let shownRooms = model.roomsFilter == .yours ? model.userOwnedRooms : model.rooms
        let left = model.displayedRoomsRemaining
        let roomsBadge: String = left <= 0 ? L10n.t("maker.roomsZero")
            : (left == 1 ? L10n.t("maker.roomsLeftOne") : L10n.f("maker.roomsLeft", left))
        VStack(alignment: .leading, spacing: Self.gap) {
            if layout == .side {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            FilterTab(title: L10n.t("ui.all_rooms"), selected: model.roomsFilter == .all) {
                                model.roomsFilter = .all
                            }
                            FilterTab(title: L10n.t("ui.your_rooms"), selected: model.roomsFilter == .yours) {
                                model.roomsFilter = .yours
                            }
                        }
                        Spacer(minLength: 4)
                        Button(L10n.t("maker.done")) { model.closeStrip() }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
                            .fixedSize(horizontal: true, vertical: false)
                            .keyboardShortcut(.cancelAction)
                    }
                    .frame(height: Self.header)
                    Button { model.openBuyRooms() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles").font(.system(size: 10, weight: .semibold)).foregroundStyle(.yellow)
                            Text(roomsBadge).font(.system(size: 11, weight: .medium)).lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10).frame(maxWidth: .infinity).frame(height: 24)
                        .background(.white.opacity(0.12), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("rooms.buy.title"))
                }
                .padding(.horizontal, 4)
            } else {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        FilterTab(title: L10n.t("ui.all_rooms"), selected: model.roomsFilter == .all) {
                            model.roomsFilter = .all
                        }
                        FilterTab(title: L10n.t("ui.your_rooms"), selected: model.roomsFilter == .yours) {
                            model.roomsFilter = .yours
                        }
                    }
                    Spacer(minLength: 6)
                    Button { model.openBuyRooms() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles").font(.system(size: 10, weight: .semibold)).foregroundStyle(.yellow)
                            Text(roomsBadge).font(.system(size: 11, weight: .medium)).fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 9).frame(height: 20)
                        .background(.white.opacity(0.14), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("rooms.buy.title"))
                    Button(L10n.t("maker.done")) { model.closeStrip() }
                        .buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .keyboardShortcut(.cancelAction)
                }
                .frame(height: Self.header)
                .padding(.horizontal, 4)
            }
            ScrollViewReader { proxy in
                ScrollView(layout == .side ? .vertical : .horizontal) {
                    let tiles = Group {
                        NewRoomTile(width: tile.width, height: layout == .side ? 42 : tile.height)
                        if model.roomsFilter == .yours && shownRooms.isEmpty {
                            Text(L10n.t("ui.your_rooms_empty"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .frame(height: tile.height, alignment: .center)
                        } else {
                            ForEach(shownRooms) { room in
                                StripTile(room: room, picture: model.roomPictures[room.id], width: tile.width, height: tile.height,
                                          selected: model.on && room.id == model.roomID,
                                          loading: room.id == model.loadingRoomID)
                                .id(room.id)
                            }
                        }
                    }
                    if layout == .side { VStack(spacing: 10) { tiles }.padding(Self.ring) }
                    else { HStack(spacing: 10) { tiles }.padding(Self.ring) }
                }
                .scrollIndicators(.never)
                // The live room is in view when the list opens; after the first layout, or the scroll has nothing to move.
                .onAppear { let id = model.roomID; DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) } }
            }
        }
        .padding(Self.pad)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
        .onHover { inside in if !inside { model.hoverTile(nil) } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("ui.rooms"))
    }
}

private struct FilterTab: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .primary : .secondary)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9).frame(height: 20)
                .background(selected ? .white.opacity(0.2) : .clear, in: .capsule)
        }
        .buttonStyle(.plain)
    }
}

// MARK: Two-stage remote preview & confirm ("Preview First, Then Build")

struct RemotePreviewCard: View {
    @Environment(AppUIModel.self) private var model
    let preview: AppUIModel.RemotePreviewUIState
    let width: CGFloat

    private var selectedImage: NSImage? {
        preview.selectedPreview.flatMap { NSImage(data: $0.imageData) }
    }

    var body: some View {
        let _ = LanguageStore.shared.revision
        @Bindable var model = model
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let triesText = L10n.f("maker.preview.tries", preview.previewsUsed, preview.maxPreviews)
        let left = preview.roomsRemaining
        let confirmCopy = left <= 1 ? L10n.t("maker.confirm.bodyOne") : L10n.f("maker.confirm.body", left)

        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    if let img = selectedImage {
                        Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(.white.opacity(0.08))
                    }
                }
                .frame(width: 288, height: 162)
                .clipShape(shape)
                .overlay { shape.strokeBorder(.white.opacity(0.25), lineWidth: 1) }

                if !model.remotePreviewConfirming && preview.previews.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(Array(preview.previews.enumerated()), id: \.element.previewId) { idx, item in
                            let chosen = item.previewId == preview.selectedPreviewId
                            Button {
                                model.remotePreview?.selectedPreviewId = item.previewId
                            } label: {
                                ZStack(alignment: .bottomLeading) {
                                    if let thumb = NSImage(data: item.imageData) {
                                        Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill)
                                    } else {
                                        Rectangle().fill(.white.opacity(0.1))
                                    }
                                    Text("#\(idx + 1)")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(.black.opacity(0.55), in: .capsule)
                                        .padding(3)
                                }
                                .frame(width: 64, height: 36)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(.white.opacity(chosen ? 0.95 : 0.25), lineWidth: chosen ? 2 : 1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Text(L10n.t(model.remotePreviewConfirming ? "maker.confirm.title" : "maker.preview.title"))
                        .font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 4)
                    Text(triesText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.white.opacity(0.12), in: .capsule)
                }

                if model.remotePreviewConfirming {
                    Text(confirmCopy)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    HStack(spacing: 8) {
                        Button(L10n.t("maker.confirm.back")) {
                            model.remotePreviewConfirming = false
                        }
                        .buttonStyle(SecondaryCapsule())
                        Spacer(minLength: 4)
                        Button(L10n.t("maker.confirm.build")) {
                            model.confirmRemotePreviewBuild()
                        }
                        .buttonStyle(PrimaryCapsule())
                    }
                } else {
                    if !preview.canReroll {
                        Text(L10n.f("maker.preview.capReached", preview.maxPreviews))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 6) {
                            TextField(L10n.t("maker.preview.editPlaceholder"), text: $model.remotePreviewEditPrompt)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .padding(.horizontal, 10).frame(height: 30)
                                .background(.black.opacity(0.24), in: .rect(cornerRadius: 10, style: .continuous))
                                .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1) }
                            Button(L10n.t("maker.preview.edit")) {
                                let text = model.remotePreviewEditPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !text.isEmpty else { return }
                                Task { await model.editRemotePreview(instruction: text) }
                            }
                            .buttonStyle(SecondaryCapsule())
                            .disabled(model.remotePreviewBusy || model.remotePreviewEditPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }

                    Spacer(minLength: 6)
                    HStack(spacing: 8) {
                        Button(L10n.t("maker.cancel")) { model.dismissRemotePreview() }
                            .buttonStyle(SecondaryCapsule())
                        Text(L10n.t("maker.cancelFree"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button(L10n.t("maker.preview.tryAgain")) {
                            Task { await model.rerollRemotePreview() }
                        }
                        .buttonStyle(SecondaryCapsule())
                        .disabled(model.remotePreviewBusy || !preview.canReroll)
                        Button(L10n.t("maker.preview.continue")) {
                            model.remotePreviewConfirming = true
                        }
                        .buttonStyle(PrimaryCapsule())
                        .disabled(model.remotePreviewBusy)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: (!model.remotePreviewConfirming && preview.previews.count > 1) ? 206 : 162, maxHeight: (!model.remotePreviewConfirming && preview.previews.count > 1) ? 206 : 162, alignment: .topLeading)
        }
        .padding(14)
        .frame(width: width, alignment: .leading)
        .roomGlass(.rect(cornerRadius: 24, style: .continuous))
    }
}

// MARK: Buy more rooms card

struct BuyRoomsCard: View {
    @Environment(AppUIModel.self) private var model
    let width: CGFloat

    var body: some View {
        let _ = LanguageStore.shared.revision
        let left = model.displayedRoomsRemaining
        let badge = left <= 0 ? L10n.t("maker.roomsZero")
            : (left == 1 ? L10n.t("maker.roomsLeftOne") : L10n.f("maker.roomsLeft", left))
        let packs = model.displayedRemotePacks

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 14, weight: .semibold)).foregroundStyle(.yellow)
                Text(L10n.t("rooms.buy.title")).font(.system(size: 15, weight: .semibold))
                Spacer(minLength: 6)
                Text(badge)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(.white.opacity(0.14), in: .capsule)
                Button(L10n.t("rooms.buy.close")) { model.dismissBuyRooms() }
                    .buttonStyle(SecondaryCapsule(height: 24, fontSize: 12))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("rooms.buy.included")).font(.system(size: 12.5, weight: .medium))
                Text(L10n.t("rooms.buy.subtitle")).font(.system(size: 12)).foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                ForEach(packs, id: \.id) { pack in
                    let detailKey = pack.rooms >= 15 ? "rooms.buy.pack15.detail" : "rooms.buy.pack5.detail"
                    let priceText = String(format: "US$%.2f", pack.priceUsd)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(pack.label).font(.system(size: 13.5, weight: .semibold))
                            Spacer(minLength: 4)
                            Text(priceText).font(.system(size: 13, weight: .bold))
                        }
                        Text(L10n.t(detailKey)).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        Button(L10n.t("rooms.buy.buyPack")) {
                            model.buyRoomPack(pack.id)
                        }
                        .buttonStyle(PrimaryCapsule())
                        .padding(.top, 2)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.1), in: .rect(cornerRadius: 16, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1) }
                }
            }
        }
        .padding(16)
        .frame(width: width, alignment: .leading)
        .roomGlass(.rect(cornerRadius: 24, style: .continuous))
    }
}

private struct NewRoomTile: View {
    @Environment(AppUIModel.self) private var model
    let width: CGFloat, height: CGFloat
    @State private var hovered = false

    var body: some View {
        Button { model.openComposer(.create) } label: {
            Group {
                if height < 64 {
                    HStack(spacing: 6) {
                        Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
                        Text(L10n.t("maker.new")).font(.system(size: 12, weight: .semibold))
                    }
                } else {
                    VStack(spacing: 3) {
                        Image(systemName: "plus").font(.system(size: 16, weight: .semibold))
                        Text(L10n.t("maker.new")).font(.system(size: 11.5, weight: .semibold))
                    }
                }
            }
            .frame(width: width, height: height)
            .background(.white.opacity(hovered ? 0.2 : 0.13), in: .rect(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(hovered ? 0.5 : 0.24), lineWidth: 1) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.15), value: hovered)
    }
}

/// One room in the list: its picture, its name at the bottom left, a white ring when it is the kept room, and a soft ring under
/// the pointer. The pointer never changes the room (L020); only a click does.
struct StripTile: View {
    @Environment(AppUIModel.self) private var model
    let room: RoomInfo, picture: NSImage?
    let width: CGFloat, height: CGFloat
    let selected: Bool, loading: Bool

    @State private var renaming = false
    @State private var deleting = false
    @State private var name = ""

    var body: some View {
        let _ = LanguageStore.shared.revision
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let title = room.localizedName
        let hovered = model.ui.highlighted == room.id && room.available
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
            .overlay { shape.fill(.white.opacity(hovered ? 0.07 : 0)) }
            .overlay { shape.strokeBorder(.white.opacity(hovered ? 0.6 : 0.22), lineWidth: hovered ? 1.5 : 1) }
            // White ring with a soft dark edge, so it reads on light glass as well as dark.
            .overlay { if selected { shape.inset(by: -3).strokeBorder(.white, lineWidth: 2).shadow(color: .black.opacity(0.45), radius: 1.5) } }
            .animation(.easeOut(duration: 0.15), value: hovered)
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
        // The ring only. A tile under the pointer is never loaded (L020).
        .onHover { inside in
            if inside { model.hoverTile(room.id) }
            else if model.ui.highlighted == room.id { model.hoverTile(nil) }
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

// MARK: Versions picker

/// "Use a photo of your room", step 2 of 3: the improved versions of the owner's own room and "Keep it as it is", in one row of
/// tiles in a tray that grows up from the room pill and stops under the chin line (CreationLayout.Panel.picker, L027). It never
/// covers the face. Only a click picks; the pointer only lights a tile. While the versions are made, a thin bar shows progress and
/// empty tiles hold their places. Cancel returns the reservation and deletes the session with the cleaned photo.
struct VariantPickerCard: View {
    @Environment(AppUIModel.self) private var model
    let panel: CGSize

    nonisolated static let slots = 4, padding: CGFloat = 8, spacing: CGFloat = 6
    nonisolated static let gap: CGFloat = 12                     // between the words column and the tiles
    nonisolated static let infoWidth: CGFloat = 176              // the words column: title, hint, progress, Cancel
    nonisolated static let maxTileHeight: CGFloat = 128          // a compact tray, also in a large window
    nonisolated static let fullInfoHeight: CGFloat = 88          // title on two lines, hint, progress and Cancel
    nonisolated static let compactInfoHeight: CGFloat = 38       // title on one line and a smaller Cancel (the smallest window)

    struct Metrics: Equatable {
        let tile: CGSize
        let size: CGSize       // the whole card
        let compact: Bool      // too short for the hint and the progress bar: title and Cancel only
    }

    /// One row of `count` tiles beside the words column. The card is never taller or wider than the panel, so it cannot reach
    /// the face or the pill.
    nonisolated static func metrics(panel: CGSize, aspect: CGFloat, count: Int = slots) -> Metrics {
        let n = CGFloat(max(1, count))
        let inner = max(0, panel.height - 2 * padding)
        let tilesRoom = max(0, panel.width - 2 * padding - infoWidth - gap)
        var h = min(maxTileHeight, inner), w = h * aspect
        if n * w + (n - 1) * spacing > tilesRoom {
            w = max(0, (tilesRoom - (n - 1) * spacing) / n); h = w / aspect
        }
        w = w.rounded(.down); h = h.rounded(.down)
        let content = min(inner, max(h, compactInfoHeight))
        return Metrics(tile: CGSize(width: w, height: h),
                       size: CGSize(width: 2 * padding + infoWidth + gap + n * w + (n - 1) * spacing, height: 2 * padding + content),
                       compact: content < fullInfoHeight)
    }

    /// Where the card sits in its panel: on the pill's centre line (on its right edge in the corner layout), bottom on the panel's
    /// bottom, just above the pill.
    nonisolated static func alignment(_ layout: CreationLayout) -> Alignment { layout == .corner ? .bottomTrailing : .bottom }

    /// The card's frame in window points, as CreationPanels places it.
    nonisolated static func cardFrame(_ layout: CreationLayout, in size: CGSize, aspect: CGFloat, count: Int = slots) -> CGRect {
        let r = layout.frame(.picker, in: size)
        let card = metrics(panel: r.size, aspect: aspect, count: count).size
        let x = layout == .corner ? r.maxX - card.width : r.midX - card.width / 2
        return CGRect(x: x, y: r.maxY - card.height, width: card.width, height: card.height)
    }

    var body: some View {
        let _ = LanguageStore.shared.revision
        let picker = model.variantPicker ?? .init()
        let count = picker.finished ? max(1, picker.tiles.count) : Self.slots
        let m = Self.metrics(panel: panel, aspect: picker.aspect, count: count)
        let slots: [RoomVariant?] = picker.tiles.map { $0 } + Array(repeating: nil, count: max(0, count - picker.tiles.count))
        HStack(alignment: .center, spacing: Self.gap) {
            info(picker, compact: m.compact)
                .frame(width: Self.infoWidth, height: m.size.height - 2 * Self.padding, alignment: .topLeading)
            HStack(spacing: Self.spacing) {
                ForEach(slots.indices, id: \.self) { i in
                    if let tile = slots[i] {
                        VariantTileView(tile: tile, size: m.tile, pickable: picker.finished)
                            .transition(.opacity)
                    } else {
                        VariantPlaceholder(size: m.tile)
                    }
                }
            }
        }
        .padding(Self.padding)
        .frame(width: m.size.width, height: m.size.height, alignment: .leading)
        .roomGlass(.rect(cornerRadius: 18, style: .continuous))
        .animation(CreationLayout.panelSpring, value: picker.tiles.map(\.id))
        .animation(CreationLayout.panelSpring, value: picker.finished)
    }

    @ViewBuilder private func info(_ picker: AppUIModel.VariantPickerState, compact: Bool) -> some View {
        let title = L10n.t(picker.finished ? "maker.variants.pick" : "maker.variants.creating")
        VStack(alignment: .leading, spacing: compact ? 2 : 4) {
            Text(title)
                .font(.system(size: compact ? 11.5 : 12.5, weight: .semibold)).lineLimit(compact ? 1 : 2).minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
            if !compact {
                Text(L10n.t(picker.finished ? "maker.variants.pickHint" : "maker.variants.wait"))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                if !picker.finished {
                    ProgressView(value: model.creationFraction ?? 0)    // thin and native (L020)
                        .progressViewStyle(.linear).controlSize(.mini)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Button(L10n.t("maker.cancel")) { model.cancelRoomCreation() }
                    .buttonStyle(SecondaryCapsule(height: compact ? 22 : 24, fontSize: 12))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L10n.t("maker.cancel") + ". " + L10n.t("maker.cancelFree"))
                Text(L10n.t("maker.cancelFree")).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
        }
    }
}

/// An empty place for a version that is still being made.
private struct VariantPlaceholder: View {
    let size: CGSize
    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(.white.opacity(0.07))
            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1) }
            .overlay { Image(systemName: "photo").font(.system(size: 15)).foregroundStyle(.white.opacity(0.35)) }
            .frame(width: size.width, height: size.height)
            .accessibilityHidden(true)
    }
}

private struct VariantTileView: View {
    @Environment(AppUIModel.self) private var model
    let tile: RoomVariant
    let size: CGSize
    let pickable: Bool
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let lit = hovered && pickable
        Button { model.pickVariant(tile.id) } label: {
            ZStack(alignment: .bottomLeading) {
                if let image = model.variantImages[tile.id] {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height).clipped()
                } else {
                    Rectangle().fill(.white.opacity(0.08))
                }
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                if size.height >= 56 {                            // a smaller tile keeps its name in the tooltip and for VoiceOver
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tile.localizedTitle).font(.system(size: 11.5, weight: .semibold)).lineLimit(2).minimumScaleFactor(0.85)
                        if size.width >= 150, size.height >= 96 { Text(tile.localizedSubtitle).font(.system(size: 10)).lineLimit(1).opacity(0.9) }
                    }
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
                    .padding(.horizontal, 7).padding(.bottom, 6)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(lit ? 0.75 : 0.22), lineWidth: lit ? 2 : 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!pickable)
        .onHover { hovered = $0 }                         // only the ring: the live room never changes under the pointer (L020)
        .animation(.easeOut(duration: 0.15), value: hovered)
        .help(tile.localizedTitle)
        .accessibilityLabel(tile.localizedTitle)
        .accessibilityHint(tile.localizedSubtitle)
    }
}

extension RoomVariant {
    /// roomgen writes English titles; the app shows its own words for the versions it knows.
    var localizedTitle: String { Self.buildableIDs.contains(id) ? L10n.t("maker.variant.\(id)") : title }
    var localizedSubtitle: String { Self.buildableIDs.contains(id) ? L10n.t("maker.variant.\(id).detail") : subtitle }
}
