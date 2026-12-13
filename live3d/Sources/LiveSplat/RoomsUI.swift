// Room selection is independent of pointer and keyboard focus. The engine only receives explicit choices.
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
    private(set) var focusedRoom: String?

    init(rooms: [String], committed: String) {
        self.rooms = rooms; self.committed = committed
    }

    /// The room the picture shows. Always the kept room: there are no hover previews.
    var shown: String { committed }
    mutating func setRooms(_ ids: [String]) {
        rooms = ids
        if let id = focusedRoom, !ids.contains(id) { focusedRoom = nil }
        if let h = highlighted, !ids.contains(h) { highlighted = nil }
    }

    mutating func togglePill() {
        if stripOpen { closeStrip() } else { stripOpen = true }
    }

    mutating func closeStrip() {
        stripOpen = false
        highlighted = nil
        focusedRoom = nil
    }

    mutating func resetFocus() {
        focusedRoom = nil
        highlighted = nil
    }

    /// The pointer moved onto a tile (or off every tile with nil). Only the ring moves.
    mutating func hover(_ id: String?) {
        highlighted = id.flatMap { stripOpen && rooms.contains($0) ? $0 : nil }
    }

    mutating func select(_ id: String) -> Action? {
        guard rooms.contains(id) else { return nil }
        resetFocus()
        committed = id
        return .commit(id)
    }

    /// In the shelf, arrows only move focus. Return applies the choice.
    mutating func step(_ delta: Int, within group: [String]? = nil) -> Action? {
        let ids = group ?? rooms
        guard !ids.isEmpty, delta != 0 else { return nil }
        let current = focusedRoom ?? committed
        let index = ids.firstIndex(of: current) ?? (delta > 0 ? -1 : 0)
        let next = ids[((index + delta) % ids.count + ids.count) % ids.count]
        if stripOpen {
            focusedRoom = next
            return nil
        }
        return next == committed ? nil : select(next)
    }

    mutating func escape() -> Bool {
        guard stripOpen else { return false }
        closeStrip()
        return true
    }
}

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

// The optional local photo generator keeps its inline variants tray.
enum CreationLayout: String, CaseIterable {
    case bottom, side, corner

    static let recommended: CreationLayout = .side
    static var current: CreationLayout {
        ProcessInfo.processInfo.environment["LITTLESET_CREATION_UI_LAYOUT"].flatMap(Self.init(rawValue:)) ?? recommended
    }
    /// One calm spring for every panel that comes and goes.
    static let panelSpring = Animation.spring(response: 0.42, dampingFraction: 0.9)
    static let margin: CGFloat = 12
    /// The versions tray: the space between it and the room pill under it, and between its top and the chin line.
    static let pickerGap: CGFloat = 6, chinClearance: CGFloat = 2

    enum Panel: CaseIterable { case pill, picker }

    /// Where a centred presenter's head and face are: the middle 44% of the width, the top 70% of the height. Nothing goes here.
    static func faceZone(in size: CGSize) -> CGRect {
        CGRect(x: size.width * 0.28, y: 0, width: size.width * 0.44, height: size.height * 0.70)
    }

    /// The panel's frame in window points, top-left origin. The pill's frame is the space its capsule may use.
    func frame(_ panel: Panel, in size: CGSize) -> CGRect {
        let W = size.width, H = size.height, m = Self.margin
        let pillHeight: CGFloat = 32, pillWidth = min(320, W - 2 * m)
        // The versions picker opens from the room pill (L027): a tray that grows up from the pill and stops under the chin line.
        // This is the space it may use; VariantPickerCard.cardFrame gives the card itself, bottom-aligned on the pill.
        if panel == .picker {
            let pill = frame(.pill, in: size)
            let top = (Self.faceZone(in: size).maxY + Self.chinClearance).rounded(.up)
            let bottom = pill.minY - Self.pickerGap
            return CGRect(x: m, y: top, width: W - 2 * m, height: max(0, bottom - top))
        }
        let x = self == .corner ? W - m - pillWidth : (W - pillWidth) / 2
        return CGRect(x: x, y: H - 14 - pillHeight, width: pillWidth, height: pillHeight)
    }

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
