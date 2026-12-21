import SwiftUI

/// Quick controls for the menu bar. Browsing a group here leaves the window's shelf alone.
struct StatusMenu: View {
    enum Action { case open, settings, feedback, updates, quit, stopClip, close }
    private enum Page { case home, rooms, cameras, support }

    @Bindable var model: AppUIModel
    let perform: (Action) -> Void
    @State private var page = Page.home
    @State private var filter = AppUIModel.RoomsFilter.included

    var body: some View {
        let _ = LanguageStore.shared.revision
        VStack(spacing: 0) {
            switch page {
            case .home: home
            case .rooms: rooms
            case .cameras: cameras
            case .support: support
            }
        }
        .buttonStyle(StatusRowStyle())
        .tint(Color.accentColor)
        .padding(8)
        .frame(width: 308)
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand {
            if page == .home { perform(.close) } else { page = .home }
        }
    }

    private var home: some View {
        Group {
            Button {
                filter = model.room?.isUserOwned == true ? .yours : .included
                page = .rooms
            } label: {
                HStack(spacing: 11) {
                    thumbnail(model.room)
                        .frame(width: 70, height: 45)
                        .clipShape(.rect(cornerRadius: 7))
                        .opacity(model.on ? 1 : 0.5)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.room?.displayTitle ?? L10n.t("ui.rooms"))
                            .fontWeight(.semibold).lineLimit(2)
                        Text(L10n.t("menu.change_room")).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if model.loadingRoom { ProgressView().controlSize(.small) } else { chevron }
                }
                .padding(.vertical, 8)
            }
            if let notice = model.notice, notice.id == "room-load" {
                Text(notice.text).font(.callout).padding(.horizontal, 8)
            }
            divider
            Toggle(isOn: Binding(get: { model.on }, set: { value in
                guard value != model.on else { return }
                if model.sendingVideo { perform(.close) }
                model.toggle()
            })) {
                label(L10n.t("menu.background"), "photo")
            }
            .toggleStyle(.switch).controlSize(.small).padding(.horizontal, 9).frame(height: 33)
            Toggle(isOn: $model.hidePeopleBehind) {
                label(L10n.t("menu.show_only_me"), "person")
            }
            .toggleStyle(.switch).controlSize(.small).padding(.horizontal, 9).frame(height: 33)
            Button { page = .cameras } label: {
                HStack(spacing: 9) {
                    label(L10n.t("menu.camera"), "video")
                    Text(model.currentCamera?.name ?? L10n.t("menu.none"))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 150, alignment: .trailing)
                    chevron
                }
            }
            if !isPackagedApp && ClipUI.shared.recording {
                Button { perform(.stopClip) } label: {
                    label(L10n.t("menu.stop_recording_clip"), "stop.circle")
                }
            }
            divider
            Button { perform(.open) } label: {
                label(L10n.f("menu.open_app", appDisplayName), "macwindow")
            }
            Button { perform(.settings) } label: { label(L10n.t("menu.settings"), "gearshape") }
            Button { page = .support } label: {
                HStack {
                    label(L10n.t("menu.support"), "questionmark.circle")
                    chevron
                }
            }
            divider
            Button { perform(.quit) } label: { label(L10n.f("menu.quit", appDisplayName), "power") }
        }
    }

    private var rooms: some View {
        let yours = model.rooms(in: .yours)
        let included = model.rooms(in: .included)
        let choices = filter == .yours ? yours : included
        return VStack(spacing: 0) {
            back(L10n.t("ui.rooms"))
            Picker(L10n.t("ui.rooms"), selection: $filter) {
                Text("\(L10n.t("ui.yours")) (\(yours.count))").tag(AppUIModel.RoomsFilter.yours)
                Text("\(L10n.t("ui.included")) (\(included.count))").tag(AppUIModel.RoomsFilter.included)
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.large).padding(.horizontal, 6).padding(.bottom, 8)
            if choices.isEmpty && filter == .yours {
                Text(L10n.t("ui.your_rooms_empty")).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            ForEach(choices) { room in
                                tile(room).id(room.id)
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: CGFloat(min(3, (choices.count + 1) / 2)) * 104 + 2)
                    .id(filter)
                    .onAppear { proxy.scrollTo(model.roomID) }
                }
            }
        }
    }

    private func tile(_ room: RoomInfo) -> some View {
        let selected = model.on && model.roomID == room.id
        return Button {
            page = .home
            if model.sendingVideo { perform(.close) }
            model.pickRoom(room)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Color.clear.frame(height: 75)
                    .overlay { thumbnail(room) }
                    .clipShape(.rect(cornerRadius: 7))
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 9).stroke(Color.accentColor, lineWidth: 2).padding(-2)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                                .font(.system(size: 17)).padding(5)
                        }
                    }
                    .overlay { if model.loadingRoomID == room.id { ProgressView().controlSize(.small) } }
                Text(room.displayTitle).font(.callout).lineLimit(1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(model.loadingRoom)
        .accessibilityLabel(room.displayTitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(room.displayTitle)
    }

    @ViewBuilder private var cameras: some View {
        back(L10n.t("menu.camera"))
        if model.cameras.isEmpty {
            Text(L10n.t("menu.no_camera")).foregroundStyle(.secondary).padding()
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.cameras) { camera in
                        let selected = model.current == camera.id
                        Button {
                            if !selected { model.pick(camera.id) }
                            page = .home
                        } label: {
                            HStack {
                                label(camera.name, camera.symbol)
                                if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                            }
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .help(camera.name)
                    }
                }
            }
            .frame(height: CGFloat(min(7, model.cameras.count)) * 33)
        }
    }

    @ViewBuilder private var support: some View {
        back(L10n.t("menu.support"))
        if AppUpdater.shared.available {
            Button { perform(.updates) } label: { label(L10n.t("menu.check_updates"), "arrow.triangle.2.circlepath") }
                .disabled(!AppUpdater.shared.canCheckForUpdates)
        }
        Button { perform(.feedback) } label: { label(L10n.t("feedback.title"), "bubble.left") }
    }

    private func back(_ title: String) -> some View {
        Group {
            Button { page = .home } label: { label(title, "chevron.left").fontWeight(.semibold) }
                .accessibilityLabel(L10n.t("menu.back"))
            divider
        }
    }

    @ViewBuilder private func thumbnail(_ room: RoomInfo?) -> some View {
        if let room, let picture = model.roomPictures[room.id] {
            Image(nsImage: picture).resizable().scaledToFill()
        } else {
            Color.secondary.opacity(0.12).overlay { Image(systemName: room?.symbol ?? "photo") }
        }
    }

    private func label(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 18).accessibilityHidden(true)
            Text(title).lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.body)
    }

    private var divider: some View { Divider().padding(.horizontal, 9).padding(.vertical, 5) }
    private var chevron: some View {
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
    }
}

private struct StatusRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(RowHighlight(pressed: configuration.isPressed))
    }
}

private struct RowHighlight: ViewModifier {
    let pressed: Bool
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 33, alignment: .leading)
            .background(.primary.opacity(pressed ? 0.12 : hover ? 0.07 : 0),
                        in: .rect(cornerRadius: 8))
            .contentShape(.rect)
            .onHover { hover = $0 }
    }
}
