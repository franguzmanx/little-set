import AppKit
import SwiftUI
import LittleSetAccount

extension AppUIModel {
    @MainActor var callsUnlocked: Bool {
        AppAccount.shared.mayUseCallCamera || (!UIShot.active && AppAccount.callCameraOverride)
    }

    @MainActor var callsCanPickCamera: Bool {
        callCameraLive || (callsUnlocked && callCamera == .ready)
    }

    @MainActor var callsGuideHint: String {
        if callsCanPickCamera { return L10n.t("notice.calls_pick_once") }
        if !callsUnlocked { return L10n.t("notice.calls_locked") }
        switch callCamera {
        case .needsRestart: return L10n.t("notice.calls_needs_restart")
        case .installing: return L10n.t("settings.status_installing")
        default: return L10n.t("notice.calls_needs_approval")
        }
    }

    @MainActor var callsTitle: String {
        if callCameraLive { return L10n.t("calls.sending") }
        if !callsUnlocked { return L10n.t(on ? "calls.useBackground" : "calls.use") }
        switch callCamera {
        case .ready: return L10n.t("calls.ready")
        case .installing: return L10n.t("settings.status_installing")
        case .needsRestart: return L10n.t("settings.restart_camera")
        case .notIncluded: return L10n.t("settings.status_not_included")
        default: return L10n.t("calls.setup")
        }
    }
}

struct CallsButton: View {
    @Environment(AppUIModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Button {
            if model.callsCanPickCamera {
                model.showsGuide.toggle()
            } else {
                if !model.callsUnlocked && !model.readOnly { usage.record("call_intent") }
                model.showsCallsSheet = true
            }
        } label: {
            HStack(spacing: 6) {
                if model.callCameraLive { Circle().fill(.green).frame(width: 8, height: 8) }
                Text(model.callsTitle)
            }
        }
        .popover(isPresented: $model.showsGuide, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(model.callsTitle).font(.headline)
                Text(model.callsGuideHint).fixedSize(horizontal: false, vertical: true)
                if !model.staleCallApps.isEmpty && !model.callCameraLive {
                    Text(L10n.f("notice.stale_call_apps", model.formattedStaleCallApps()))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let url = URL(string: L10n.t("calls.setupGuideURL")) {
                    Link(L10n.t("calls.setupGuide"), destination: url)
                }
            }.padding(18).frame(width: 258)
        }
    }
}

struct CallsSheet: View {
    @Environment(AppUIModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var authorizing = false
    private var account: AccountService { AppAccount.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !model.callsUnlocked {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 54, height: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t(model.on ? "calls.backgroundLicense" : "calls.license")).font(.title2.bold())
                        Text(L10n.t("calls.price")).font(.headline)
                    }
                }
                Text(L10n.t("calls.includes"))
                Text(L10n.t(account.isSignedIn ? "calls.browser" : "calls.signInBrowser")).foregroundStyle(.secondary)
                if let message = account.message { Text(message).foregroundStyle(.secondary) }
                HStack {
                    Button(L10n.t("calls.restore")) { authorize(buy: false) }.buttonStyle(.link)
                    Spacer()
                    if account.isWorking { ProgressView().controlSize(.small) }
                    Button(L10n.t("maker.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(L10n.t(account.isSignedIn ? "calls.buy" : "calls.signBuy")) { authorize(buy: true) }
                        .keyboardShortcut(.defaultAction)
                }.disabled(authorizing || account.isWorking)
            } else {
                Text(setupTitle).font(.title2.bold())
                Text(setupDetail)
                HStack {
                    Spacer()
                    Button(L10n.t("calls.later")) { dismiss() }.keyboardShortcut(.cancelAction)
                    if model.needsMoveToApplications {
                        Button(L10n.t("install.move_button")) {
                            dismiss()
                            _ = AppInstallLocation.promptAndMoveIfNeeded()
                        }
                    } else {
                        switch model.callCamera {
                        case .needsApproval:
                            Button(L10n.t("notice.open_system_settings")) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }.keyboardShortcut(.defaultAction)
                        case .notInstalled:
                            Button(L10n.t("calls.install")) {
                                model.engine?.vcam.install()
                                model.refresh()
                            }.keyboardShortcut(.defaultAction)
                        case .needsRestart:
                            Button(L10n.t("settings.restart_camera")) { model.restartCallCamera() }
                        case .installing: ProgressView().controlSize(.small)
                        case .ready, .notIncluded: EmptyView()
                        }
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 460)
        .onChange(of: model.callCamera) { _, state in if state == .ready { dismiss() } }
        .onChange(of: model.callsUnlocked) { _, unlocked in
            if unlocked && model.callCamera == .ready { dismiss() }
        }
    }

    private var setupTitle: String {
        switch model.callCamera {
        case .needsApproval: return L10n.t("calls.approve")
        case .needsRestart: return L10n.t("settings.restart_camera")
        default: return L10n.t("calls.setupTitle")
        }
    }

    private var setupDetail: String {
        if model.needsMoveToApplications { return L10n.t("settings.reason_applications") }
        switch model.callCamera {
        case .needsApproval: return L10n.t("calls.approveDetail")
        case .needsRestart: return L10n.t("settings.reason_restart")
        case .notIncluded: return L10n.t("settings.status_not_included")
        case .ready: return L10n.t("notice.calls_pick_once")
        default: return L10n.t("calls.setupDetail")
        }
    }

    private func authorize(buy: Bool) {
        guard !model.readOnly, !authorizing, !account.isWorking else { return }
        authorizing = true
        if buy { usage.record("buy_clicked", ["source": "calls"]) }
        Task {
            defer { authorizing = false }
            if !account.isSignedIn {
                await account.signIn()
                if account.isSignedIn { usage.record("signed_in") }
            } else if !buy { await account.refreshNow() }
            if buy, let url = account.checkoutURL(language: AppLanguage.current) {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
