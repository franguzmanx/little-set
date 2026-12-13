// The menu bar and the menu bar extra of the product window (ported from the Commands in experiments/app-ui/shell/Room.swift).
// Standard menus: App, File, Edit, View, Camera, Room, Window, Help. Title-style capitalisation; an ellipsis only where more input
// follows; a checkmark on the current camera and room; items not ready yet are disabled, not hidden. Shortcuts: ⌘, Settings,
// BENCH=1 keeps the old development menus (Cameras.swift, Clips.swift).
import AppKit

final class ShellMenus: NSObject, NSMenuDelegate, NSMenuItemValidation {
    let model: AppUIModel
    weak var delegate: AppDelegate?
    private var status: NSStatusItem?
    private let cameraMenu = NSMenu(title: L10n.t("menu.camera")), roomMenu = NSMenu(title: L10n.t("menu.room")), statusMenu = NSMenu()

    init(model: AppUIModel, delegate: AppDelegate) {
        self.model = model; self.delegate = delegate
        super.init()
        NSWindow.allowsAutomaticWindowTabbing = false        // one window: no tab items in View and Window
        NSApp.mainMenu = mainMenu()
        model.onMenuBarChange = { [weak self] in self?.setStatusItem($0) }
        setStatusItem(model.showInMenuBar)
        NotificationCenter.default.addObserver(forName: .appLanguageDidChange, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.cameraMenu.title = L10n.t("menu.camera")
            self.roomMenu.title = L10n.t("menu.room")
            NSApp.mainMenu = self.mainMenu()
        }
    }

    private func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.keyEquivalentModifierMask = mods
        it.target = target
        return it
    }
    private func top(_ menu: NSMenu, in bar: NSMenu) { let it = NSMenuItem(); it.submenu = menu; bar.addItem(it) }

    private func mainMenu() -> NSMenu {
        let bar = NSMenu(), name = appDisplayName

        let app = NSMenu(title: name)
        app.addItem(item(L10n.f("menu.about", name), #selector(about), target: self))
        if MainActor.assumeIsolated({ AppUpdater.shared.available }) {
            app.addItem(item(L10n.t("menu.check_updates"), #selector(checkForUpdates), target: self))
        }
        app.addItem(.separator())
        app.addItem(item(L10n.t("menu.settings"), #selector(openSettings), ",", target: self))
        app.addItem(.separator())
        let services = NSMenu(title: L10n.t("menu.services")), sItem = NSMenuItem(title: L10n.t("menu.services"), action: nil, keyEquivalent: "")
        sItem.submenu = services; NSApp.servicesMenu = services; app.addItem(sItem)
        app.addItem(.separator())
        app.addItem(item(L10n.f("menu.hide_app", name), #selector(NSApplication.hide(_:)), "h"))
        app.addItem(item(L10n.t("menu.hide_others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        app.addItem(item(L10n.t("menu.show_all"), #selector(NSApplication.unhideAllApplications(_:))))
        app.addItem(.separator())
        app.addItem(item(L10n.f("menu.quit", name), #selector(NSApplication.terminate(_:)), "q"))
        top(app, in: bar)

        let file = NSMenu(title: L10n.t("menu.file"))
        file.addItem(item(L10n.t("ui.newRoom"), #selector(newRoom), "n", target: self))
        file.addItem(item(L10n.t("menu.close_window"), #selector(NSWindow.performClose(_:)), "w"))
        top(file, in: bar)

        let edit = NSMenu(title: L10n.t("menu.edit"))
        edit.addItem(item(L10n.t("menu.cut"), #selector(NSText.cut(_:)), "x"))
        edit.addItem(item(L10n.t("menu.copy"), #selector(NSText.copy(_:)), "c"))
        edit.addItem(item(L10n.t("menu.paste"), #selector(NSText.paste(_:)), "v"))
        edit.addItem(item(L10n.t("menu.select_all"), #selector(NSText.selectAll(_:)), "a"))
        top(edit, in: bar)

        let view = NSMenu(title: L10n.t("menu.view"))
        view.addItem(item(L10n.t("ui.show_rooms"), #selector(toggleShelf), "r", target: self))
        view.addItem(item(L10n.t("menu.hide_controls"), #selector(toggleControls), "t", [.command, .option], target: self))
        view.addItem(.separator())
        view.addItem(item(L10n.t("menu.zoom_in"), #selector(zoomIn), "+", target: self))
        view.addItem(item(L10n.t("menu.zoom_out"), #selector(zoomOut), "-", target: self))
        view.addItem(item(L10n.t("menu.reset_zoom"), #selector(resetZoom), "0", target: self))
        view.addItem(.separator())
        view.addItem(item(L10n.t("menu.enter_full_screen"), #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))
        top(view, in: bar)

        cameraMenu.title = L10n.t("menu.camera")
        roomMenu.title = L10n.t("menu.room")
        cameraMenu.delegate = self; top(cameraMenu, in: bar)
        roomMenu.delegate = self; top(roomMenu, in: bar)

        let window = NSMenu(title: L10n.t("menu.window"))
        window.addItem(item(L10n.t("menu.minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"))
        window.addItem(item(L10n.t("menu.zoom"), #selector(NSWindow.performZoom(_:))))
        window.addItem(.separator())
        window.addItem(item(L10n.t("menu.bring_all_front"), #selector(NSApplication.arrangeInFront(_:))))
        NSApp.windowsMenu = window; top(window, in: bar)

        let help = NSMenu(title: L10n.t("menu.help"))                  // the system adds its search field
        help.addItem(item(L10n.t("calls.guide"), #selector(showGuide), target: self))
        help.addItem(item(L10n.f("menu.app_help", appDisplayName), #selector(openHelp), "?", target: self))
        help.addItem(item(L10n.t("menu.send_feedback"), #selector(openFeedback), target: self))
        NSApp.helpMenu = help; top(help, in: bar)
        statusMenu.delegate = self
        return bar
    }

    // Camera, Room and the menu bar extra are built again each time they open, so they show what is true now.
    func menuNeedsUpdate(_ menu: NSMenu) {
        model.refresh()
        menu.removeAllItems()
        if menu === cameraMenu { addCameras(to: menu) }
        else if menu === roomMenu {
            menu.addItem(item(L10n.t(model.on ? "menu.turn_room_off" : "menu.turn_room_on"), #selector(toggleOn), "o", [.command, .option], target: self))
            if model.room?.isUserOwned == true {
                menu.addItem(item(L10n.t("maker.rename"), #selector(rename), target: self))
                menu.addItem(item(L10n.t("ui.copy"), #selector(copyRoom), target: self))
                menu.addItem(item(L10n.t("maker.delete"), #selector(deleteRoom), target: self))
            }
            menu.addItem(.separator())
            addRooms(to: menu)
        } else if menu === statusMenu {
            menu.addItem(item(L10n.f("menu.open_app", appDisplayName), #selector(openMain), target: self))
            menu.addItem(item(L10n.t(model.on ? "menu.turn_room_off" : "menu.turn_room_on"), #selector(toggleOn), target: self))
            addPictureCommands(to: menu)
            menu.addItem(.separator())
            addRooms(to: menu, installedOnly: true)
            menu.addItem(.separator())
            let cams = NSMenu(), c = NSMenuItem(title: L10n.f("menu.camera_colon", model.currentCamera?.name ?? L10n.t("menu.none")), action: nil, keyEquivalent: "")
            addCameras(to: cams); c.submenu = cams; menu.addItem(c)
            if !isPackagedApp && ClipUI.shared.recording {
                menu.addItem(.separator())
                menu.addItem(item(L10n.t("menu.stop_recording_clip"), #selector(stopClip), target: self))
            }
            menu.addItem(.separator())
            if MainActor.assumeIsolated({ AppUpdater.shared.available }) {
                menu.addItem(item(L10n.t("menu.check_updates"), #selector(checkForUpdates), target: self))
            }
            menu.addItem(item(L10n.t("menu.send_feedback"), #selector(openFeedback), target: self))
            menu.addItem(item(L10n.t("menu.settings"), #selector(openSettings), target: self))
            menu.addItem(item(L10n.f("menu.quit", appDisplayName), #selector(NSApplication.terminate(_:))))
        }
    }

    /// Who is shown in the picture, for when the window is behind a call.
    private func addPictureCommands(to menu: NSMenu) {
        let only = item(L10n.t("menu.show_only_me"), #selector(togglePeople), target: self)
        only.state = model.hidePeopleBehind ? .on : .off
        menu.addItem(only)
    }

    private func addCameras(to menu: NSMenu) {
        if model.cameras.isEmpty { let it = item(L10n.t("menu.no_camera"), nil); it.isEnabled = false; menu.addItem(it); return }
        for c in model.cameras {
            let it = item(c.name, #selector(pickCamera(_:)), target: self)
            it.representedObject = c.id; it.state = c.id == model.current ? .on : .off
            it.image = NSImage(systemSymbolName: c.symbol, accessibilityDescription: nil)
            menu.addItem(it)
        }
    }

    /// `installedOnly`: the menu bar extra lists the rooms this Mac has, without the ones coming soon.
    private func addRooms(to menu: NSMenu, installedOnly: Bool = false) {
        menu.autoenablesItems = false
        for r in model.rooms where r.available || !installedOnly {
            let label = r.localizedName
            let it = item(r.available ? label : L10n.f("menu.coming_soon_paren", label), r.available ? #selector(pickRoom(_:)) : nil, target: self)
            it.representedObject = r.id
            it.state = r.id == model.roomID ? .on : .off
            it.isEnabled = r.available && !model.loadingRoom
            menu.addItem(it)
        }
    }

    func validateMenuItem(_ it: NSMenuItem) -> Bool {
        if it.action == #selector(newRoom) { return model.canCreate && delegate?.window?.attachedSheet == nil }
        if it.action == #selector(toggleShelf) { it.title = L10n.t(model.ui.stripOpen ? "ui.hide_rooms" : "ui.show_rooms") }
        if it.action == #selector(toggleControls) { it.title = L10n.t(model.controlsVisible ? "menu.hide_controls" : "menu.show_controls") }
        if it.action == #selector(zoomIn) { return !model.engineCamera.isEmpty && model.zoom < ManualZoom.range.upperBound }
        if it.action == #selector(zoomOut) { return !model.engineCamera.isEmpty && model.zoom > ManualZoom.range.lowerBound }
        if it.action == #selector(resetZoom) { return !model.engineCamera.isEmpty }
        if it.action == #selector(checkForUpdates) { return MainActor.assumeIsolated { AppUpdater.shared.canCheckForUpdates } }
        return true
    }

    @objc private func zoomIn() { model.setZoom(model.zoom + ManualZoom.step) }
    @objc private func zoomOut() { model.setZoom(model.zoom - ManualZoom.step) }
    @objc private func resetZoom() { model.setZoom(1) }

    @objc private func about() {
        Brand.showAbout()
        NSApp.activate()
    }
    @objc private func checkForUpdates() {
        MainActor.assumeIsolated { AppUpdater.shared.checkForUpdates() }
        NSApp.activate()
    }
    @objc private func openSettings() { SettingsWindow.show(model: model) }
    @objc private func openMain() { delegate?.window?.makeKeyAndOrderFront(nil); NSApp.activate() }
    @objc private func toggleControls() {
        model.controlsVisible.toggle()
        if model.controlsVisible { model.showControlsNow() } else { model.closeStrip() }
    }
    @objc private func toggleShelf() { openMain(); model.togglePill() }
    @objc private func newRoom() { openMain(); model.openComposer(.create) }
    @objc private func rename() { openMain(); model.beginRename(model.room) }
    @objc private func copyRoom() { if let room = model.room { openMain(); model.openComposer(.edit(room)) } }
    @objc private func deleteRoom() { openMain(); model.deleteTarget = model.room }
    @objc private func showGuide() {
        openMain()
        model.controlsVisible = true
        model.idle = false
        model.showsGuide = true
    }
    @objc private func toggleOn() { model.toggle() }
    @objc private func togglePeople() { model.hidePeopleBehind.toggle() }
    @objc private func openHelp() { if let url = URL(string: L10n.t("help.url")) { NSWorkspace.shared.open(url) } }
    @objc private func openFeedback() { MainActor.assumeIsolated { FeedbackWindow.show(model: model) } }
    @objc private func stopClip() { if ClipUI.shared.recording { model.recordClip?() } }
    @objc private func pickRoom(_ item: NSMenuItem) {
        if let room = model.rooms.first(where: { $0.id == item.representedObject as? String }) { model.pickRoom(room) }
    }
    @objc private func pickCamera(_ s: NSMenuItem) { if let id = s.representedObject as? String { model.pick(id) } }

    /// The menu bar extra: a template symbol and a plain menu of commands. "Show in menu bar" in Settings adds and removes it.
    private func setStatusItem(_ show: Bool) {
        if show, status == nil {
            let s = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            s.button?.image = Brand.menuBarImage()          // the brand glyph, a template image: macOS tints it
            s.button?.toolTip = appDisplayName
            s.menu = statusMenu
            status = s
        } else if !show, let s = status {
            NSStatusBar.system.removeStatusItem(s); status = nil
        }
    }
}
