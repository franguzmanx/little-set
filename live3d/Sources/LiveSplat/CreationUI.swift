import SwiftUI
import UniformTypeIdentifiers
import AppKit
import FoundationModels

struct CreationButton: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Button {
            if model.showsResult { model.showsResult = false; model.dismissReadyNotice() }
            else { model.showsResult = true }
        } label: {
            HStack(spacing: 7) {
                if case .ready = model.creationStatus {
                    Image(systemName: "checkmark.circle")
                    Text(L10n.t("ui.roomReady"))
                } else {
                    ProgressView().controlSize(.small)
                    if case .countdown(let n) = model.creationStatus { Text(L10n.f("maker.countdown", n)) }
                    else { Text(L10n.t("ui.building")) }
                }
            }
        }
        .popover(isPresented: Binding(get: { model.showsResult }, set: { showing in
            model.showsResult = showing
            if !showing { model.dismissReadyNotice() }
        }), arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                if case .ready(let id) = model.creationStatus, let room = model.rooms.first(where: { $0.id == id }) {
                    if let image = model.roomPictures[id] {
                        Image(nsImage: image).resizable().scaledToFit().clipShape(.rect(cornerRadius: 8))
                    }
                    HStack {
                        VStack(alignment: .leading) {
                            Text(room.displayTitle).font(.headline).lineLimit(2)
                            Text(L10n.t("ui.saved")).foregroundStyle(.secondary).font(.callout)
                        }
                        Spacer()
                        Button(L10n.t("ui.useRoom")) { model.tryCreatedRoom() }.buttonStyle(.borderedProminent)
                    }
                } else {
                    if case .working(_, let stage, let fraction) = model.creationStatus {
                        Text(stage.map { L10n.t("maker.stage.\($0.rawValue)") } ?? L10n.t("ui.building")).font(.headline)
                        ProgressView(value: fraction)
                        Text(L10n.t("maker.wait")).foregroundStyle(.secondary)
                    }
                    Button(L10n.t("maker.cancel")) { model.showsResult = false; model.cancelRoomCreation() }
                }
            }.padding(14).frame(width: 276)
        }
    }
}

struct RoomSheet: View {
    @Environment(AppUIModel.self) private var model

    private var reviewHeight: CGFloat {
        UIShot.reviewHeight ?? min(820, max(240, (NSScreen.main?.visibleFrame.height ?? 800) - 150))
    }
    private var compactReview: Bool { model.remotePreview != nil && reviewHeight < 480 }
    private var sheetPadding: CGFloat { compactReview ? 12 : 24 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.showBuyRooms {
                PackPicker()
            } else if let preview = model.remotePreview {
                PreviewPicker(preview: preview, compact: compactReview)
                    .frame(maxHeight: reviewHeight - sheetPadding * 2)
            } else if let mode = model.composer {
                if model.maker is RemoteRoomMaker && !UIShot.active && !AppAccount.shared.mayUseCallCamera {
                    let signedIn = AppAccount.shared.isSignedIn
                    Text(L10n.t(signedIn ? "maker.fail.upgrade" : "account.sign_in_prompt")).font(.headline)
                    HStack {
                        Spacer()
                        Button(L10n.t("maker.cancel")) { model.dismissComposer() }.keyboardShortcut(.cancelAction)
                        Button(L10n.t(signedIn ? "account.buy" : "account.sign_in")) {
                            model.performNoticeAction(signedIn ? .upgrade : .signIn)
                        }.keyboardShortcut(.defaultAction)
                    }
                } else {
                    RoomComposer(mode: mode)
                }
            } else if let notice = model.creationNotice {
                CreationFailure(notice: notice)
            }
        }
        .padding(sheetPadding)
        .frame(width: model.remotePreview == nil ? 460 : 512)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(model.remotePreviewBusy || model.credits.pending != nil)
    }
}

private struct CreationFailure: View {
    @Environment(AppUIModel.self) private var model
    let notice: CreationNotice
    var inline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(notice.title).font(.headline)
            if let detail = notice.detail { Text(detail).foregroundStyle(.secondary) }
            HStack {
                ForEach(notice.actions, id: \.self) { action in
                    if !inline || action == .signIn || action == .upgrade || action == .openLog {
                        Button(CreationNotice.label(action)) { model.performNoticeAction(action) }
                    }
                }
            }
        }
    }
}

private struct RoomComposer: View {
    @Environment(AppUIModel.self) private var model
    let mode: AppUIModel.Composer
    @State private var dropID = UUID()
    private var busy: Bool { model.credits.pending != nil }
    private var invalid: Bool {
        model.creationNotice?.cause == .person || model.creationNotice?.cause == .photo
    }
    private var photo: NSImage? {
        switch model.draft.photo {
        case .file(let url): return NSImage(contentsOf: url)
        case .image(let bytes): return NSImage(data: bytes)
        default: return nil
        }
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.t(mode.editing ? "maker.title.edit" : "maker.title.new")).font(.title2.bold())
                Spacer()
                if model.remoteRoomsRemaining != nil || !(model.maker is RemoteRoomMaker) {
                    Text(model.balanceLabel).foregroundStyle(.secondary)
                }
            }
            if model.draft.photo != nil || model.creationNotice != nil {
                HStack(spacing: 10) {
                    if let photo {
                        Image(nsImage: photo).resizable().scaledToFit().frame(width: 80, height: 45)
                            .clipShape(.rect(cornerRadius: 6))
                    }
                    if let notice = model.creationNotice { CreationFailure(notice: notice, inline: true) }
                    else { Text(L10n.t("maker.photoAdded")) }
                    Spacer()
                    if model.draft.photo != nil {
                        Button(L10n.t("maker.removePhoto"), systemImage: "xmark.circle") {
                            model.draft.photo = nil
                            model.creationNotice = nil
                        }.labelStyle(.iconOnly).buttonStyle(.plain).disabled(busy)
                    }
                }
            }
            TextField(L10n.t(mode.editing ? "maker.editPrompt" : model.draft.photo != nil ? "maker.reference.instruction" : "maker.prompt"), text: $model.draft.prompt, axis: .vertical)
                .lineLimit(4...6).textFieldStyle(.plain).padding(10)
                .background(.background, in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.quaternary))
                .disabled(busy)
            if model.maker is RemoteRoomMaker {
                if !mode.editing {
                    Toggle(L10n.t("maker.preview.three"), isOn: $model.draft.threePreviews).disabled(busy)
                    if model.draft.threePreviews {
                        Text(L10n.t("maker.preview.three.explainer"))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(L10n.t("ui.reserve")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !mode.editing {
                    Menu {
                        Button(L10n.t("maker.choose")) { model.chooseRoomPhoto() }
                        if model.cameraAccess == .authorized {
                            Section(L10n.t("maker.guidance")) {
                                Button(L10n.t("maker.take")) { model.submitRoom(prompt: model.draft.prompt, photo: .camera) }
                                    .disabled(model.displayedRoomsRemaining == 0)
                            }
                        }
                    } label: {
                        Label(L10n.t(model.draft.photo == nil ? "ui.addPhoto" : "ui.replacePhoto"), systemImage: "photo")
                    }.fixedSize().disabled(busy)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(L10n.t("maker.cancel")) {
                    if busy { model.cancelRoomCreation() }
                    model.dismissComposer()
                }.keyboardShortcut(.cancelAction)
                if model.displayedRoomsRemaining == 0 {
                    Button(L10n.t("ui.buyMore")) { model.openBuyRooms() }
                } else {
                    Button(model.composerSubmitLabel) { model.submitComposerDraft() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || invalid || (model.draft.photo == nil && model.draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in
            guard !busy, !mode.editing, let provider = providers.first else { return false }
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
                    guard !busy, dropID == request else { return }
                    if let input { model.creationNotice = nil; model.draft.photo = input }
                    else { model.creationNotice = CreationNotice(text: L10n.t("maker.photoTypes")) }
                }
            }
            return true
        }
        .onDisappear { dropID = UUID() }
    }
}

private struct PreviewPicker: View {
    @Environment(AppUIModel.self) private var model
    let preview: AppUIModel.RemotePreviewUIState
    let compact: Bool
    @State private var renaming = UIShot.reviewRename
    @FocusState private var editFocused: Bool
    @State private var suggesting = false

    private var canSubmitEdit: Bool {
        preview.canEdit && !model.remotePreviewBusy &&
            !model.remotePreviewEditPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitEdit() {
        guard canSubmitEdit else { return }
        Task {
            await model.submitRemoteReview()
            if model.creationNotice != nil { editFocused = true }
        }
    }

    private func suggestName() {
        let selected = preview.selectedPreview
        let currentName = model.draft.displayName
        let description = model.draft.prompt
        suggesting = true
        Task {
            defer { suggesting = false }
            let system = SystemLanguageModel.default
            var name = localName(for: selected)
            if case .available = system.availability,
               let response = try? await LanguageModelSession().respond(to: """
                    Suggest a short room name in \(L10n.t("maker.name.language")). Return just the name on one line, without quotes.
                    Room description: \(description)
                    Preview style: \(selected?.title ?? "")
                    """),
               let line = response.content.split(whereSeparator: \.isNewline).first {
                let title = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"“”")))
                if !title.isEmpty && title.utf16.count <= 80 { name = title }
            }
            guard model.remotePreview?.sessionId == preview.sessionId,
                  model.remotePreview?.selectedPreviewId == selected?.previewId,
                  model.remoteBuildStarted == nil,
                  model.draft.displayName == currentName else { return }
            model.draft.displayName = name
        }
    }

    private func localName(for item: RemoteRoomPreviewItem?) -> String {
        if let variant = item?.variantId, ["best_day", "makeover", "study"].contains(variant) {
            return L10n.t("maker.name.variant.\(variant)")
        }
        let words = model.draft.prompt.split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " ")
        return words.isEmpty || words.utf16.count > 80 ? L10n.t("maker.name.default") : words
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: compact ? 6 : 12) {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? 7 : 16) {
                        HStack {
                            Text(L10n.t("maker.preview.title")).font(.title2.bold())
                            Spacer()
                            Text(L10n.f(preview.previewsRemaining == 1 ? "maker.preview.remaining.one" : "maker.preview.remaining",
                                        preview.previewsRemaining)).foregroundStyle(.secondary)
                        }
                        if preview.referenceUsesPalette {
                            Text(L10n.t("maker.reference.palette")).foregroundStyle(.secondary)
                        }
                        if let selected = preview.selectedPreview, let image = NSImage(data: selected.imageData) {
                            Image(nsImage: image).resizable().scaledToFit()
                                .frame(maxWidth: .infinity).frame(height: compact ? 98 : 261)
                                .clipShape(.rect(cornerRadius: 10))
                        }
                        if let started = model.remoteBuildStarted {
                            if case .ready = model.creationStatus {
                                HStack {
                                    Text(L10n.t("ui.saved"))
                                    Spacer()
                                    Button(L10n.t("maker.build.done")) { model.dismissReadyNotice() }
                                        .keyboardShortcut(.cancelAction)
                                    Button(L10n.t("ui.useRoom")) { model.tryCreatedRoom() }
                                        .buttonStyle(.borderedProminent)
                                }
                            } else if case .working(_, let stage, let fraction) = model.creationStatus {
                                Text(stage.map { L10n.t("maker.stage.\($0.rawValue)") } ?? L10n.t("ui.building")).font(.headline)
                                if let fraction { ProgressView(value: fraction) } else { ProgressView() }
                                Text(L10n.t("maker.wait")).foregroundStyle(.secondary)
                                HStack {
                                    Text(L10n.t("maker.elapsed"))
                                    Text(started, style: .timer).monospacedDigit()
                                    Spacer()
                                    Button(L10n.t("maker.cancel")) { model.cancelRoomCreation() }
                                }
                            }
                        } else {
                            HStack(spacing: 9) {
                                ScrollView(.horizontal) {
                                    HStack(spacing: 9) {
                                        ForEach(preview.previews, id: \.previewId) { item in
                                            if let image = NSImage(data: item.imageData) {
                                                Button { model.remotePreview?.selectedPreviewId = item.previewId } label: {
                                                    Image(nsImage: image).resizable().scaledToFill()
                                                        .frame(width: compact ? 54 : 65, height: compact ? 30 : 38).clipShape(.rect(cornerRadius: 5))
                                                        .overlay {
                                                            if preview.selectedPreviewId == item.previewId {
                                                                RoundedRectangle(cornerRadius: 7).stroke(.tint, lineWidth: 2).padding(-2)
                                                            }
                                                        }
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel(item.title ?? L10n.t("ui.preview"))
                                                .accessibilityAddTraits(preview.selectedPreviewId == item.previewId ? .isSelected : [])
                                            }
                                        }
                                    }.padding(3)
                                }.scrollIndicators(.hidden)
                                if model.remotePreviewBusy { ProgressView().controlSize(.small) }
                                else if preview.canEdit {
                                    if preview.canReroll {
                                        Button(L10n.t("maker.preview.generateAnother")) { Task { await model.rerollRemotePreview() } }
                                            .disabled(model.hasPendingRemotePreviewEdit)
                                    }
                                }
                            }
                            if preview.canEdit && !model.remoteBuildFailed {
                                VStack(alignment: .leading, spacing: compact ? 3 : 6) {
                                    Text(L10n.t("maker.preview.edit.label")).font(.headline)
                                    HStack {
                                        TextEditor(text: $model.remotePreviewEditPrompt)
                                            .overlay(alignment: .topLeading) {
                                                if model.remotePreviewEditPrompt.isEmpty {
                                                    Text(L10n.t("maker.preview.editPlaceholder"))
                                                        .foregroundStyle(.secondary).padding(.leading, 5)
                                                        .allowsHitTesting(false).accessibilityHidden(true)
                                                }
                                            }
                                            .font(.body)
                                            .scrollContentBackground(.hidden)
                                            .frame(height: compact ? 42 : 64)
                                            .background(.background, in: .rect(cornerRadius: 6))
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 6)
                                                    .strokeBorder(editFocused ? Color.accentColor : Color.secondary.opacity(0.28))
                                                    .allowsHitTesting(false)
                                            }
                                            .accessibilityLabel(L10n.t("maker.preview.edit.label"))
                                            .focused($editFocused)
                                            .onKeyPress(keys: [.return], phases: .down) { press in
                                                guard press.modifiers.isEmpty else { return .ignored }
                                                submitEdit()
                                                return .handled
                                            }
                                        if model.hasPendingRemotePreviewEdit {
                                            Button(L10n.t("maker.preview.edit.clear")) {
                                                model.remotePreviewEditPrompt = ""
                                                model.creationNotice = nil
                                            }.buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            if let notice = model.creationNotice { CreationFailure(notice: notice, inline: true) }
                            if !model.remoteBuildFailed {
                                DisclosureGroup(L10n.t("maker.name.disclosure"), isExpanded: $renaming) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(L10n.t("maker.name.label")).font(.headline)
                                        HStack {
                                            TextField(L10n.t("maker.name.optional"), text: $model.draft.displayName)
                                                .accessibilityLabel(L10n.t("maker.name.label"))
                                            if suggesting { ProgressView().controlSize(.small) }
                                            Button(L10n.t("maker.name.suggest"), action: suggestName).disabled(suggesting)
                                        }
                                        Text(L10n.t("maker.name.limit"))
                                            .foregroundStyle(model.draft.displayName.utf16.count > 80 ? Color.red : .secondary)
                                    }.padding(.top, 4)
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id("review-end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .task {
                    if UIShot.reviewActions {
                        await Task.yield()
                        scroll.scrollTo("review-end", anchor: .bottom)
                    }
                }
            }
            if model.remoteBuildStarted == nil {
                reviewFooter
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(model.remotePreviewBusy)
        .onAppear { editFocused = preview.canEdit && model.remoteBuildStarted == nil && !model.remoteBuildFailed && !UIShot.reviewActions }
    }

    private var reviewFooter: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            Divider()
            HStack {
                if !model.remoteBuildFailed {
                    Text(L10n.t("maker.preview.reservation"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.t("maker.cancel")) { model.cancelRemotePreviewReview() }.keyboardShortcut(.cancelAction)
                if model.remoteBuildUnconfirmed {
                    Button(L10n.t("maker.build.check")) { Task { await model.refreshRemoteRooms() } }
                        .buttonStyle(.borderedProminent)
                } else if model.remoteBuildFailed {
                    Button(L10n.t("maker.build.startOver")) { model.restartRemoteRoomDraft() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(model.remoteReviewSubmitLabel) {
                        if model.hasPendingRemotePreviewEdit { submitEdit() }
                        else { Task { await model.submitRemoteReview() } }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.hasPendingRemotePreviewEdit ? !canSubmitEdit
                              : preview.selectedPreview == nil || model.draft.displayName.utf16.count > 80)
                }
            }
        }
    }
}

struct PackPicker: View {
    @Environment(AppUIModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var count = 5
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.t("rooms.buy.title")).font(.title2.bold())
            Picker(L10n.t("ui.pack"), selection: $count) {
                Text(L10n.t("ui.pack5")).tag(5)
                Text(L10n.t("ui.pack15")).tag(15)
            }.labelsHidden().pickerStyle(.radioGroup)
            Text(L10n.t("calls.browser")).foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(L10n.t("maker.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("ui.checkout")) {
                    guard let pack = model.displayedRemotePacks.first(where: { $0.rooms == count }) else { return }
                    Task {
                        do {
                            try await model.buyRoomPack(pack.id)
                            dismiss()
                        } catch {
                            failure = (error as? RoomMakerError)?.errorDescription ?? L10n.t("maker.network")
                        }
                    }
                }
                .disabled(!model.displayedRemotePacks.contains { $0.rooms == count })
                .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(model.checkoutBusy)
        .interactiveDismissDisabled(model.checkoutBusy)
    }
}
