import SwiftUI
import AppKit
import ServiceManagement
import LittleSetAccount
import AVFoundation

extension Color {
    static var helpText: Color { Color.primary.opacity(0.66) }
}

private struct SettingsView: View {
    @Environment(AppUIModel.self) private var model
    let tabs: SettingsTabs
    @State private var shareUsage = usage.isOn
    @State private var packs = false
    @State private var setup = false

    var body: some View {
        @Bindable var model = model
        @Bindable var lang = LanguageStore.shared
        @Bindable var updater = AppUpdater.shared
        Form {
            if tabs.account {
                PurchaseSection(revision: lang.revision)
                Section {
                    if AppAccount.shared.mayUseCallCamera {
                        LabeledContent(model.remoteRoomsRemaining == nil ? L10n.t("ui.rooms") : model.balanceLabel) {
                            Button(L10n.t("ui.buyMore")) { packs = true }
                        }.task { await model.refreshRemoteBalance() }
                    }
                    LabeledContent(L10n.t("settings.camera_for_calls")) {
                        if model.callCamera == .notIncluded || (model.callsUnlocked && model.callCamera == .ready) {
                            Text(model.callCameraLive ? model.callsTitle : L10n.t(model.callCamera == .ready ? "settings.status_ready" : "settings.status_not_included"))
                        } else {
                            Button(model.callsTitle) { setup = true }
                        }
                    }
                }
            } else {
                Section {
                    Picker(L10n.t("settings.language"), selection: $lang.choice) {
                        ForEach(AppLanguage.allCases) { item in Text(item.nativeLabel).tag(item) }
                    }.id(lang.revision)
                    if Bundle.main.bundleURL.pathExtension == "app" || UIShot.active {
                        Toggle(L10n.t("settings.open_at_login"), isOn: Binding(get: { model.openAtLoginEnabled }, set: setLogin))
                    }
                    Toggle(L10n.t("settings.show_in_menu_bar"), isOn: $model.showInMenuBar)
                }
                Section {
                    if updater.available || UIShot.active {
                        Toggle(L10n.t("settings.auto_updates"), isOn: $updater.automaticallyChecksForUpdates)
                    }
                    Toggle(isOn: $shareUsage) {
                        Text(L10n.t("settings.share_usage"))
                        Text(L10n.t("settings.share_usage_help"))
                    }.onChange(of: shareUsage) { _, on in if !UIShot.active { usage.isOn = on } }
                }
                Section {
                    LabeledContent(L10n.t("settings.custom_rooms_label")) {
                        Button(L10n.t("settings.open_rooms_folder")) { model.openUserRoomsFolder() }
                        Button(L10n.t("settings.reload_rooms")) { model.reloadRooms() }
                    }
                }
                if model.cameraAccess == .denied || model.cameraAccess == .restricted {
                    Section { CameraAccessNotice() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 488, height: tabs.account ? 244 : (model.cameraAccess == .denied || model.cameraAccess == .restricted ? 406 : 316))
        .sheet(isPresented: $packs) { PackPicker().padding(24).frame(width: 460) }
        .sheet(isPresented: $setup) { CallsSheet() }
        .onAppear { model.refresh() }
    }

    private func setLogin(_ enabled: Bool) {
        guard !UIShot.active else { return }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { logLine("login item toggle failed: \(error)") }
        model.openAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }
}

@Observable private final class SettingsTabs: NSObject, NSToolbarDelegate {
    var account = false
    weak var window: NSWindow?
    private let generalID = NSToolbarItem.Identifier("general")
    private let accountID = NSToolbarItem.Identifier("account")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [generalID, accountID] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [generalID, accountID] }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [generalID, accountID] }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = L10n.t("settings." + id.rawValue)
        item.image = NSImage(systemSymbolName: id == generalID ? "gearshape" : "person.crop.circle",
                             accessibilityDescription: item.label)
        item.target = self
        item.action = #selector(selectTab(_:))
        return item
    }

    @objc private func selectTab(_ item: NSToolbarItem) { select(account: item.itemIdentifier == accountID) }

    func select(account: Bool) {
        self.account = account
        let id = account ? accountID : generalID
        window?.toolbar?.selectedItemIdentifier = id
        window?.title = L10n.t("settings." + id.rawValue)
        for item in window?.toolbar?.items ?? [] { item.label = L10n.t("settings." + item.itemIdentifier.rawValue) }
    }
}

enum SettingsWindow {
    private static var window: NSWindow?
    private static var tabs: SettingsTabs?
    private static var languageObserver: NSObjectProtocol?

    static func make(model: AppUIModel, shot: Bool = false, defaults: UserDefaults = .standard) -> NSWindow {
        let tabs = SettingsTabs()
        let root = SettingsView(tabs: tabs).environment(model).defaultAppStorage(defaults)
        let host = NSHostingController(rootView: root)
        host.sizingOptions = [.preferredContentSize]
        let window: NSWindow = shot ? ShotWindow(contentViewController: host) : NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenNone)
        window.toolbarStyle = .preference
        let toolbar = NSToolbar(identifier: "Settings")
        toolbar.delegate = tabs
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        tabs.window = window
        tabs.select(account: shot && UIShot.env["UI_SCREEN"] == "account")
        if !shot {
            self.tabs = tabs
            languageObserver = NotificationCenter.default.addObserver(forName: .appLanguageDidChange, object: nil, queue: .main) { [weak tabs] _ in
                if let tabs { tabs.select(account: tabs.account) }
            }
        }
        return window
    }

    static func show(model: AppUIModel, account: Bool = false) {
        let w = window ?? make(model: model)
        if window == nil { window = w; w.center() }
        if account { tabs?.select(account: true) }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
