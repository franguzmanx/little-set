// Settings: one page, a grouped Form built only from the system's own pieces (Section, Toggle, LabeledContent), as a small
// System Settings pane is. Five things: the call camera's state, the purchase, the menu bar extra, the anonymous usage switch,
// and camera access when macOS has not allowed it. The app keeps the AppKit lifecycle (bench and --headless need it), so Settings is an AppKit window hosting
// this view; ⌘, opens it.
import SwiftUI
import AppKit
import AVFoundation
import ServiceManagement
import LittleSetAccount

extension Color {
    /// Secondary text on glass. The system `.secondary` is about 3:1 on light glass; this is about 6:1 in light and dark.
    static var helpText: Color { Color.primary.opacity(0.66) }
}

struct SettingsView: View {
    @Environment(AppUIModel.self) private var model
    private var account: AccountService { AppAccount.shared }
    @State private var shareUsage = usage.isOn
    @State private var openAtLogin = (!UIShot.active && Bundle.main.bundleURL.pathExtension == "app") ? (SMAppService.mainApp.status == .enabled) : false

    var body: some View {
        let _ = LanguageStore.shared.revision
        @Bindable var model = model
        @Bindable var lang = LanguageStore.shared
        @Bindable var updater = AppUpdater.shared
        Form {
            Section {
                LabeledContent {
                    if model.callCamera == .needsApproval && account.mayUseCallCamera {
                        Button(L10n.t("notice.open_system_settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(url) }
                        }
                    } else if model.callCamera == .needsRestart && account.mayUseCallCamera {
                        HStack(spacing: 8) {
                            Button(L10n.t("settings.restart_camera")) { model.restartCallCamera() }
                            Button(L10n.t("notice.open_system_settings")) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(url) }
                            }
                        }
                    } else if model.needsMoveToApplications && account.mayUseCallCamera {
                        Button(L10n.t("install.move_button")) {
                            _ = AppInstallLocation.promptAndMoveIfNeeded()
                        }
                    } else {
                        Text(callCameraStatus)
                    }
                } label: {
                    Text(L10n.t("settings.camera_for_calls"))
                    if let why = callCameraReason { Text(why) }
                }
            }
            PurchaseSection(revision: lang.revision)
            Section {
                OptionToggle(title: L10n.t("settings.mirror_preview"), help: L10n.t("settings.mirror_preview_help"), isOn: $model.mirrorPreview)
                Picker(L10n.t("settings.language"), selection: $lang.choice) {
                    ForEach(AppLanguage.allCases) { item in
                        Text(item.nativeLabel).tag(item)
                    }
                }
                .id(lang.revision)
                OptionToggle(title: L10n.t("settings.show_in_menu_bar"), help: L10n.t("settings.show_in_menu_bar_help"), isOn: $model.showInMenuBar)
                if Bundle.main.bundleURL.pathExtension == "app" || UIShot.active {
                    OptionToggle(title: L10n.t("settings.open_at_login"), help: L10n.t("settings.open_at_login_help"), isOn: $openAtLogin)
                        .onChange(of: openAtLogin) { _, on in
                            guard !UIShot.active else { return }
                            do {
                                if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            } catch {
                                logLine("login item toggle failed: \(error)")
                                openAtLogin = (SMAppService.mainApp.status == .enabled)
                            }
                            model.openAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
                            if model.openAtLoginEnabled { model.dismissLoginOffer() }
                        }
                }
                if updater.available || UIShot.active {
                    OptionToggle(title: L10n.t("settings.auto_updates"), help: L10n.t("settings.auto_updates_help"), isOn: $updater.automaticallyChecksForUpdates)
                    LabeledContent(L10n.t("menu.check_updates")) {
                        Button(L10n.t("settings.check_updates")) { updater.checkForUpdates() }
                            .disabled(!updater.canCheckForUpdates && !UIShot.active)
                    }
                }
                OptionToggle(title: L10n.t("settings.share_usage"), help: L10n.t("settings.share_usage_help"), isOn: $shareUsage)
                    .onChange(of: shareUsage) { _, on in usage.isOn = on }
                LabeledContent {
                    HStack(spacing: 8) {
                        Button(L10n.t("settings.open_rooms_folder")) { model.openUserRoomsFolder() }
                        Button(L10n.t("settings.reload_rooms")) { model.reloadRooms() }
                    }
                } label: {
                    Text(L10n.t("settings.custom_rooms_label"))
                    Text(L10n.t("settings.custom_rooms_help"))
                }
                LabeledContent {
                    Button(L10n.t("settings.feedback_button")) {
                        FeedbackWindow.show(model: model)
                    }
                } label: {
                    Text(L10n.t("settings.feedback_label"))
                    Text(L10n.t("settings.feedback_help"))
                }
            }
            if model.cameraAccess != .authorized {
                Section {
                    LabeledContent {
                        Button(L10n.t("notice.open_system_settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") { NSWorkspace.shared.open(url) }
                        }
                    } label: {
                        Text(L10n.t("settings.camera_access"))
                        Text(model.cameraAccess == .notDetermined ? L10n.t("settings.camera_not_asked") : L10n.t("settings.camera_not_allowed"))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .paneToggleStyle()
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle(L10n.t("settings.title"))
        .onAppear {
            model.refresh()
            if !UIShot.active && Bundle.main.bundleURL.pathExtension == "app" {
                openAtLogin = (SMAppService.mainApp.status == .enabled)
            }
        }
    }

    /// One line under the row explaining status and what to do.
    private var callCameraReason: String? {
        if model.callCamera == .notIncluded || model.callCamera == .installing { return nil }
        if !account.mayUseCallCamera { return L10n.t("settings.reason_buy") }
        switch model.callCamera {
        case .ready:
            if !UIShot.active && !model.staleCallApps.isEmpty {
                return L10n.f("notice.stale_call_apps", model.formattedStaleCallApps())
            }
            return L10n.t("settings.reason_ready")
        case .needsApproval: return L10n.t("settings.reason_approval")
        case .needsRestart: return L10n.t("settings.reason_restart")
        default: return L10n.t("settings.reason_applications")
        }
    }

    /// Locked until bought. After that, only what CoreMediaIO and the extension truthfully report.
    private var callCameraStatus: String {
        if model.callCamera == .notIncluded { return L10n.t("settings.status_not_included") }
        guard account.mayUseCallCamera else { return L10n.t("settings.status_locked") }
        switch model.callCamera {
        case .ready: return L10n.t("settings.status_ready")
        case .needsApproval: return L10n.t("settings.status_needs_approval")
        case .needsRestart: return L10n.t("settings.status_needs_restart")
        case .installing: return L10n.t("settings.status_installing")
        case .notInstalled, .notIncluded: return L10n.t("settings.status_not_installed")
        }
    }
}

/// The Settings window: one, reused. A standard titled window.
enum SettingsWindow {
    private static var window: NSWindow?
    private static var languageObserver: NSObjectProtocol?

    static func make(model: AppUIModel, shot: Bool = false, defaults: UserDefaults = .standard) -> NSWindow {
        let root = SettingsView().environment(model).defaultAppStorage(defaults)
        let hc = NSHostingController(rootView: AnyView(shot ? AnyView(root.environment(\.controlActiveState, .key)) : AnyView(root)))
        hc.sizingOptions = [.preferredContentSize]
        let w: NSWindow = shot ? ShotWindow(contentViewController: hc) : NSWindow(contentViewController: hc)
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.title = L10n.t("settings.title")
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        w.collectionBehavior.insert(.fullScreenNone)
        if !shot {
            if let old = languageObserver { NotificationCenter.default.removeObserver(old) }
            languageObserver = NotificationCenter.default.addObserver(forName: .appLanguageDidChange, object: nil, queue: .main) { [weak w] _ in
                w?.title = L10n.t("settings.title")
            }
        }
        return w
    }

    static func show(model: AppUIModel) {
        let w = window ?? make(model: model)
        if window == nil { window = w; w.center() }
        w.title = L10n.t("settings.title")
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

/// A switch with one line of help under its title. Two Texts in a Toggle label: the system lays out title and subtitle.
struct OptionToggle: View {
    let title: String, help: String
    @Binding var isOn: Bool
    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title)
            Text(help)
        }
    }
}

// MARK: Switch look for off-screen shots

extension View {
    /// Live: the system switch. Off-screen (UI_SHOT) AppKit draws every switch in its inactive grey, so there the switch is drawn by
    /// hand to look like the active system one. Only the capture selects it.
    @ViewBuilder func paneToggleStyle() -> some View {
        if UIShot.active { toggleStyle(ShotSwitchStyle()) } else { toggleStyle(.switch) }
    }
}

struct ShotSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Group(subviews: configuration.label) { parts in
                    ForEach(parts.indices, id: \.self) { i in
                        if i == 0 { parts[i] } else { parts[i].font(.callout).foregroundStyle(.secondary) }
                    }
                }
            }
            Spacer(minLength: 12)
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule().fill(configuration.isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(0.18)))
                Circle().fill(.white).shadow(color: .black.opacity(0.25), radius: 1.5, y: 1).padding(2)
            }
            .frame(width: 38, height: 22)
            .opacity(enabled ? 1 : 0.45)
        }
    }
}
