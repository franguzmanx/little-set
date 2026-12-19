// Interface capture, for review screenshots only. Off unless UI_SHOT is set. It never shows anything on screen:
//   - accessory activation policy (no Dock icon, never frontmost, never takes focus);
//   - the window sits outside the display or behind the desktop for popovers; the window server still composites it and the process reads back its own window
//     (no screen recording permission);
//   - no engine, no camera, no virtual camera, no network: the main window shows the set's still picture where the live picture goes,
//     and the camera list is two generic names;
//   - preferences go to a private defaults suite, removed at the end.
// UI_SHOT=<png> UI_SCREEN=main|settings|menubar APPEARANCE=light|dark [ACCOUNT=free|pro] [RECORDING=1] [UI_WIDTH=<pt>]  LiveSplat <set> <out>
//   menubar: the menu bar glyph as macOS tints a template image, on a light and a dark bar (no window at all).
// UI_STATE=welcome|strip|your-rooms|camera|guide|calls|create|remote-preview|buy-rooms|making|ready|result
// Debug room fixtures: UI_SCREEN=room-sheet UI_STATE=failed-composer|remote-preview.
// UI_FAILURE=preview|service|connection|photo UI_REFUNDED=0|1 for failed-composer.
// UI_EDIT_TEXT, UI_RENAME=1, UI_ROOM_NAME, UI_REVIEW_MAX_HEIGHT, UI_REVIEW_SCROLL=actions configure remote-preview.
// UI_TOUR=<existing directory> records timestamped frames while moving through empty rooms.
// UI_ROOMS_DIR can point at a catalog of public sample rooms, UI_CAMERA_FRAME at a synthetic test image.
import SwiftUI
import AppKit
import AVFoundation
import CoreImage

enum UIShot {
    static let env = ProcessInfo.processInfo.environment
    static var active: Bool { env["UI_SHOT"] != nil }
    static let suite = "dev.local.livesplat.uishot"

    static var roomRecoveryFixture: Bool {
        #if DEBUG
        return active && ["failed-composer", "remote-preview"].contains(env["UI_STATE"] ?? "")
        #else
        return false
        #endif
    }

    static var reviewHeight: CGFloat? {
        guard roomRecoveryFixture, let raw = env["UI_REVIEW_MAX_HEIGHT"], let height = Double(raw),
              height.isFinite, (240...820).contains(height) else { return nil }
        return CGFloat(height)
    }

    static var reviewActions: Bool { roomRecoveryFixture && env["UI_REVIEW_SCROLL"] == "actions" }
    static var reviewRename: Bool { roomRecoveryFixture && env["UI_RENAME"] == "1" }

    static func run() -> Never {
        let app = UIShotApp.shared
        app.setActivationPolicy(.accessory)
        let d = UIShotDelegate()
        app.delegate = d
        app.run()
        exit(0)
    }
}

/// Reports itself as active so AppKit draws the active look without the app ever being frontmost.
final class UIShotApp: NSApplication {
    override var isActive: Bool { true }
}

/// An off-screen window that draws as if it were the key window. The three `_has…Appearance` names are AppKit-private; only the
/// capture creates this class, so the live windows never use them.
final class ShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override func constrainFrameRect(_ r: NSRect, to s: NSScreen?) -> NSRect { r }       // allow a position outside every display
    @objc(_hasActiveAppearance) func shotActive() -> Bool { true }
    @objc(_hasKeyAppearance) func shotKey() -> Bool { true }
    @objc(_hasMainAppearance) func shotMain() -> Bool { true }
}

/// The main window as the product shows it, with the set's still picture under the controls.
private struct MainShot: View {
    @Environment(AppUIModel.self) private var model
    let picture: NSImage?
    var silhouette = false
    var body: some View {
        ZStack {
            if UIShot.env["UI_TOUR"] != nil, let room = model.room {
                VideoLayerPicture(picture: RoomCatalog.picture(for: room, thumbnail: false) ?? NSImage()).id(room.id)
            } else if UIShot.env["UI_STATE"] == "pull", let pic = picture { VideoLayerPicture(picture: pic) }
            else if let pic = picture { Image(nsImage: pic).resizable().aspectRatio(contentMode: .fill) } else { Color.gray }
            if silhouette { Silhouette() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
        .ignoresSafeArea()
    }
}

private struct ShotRoomSwitcher: RoomSwitching {
    func switchRoom(to directory: URL, swapDelay: TimeInterval, willSwap: (() -> Void)?, completion: @escaping (Bool) -> Void) {
        willSwap?()
        DispatchQueue.main.asyncAfter(deadline: .now() + swapDelay) { completion(true) }
    }
}

final class UIShotDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    private var far = NSPoint(x: -6200, y: 140)

    func applicationDidFinishLaunching(_ n: Notification) {
        UserDefaults.standard.removePersistentDomain(forName: UIShot.suite)
        let store = UserDefaults(suiteName: UIShot.suite)!
        let screen = UIShot.env["UI_SCREEN"] ?? "main"
        let dark = UIShot.env["APPEARANCE"] == "dark"
        let maker: any RoomMaker
        if UIShot.roomRecoveryFixture {
            maker = RemoteRoomMaker(configuration: .init(
                apiBase: URL(string: "https://room-fixture.invalid")!,
                accountState: { .init(plan: .free(email: nil), signedPlanToken: nil, roomsRemaining: 3) }
            ))
        } else {
            maker = defaultRoomMaker
        }
        let model = AppUIModel(engine: nil, setDir: platesDir, defaults: store, maker: maker, readCatalog: {
            guard let root = UIShot.env["UI_ROOMS_DIR"] else { return discoverInstalledRooms() }
            return RoomCatalog.discover(bundled: URL(fileURLWithPath: root), user: nil, development: nil, packaged: true)
        }, roomSwitcher: ShotRoomSwitcher())
        if let path = UIShot.env["UI_ICON"], let image = NSImage(contentsOfFile: path) { NSApp.applicationIconImage = image }
        model.readOnly = true
        model.cameras = [CameraChoice(id: "a", name: "Built-in Camera", symbol: "laptopcomputer"),
                         CameraChoice(id: "b", name: "External Camera", symbol: "web.camera")]
        model.current = "a"; model.engineCamera = "a"; model.cameraAccess = .authorized
        switch UIShot.env["UI_CALL_CAM"] {
        case "needsApproval": model.callCamera = .needsApproval
        case "stale": model.callCamera = .ready; model.staleCallApps = ["Chrome", "WhatsApp"]
        case "setup": model.callCamera = .notInstalled
        case "live": model.callCamera = .ready; model.callCameraLive = true
        case "ready": model.callCamera = .ready
        default: model.callCamera = .notIncluded
        }
        if let id = UIShot.env["NOTICE"] { model.notice = Notice.named(id) }
        var stillPicture = model.room.flatMap { RoomCatalog.picture(for: $0, thumbnail: false) }
        if let n = Int(UIShot.env["UI_DEMO_ROOMS"] ?? ""), n > 0, let demo = DemoRooms.make(count: n, from: URL(fileURLWithPath: platesDir)) {
            let state = UIShot.env["UI_STATE"] ?? "hover"
            model.setForShot(rooms: demo.rooms, pictures: demo.pictures, committed: demo.rooms[min(1, n - 1)].id,
                             stripOpen: ["strip", "strip-end"].contains(state), pulling: state == "pull")
            stillPicture = demo.pictures[demo.rooms[min(1, n - 1)].id]
        } else if ["strip", "strip-end", "your-rooms", "welcome"].contains(UIShot.env["UI_STATE"] ?? "") {
            if !model.ui.stripOpen { model.togglePill() }
        }
        if UIShot.env["UI_STATE"] == "welcome" { model.cameraAccess = .notDetermined }
        if let left = Int(UIShot.env["UI_ROOMS_LEFT"] ?? "") {
            model.remoteRoomsRemaining = left
        }
        switch UIShot.env["UI_STATE"] {
        case "create", "photo": model.openComposer(.create)
        case "failed-composer" where UIShot.roomRecoveryFixture:
            model.openComposer(.create)
            model.remoteRoomsRemaining = Int(UIShot.env["UI_ROOMS_LEFT"] ?? "") ?? 3
            model.draft.prompt = "A bright studio with bookcases and a city view"
            model.draft.threePreviews = true
            if let path = UIShot.env["UI_CAMERA_FRAME"] { model.draft.photo = .file(URL(fileURLWithPath: path)) }
            let errors: [String: RoomMakerError] = ["preview": .previewRejected, "service": .serviceUnavailable,
                "connection": .networkUnavailable(""), "photo": .photoUnusable("")]
            let reason = errors[UIShot.env["UI_FAILURE"] ?? "preview"] ?? .previewRejected
            model.creationNotice = CreationNotice.failure(
                RoomRequestFailure(reason: reason, refunded: UIShot.env["UI_REFUNDED"] != "0"), remote: true)
        case "invalid":
            model.openComposer(.create)
            if let path = UIShot.env["UI_CAMERA_FRAME"] { model.draft.photo = .file(URL(fileURLWithPath: path)) }
            model.creationNotice = CreationNotice.failure(RoomMakerError.personInPhoto(""))
        case "edit":
            if var room = model.room { room.isUserOwned = true; model.openComposer(.edit(room)) }
        case "your-rooms":
            model.roomsFilter = .yours
            if model.userOwnedRooms.isEmpty {
                var allRooms = model.rooms
                var allPics = model.roomPictures
                let samples = [model.room, model.rooms.first { $0.id != model.roomID }].compactMap { $0 }
                let sampleOwned = samples.enumerated().map { idx, base in
                    RoomInfo(id: "my-room-\(idx + 1)",
                             name: idx == 0 ? "Brick Loft" : "Sunlit Studio",
                             detail: base.detail,
                             symbol: base.symbol,
                             directory: base.directory,
                             isUserOwned: true)
                }
                for (idx, owned) in sampleOwned.enumerated() {
                    if let pic = model.roomPictures[samples[idx].id] {
                        allPics[owned.id] = pic
                    }
                }
                allRooms.append(contentsOf: sampleOwned)
                model.setForShot(rooms: allRooms, pictures: allPics, committed: sampleOwned.first?.id ?? model.roomID,
                                 stripOpen: true)
            }
        case "remote-preview", "remote-confirm":
            let paths = (UIShot.env["UI_PREVIEW_IMAGES"] ?? "")
                .split(separator: ":").map(String.init).filter { !$0.isEmpty }
            let imagesData: [Data] = paths.compactMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
            let fallbackData = stillPicture?.tiffRepresentation
                .flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) } ?? Data()
            let payloads = imagesData.isEmpty
                ? Array(repeating: fallbackData, count: UIShot.roomRecoveryFixture ? 3 : 2)
                : imagesData
            let items = payloads.enumerated().map { idx, bytes in
                RemoteRoomPreviewItem(
                    previewId: "pv-\(idx + 1)",
                    variantId: nil,
                    title: "Try \(idx + 1)",
                    subtitle: nil,
                    mimeType: "image/png",
                    imageData: bytes,
                    aspectRatio: "16:9"
                )
            }
            let remaining = model.remoteRoomsRemaining ?? 3
            model.remotePreview = .init(
                sessionId: "shot-session-1",
                previews: items,
                selectedPreviewId: items.last?.previewId ?? "pv-1",
                previewsUsed: items.count,
                maxPreviews: 5,
                roomsRemaining: remaining,
                kind: UIShot.roomRecoveryFixture ? "reference" : "words",
                sourceRoomURL: nil
            )
            if UIShot.roomRecoveryFixture {
                model.remotePreviewEditPrompt = UIShot.env["UI_EDIT_TEXT"] ?? ""
                model.draft.displayName = UIShot.env["UI_ROOM_NAME"] ?? ""
            }

        case "buy-rooms":
            model.openBuyRooms()
        case "making":
            let stage = UIShot.env["UI_STAGE"].flatMap(RoomCreationStage.init(rawValue:)) ?? .lighting
            model.creationStatus = .working(editing: false, stage: stage, fraction: 0.5)
        case "countdown": model.creationStatus = .countdown(3)
        case "variants", "variants-loading":
            guard let dir = UIShot.env["UI_VARIANTS_DIR"], let manifest = VariantShot.manifest(in: URL(fileURLWithPath: dir)) else {
                fail("UI_VARIANTS_DIR needs a roomgen session folder with manifest.json", 7)
            }
            let loading = UIShot.env["UI_STATE"] == "variants-loading"
            let ready = loading ? Array(manifest.tiles.filter { $0.id != RoomVariant.originalID }.prefix(Int(UIShot.env["UI_VARIANTS_READY"] ?? "") ?? 2))
                                : manifest.tiles
            model.variantPicker = .init(tiles: ready, sessionDir: manifest.sessionDir, aspect: AppUIModel.aspect(manifest.aspect) ?? 0.8,
                                        finished: !loading)
            for tile in ready { if let path = tile.thumbPath, let image = NSImage(contentsOfFile: path) { model.variantImages[tile.id] = image } }
            if loading { model.creationStatus = .working(editing: false, stage: .checking, fraction: 0.05 + 0.9 * Double(ready.count) / 3) }
        case "ready", "result":
            let created = RoomInfo(id: "demo-result", name: "Reading Room", detail: "", symbol: "books.vertical",
                                   directory: URL(fileURLWithPath: platesDir), isUserOwned: true)
            var pictures = model.roomPictures
            pictures[created.id] = UIShot.env["UI_RESULT_IMAGE"].flatMap { NSImage(contentsOfFile: $0) }
            model.setForShot(rooms: model.rooms + [created], pictures: pictures, committed: model.roomID, stripOpen: false)
            model.creationStatus = .ready(created.id)
        case "failure":
            let errors: [String: RoomMakerError] = ["connection": .networkUnavailable(""), "photo": .photoUnusable(""),
                                                    "person": .personInPhoto(""), "wording": .policyRefused("")]
            model.creationNotice = CreationNotice.failure(errors[UIShot.env["UI_FAILURE"] ?? ""] ?? .generationFailed(""))
        default: break
        }
        if let prompt = UIShot.env["UI_PROMPT"] { model.draft.prompt = prompt }
        if UIShot.env["UI_STATE"] == "photo" { model.draft.photo = .file(URL(fileURLWithPath: "living-room.jpg")) }
        if let path = UIShot.env["UI_CAMERA_FRAME"], let frame = NSImage(contentsOfFile: path) { stillPicture = frame }
        if UIShot.env["UI_STATE"] == "resting" { model.idle = true }
        if UIShot.env["UI_OFF"] == "1" { model.on = false }
        if UIShot.env["RECORDING"] == "1" { ClipUI.shared.recording = true; ClipUI.shared.seconds = 12; model.recordClip = { } }
        if screen == "menubar" { menuBarShot(); exit(0) }

        let w: NSWindow
        if screen == "room-sheet" && UIShot.roomRecoveryFixture {
            let hc = NSHostingController(rootView: RoomSheet()
                .environment(model).environment(\.controlActiveState, .key))
            w = ShotWindow(contentViewController: hc)
            w.styleMask = [.titled, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
        } else if screen == "main" {
            let hc = NSHostingController(rootView: Viewer {
                MainShot(picture: stillPicture, silhouette: UIShot.env["UI_SILHOUETTE"] == "1")
            }.environment(model).environment(\.controlActiveState, .key))
            hc.sizingOptions = []
            w = ShotWindow(contentViewController: hc)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            let width = Double(UIShot.env["UI_WIDTH"] ?? "") ?? 880
            configureViewer(w, model: model, width: width)
            if let picker = model.variantPicker {
                // The tray, the pill and the face box in window points, so a review can measure the overlap on the picture.
                let size = CGSize(width: width, height: width * 9 / 16), layout = model.creationLayout
                let count = picker.finished ? max(1, picker.tiles.count) : VariantPickerCard.slots
                func box(_ r: CGRect) -> String { String(format: "[%.1f, %.1f, %.1f, %.1f]", r.minX, r.minY, r.width, r.height) }
                print("ui shot: frames {\"tray\": \(box(VariantPickerCard.cardFrame(layout, in: size, aspect: picker.aspect, count: count))), "
                      + "\"pill\": \(box(layout.frame(.pill, in: size))), \"face\": \(box(CreationLayout.faceZone(in: size)))}")
            }
        } else {
            w = SettingsWindow.make(model: model, shot: true, defaults: store)
        }
        // AppKit pins popovers to the visible screen. Keep their parent behind the desktop
        // and align the toolbar with the matching screen edge so the arrow stays anchored.
        if let state = UIShot.env["UI_STATE"], ["camera", "menu", "guide", "result"].contains(state),
           let visible = NSScreen.main?.visibleFrame {
            w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
            w.ignoresMouseEvents = true
            far = NSPoint(x: state == "result" ? visible.minX : visible.maxX - w.frame.width, y: visible.midY - w.frame.height / 2)
        }
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.setFrameOrigin(far)
        w.orderFrontRegardless()
        window = w
        if let path = UIShot.env["UI_TOUR"], screen == "main" {
            record(w, model: model, directory: URL(fileURLWithPath: path))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            switch UIShot.env["UI_STATE"] {
            case "camera", "menu": model.showsCamera = true
            case "guide": model.showsGuide = true
            case "calls": model.showsCallsSheet = true
            case "result": model.showsResult = true
            case "reveal": model.toggle()
            default: break
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
            w.setFrameOrigin(far)                         // a size change from the pane moves the frame; put it back off-screen
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in shootChecked(w, tries: 5) }
        }
    }

    /// Record the actual window server surfaces while exercising selection and a sheet.
    /// The input is always the empty rooms, never a device. Frame names are elapsed milliseconds.
    private func record(_ w: NSWindow, model: AppUIModel, directory: URL) {
        let start = CACurrentMediaTime() + 0.8
        let events: [(Double, () -> Void)] = [
            (0.9, { model.togglePill() }),
            (1.8, { model.stepRoom(-1) }),
            (2.3, { model.applyFocusedRoom() }),
            (3.5, { model.stepRoom(-1) }),
            (3.9, { model.applyFocusedRoom() }),
            (5.0, { model.closeStrip() }),
            (6.1, { model.stepRoom(1) }),
            (7.4, { model.openComposer(.create) }),
            (9.6, { model.dismissComposer() }),
        ]
        var next = 0
        Timer.scheduledTimer(withTimeInterval: 1 / 24, repeats: true) { [self] timer in
            let elapsed = CACurrentMediaTime() - start
            guard elapsed >= 0 else { return }
            if next < events.count, elapsed >= events[next].0 {
                events[next].1()
                next += 1
            }
            if elapsed > 10.5 {
                timer.invalidate()
                UserDefaults.standard.removePersistentDomain(forName: UIShot.suite)
                exit(0)
            }
            autoreleasepool {
                let name = String(format: "%06d.jpg", Int(elapsed * 1000))
                _ = shoot(w, frame: directory.appendingPathComponent(name))
            }
        }
    }

    /// The window server sometimes hands back a partial read (seen: 4 x 2 px). Keep a picture only at the window's full size.
    private func shootChecked(_ w: NSWindow, tries: Int) {
        if shoot(w) {
            UserDefaults.standard.removePersistentDomain(forName: UIShot.suite)
            exit(0)
        }
        if tries <= 1 { fail("no complete capture", 7) }
        w.setFrameOrigin(far)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in shootChecked(w, tries: tries - 1) }
    }

    @discardableResult private func shoot(_ w: NSWindow, frame: URL? = nil) -> Bool {
        // View.cacheDisplay draws nothing of SwiftUI's GPU layers (glass, pictures), so ask the window server for this one window.
        // A process may read its own windows without the screen recording permission. Looked up by name: the SDK hides the call.
        typealias WindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { fail("no window capture call", 3) }
        let create = unsafeBitCast(sym, to: WindowImage.self)
        let onlyThisWindow: UInt32 = 1 << 3, boundsIgnoreShadow: UInt32 = 1 << 0, bestResolution: UInt32 = 1 << 3
        let otherWindows = NSApp.windows.filter { $0 !== w && $0.isVisible && $0.frame.width > 50 }
        let layers = UIShot.roomRecoveryFixture && UIShot.env["UI_SCREEN"] == "room-sheet"
            ? otherWindows.filter { $0.frame.intersects(w.frame.insetBy(dx: -100, dy: -100)) }
            : otherWindows
        let cg: CGImage
        if !layers.isEmpty {
            guard layers.allSatisfy({ $0.frame.intersects(w.frame.insetBy(dx: -100, dy: -100)) }) else {
                print("ui shot: detached surface", w.frame, layers.map(\.frame))
                return false
            }
            // Native sheets and popovers are separate windows. Only include this process's windows.
            typealias Group = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
            var ids = (layers + [w]).map { UnsafeRawPointer(bitPattern: $0.windowNumber) }
            guard let fn = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray"),
                  let array = CFArrayCreate(nil, &ids, ids.count, nil),
                  let combined = unsafeBitCast(fn, to: Group.self)(.null, array, boundsIgnoreShadow | bestResolution)?.takeRetainedValue()
            else { fail("no group image", 4) }
            cg = combined
        } else {
            guard let image = create(.null, onlyThisWindow, UInt32(w.windowNumber), boundsIgnoreShadow | bestResolution)?.takeRetainedValue()
            else { fail("no image", 4) }
            cg = image
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        // A whole window has the window's shape and at least 1 px per point. The pixel scale may differ from backingScaleFactor
        // (a scaled display mode gave 1.8 px per point, 2026-11-24), so the scale itself is not checked.
        let ratio = (CGFloat(rep.pixelsWide) / max(CGFloat(rep.pixelsHigh), 1)) / (w.frame.width / w.frame.height)
        guard CGFloat(rep.pixelsWide) >= w.frame.width - 2, !layers.isEmpty || abs(ratio - 1) < 0.01 else { print("ui shot: partial read \(rep.pixelsWide) x \(rep.pixelsHigh) px, trying again"); return false }
        if let frame {
            guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.94]) else { return false }
            do { try data.write(to: frame) } catch { fail("cannot write frame", 6) }
            return true
        }
        guard let png = rep.representation(using: .png, properties: [:]), let path = UIShot.env["UI_SHOT"] else { fail("no png", 5) }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { fail("cannot write \(path)", 6) }
        print(String(format: "ui shot: %@ %.0f x %.0f pt, %d x %d px", UIShot.env["UI_SCREEN"] ?? "main", w.frame.width, w.frame.height, rep.pixelsWide, rep.pixelsHigh))
        return true
    }

    /// The template glyph at 2x on a light and a dark menu bar, tinted as macOS tints templates (black / white).
    private func menuBarShot() {
        let glyph = Brand.menuBarImage(), scale: CGFloat = 4, cell = NSSize(width: 44, height: 24)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(cell.width * 2 * scale), pixelsHigh: Int(cell.height * scale), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: cell.width * 2, height: cell.height)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (i, (bar, ink)) in [(NSColor(white: 0.93, alpha: 1), NSColor.black), (NSColor(white: 0.16, alpha: 1), NSColor.white)].enumerated() {
            let r = NSRect(x: CGFloat(i) * cell.width, y: 0, width: cell.width, height: cell.height)
            bar.setFill(); r.fill()
            let tinted = NSImage(size: glyph.size, flipped: false) { b in glyph.draw(in: b); ink.set(); b.fill(using: .sourceAtop); return true }
            tinted.draw(in: NSRect(x: r.midX - glyph.size.width / 2, y: r.midY - glyph.size.height / 2, width: glyph.size.width, height: glyph.size.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]), let path = UIShot.env["UI_SHOT"] else { fail("no png", 5) }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { fail("cannot write \(path)", 6) }
        print("ui shot: menubar \(rep.pixelsWide) x \(rep.pixelsHigh) px")
    }

    private func fail(_ message: String, _ code: Int32) -> Never {
        FileHandle.standardError.write(Data("ui shot: \(message)\n".utf8)); exit(code)
    }
}

/// A roomgen versions session for interface pictures. Paths in manifest.json are rebased onto the given folder, so a copied
/// session works too.
enum VariantShot {
    static func manifest(in dir: URL) -> VariantManifest? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func rebase(_ entry: [String: Any]) -> [String: Any] {
            var e = entry
            for key in ["image_path", "thumb_path"] {
                guard let path = e[key] as? String else { continue }
                let url = URL(fileURLWithPath: path)
                let inThumbs = url.deletingLastPathComponent().lastPathComponent == "thumbs"
                e[key] = (inThumbs ? dir.appendingPathComponent("thumbs") : dir).appendingPathComponent(url.lastPathComponent).path
            }
            return e
        }
        json["event"] = "done"; json["mode"] = "variants"; json["session_dir"] = dir.path
        if let original = json["original"] as? [String: Any] { json["original"] = rebase(original) }
        if let variants = json["variants"] as? [[String: Any]] { json["variants"] = variants.map(rebase) }
        guard let line = try? JSONSerialization.data(withJSONObject: json), case .variantsDone(let m)? = RoomgenEvent.parse(line) else { return nil }
        return m
    }
}

/// Made-up rooms for interface pictures: the set's own picture in a few tints, with plain names. Nothing installed on this Mac, so a
/// picture of the interface can never show a private room.
enum DemoRooms {
    static let looks: [(name: String, hue: Double, saturation: Double, brightness: Double)] = [
        ("Sample Room", 0, 1, 0), ("Warm Study", -0.25, 1.35, 0.02), ("Blue Hour", 0.9, 1.2, -0.12),
        ("Sage Corner", 0.55, 1.3, 0), ("Evening", -0.1, 0.9, -0.22), ("Linen", 0.2, 0.55, 0.06),
    ]

    static func make(count: Int, from directory: URL) -> (rooms: [RoomInfo], pictures: [String: NSImage])? {
        guard let url = RoomCatalog.beautyURL(in: directory), let base = CIImage(contentsOf: url) else { return nil }
        let context = CIContext()
        var rooms: [RoomInfo] = [], pictures: [String: NSImage] = [:]
        for i in 0..<count {
            let look = looks[i % looks.count]
            let id = "demo-\(i)"
            let tinted = base
                .applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: look.hue])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: look.saturation, kCIInputBrightnessKey: look.brightness])
            guard let cg = context.createCGImage(tinted, from: base.extent) else { return nil }
            pictures[id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            rooms.append(RoomInfo(id: id, name: i < looks.count ? look.name : "\(look.name) \(i / looks.count + 1)", detail: "",
                                  symbol: "house", directory: directory, isUserOwned: i > 1))
        }
        return (rooms, pictures)
    }
}

/// A plain grey head and shoulders, as in the approved mock: where the person would stand. Not a photo of anyone.
private struct Silhouette: View {
    var body: some View {
        GeometryReader { box in
            let w = box.size.width * 0.44, h = w * 0.75
            Canvas { ctx, size in
                let s = size.width / 200
                ctx.fill(Path(ellipseIn: CGRect(x: 66 * s, y: 18 * s, width: 68 * s, height: 68 * s)), with: .color(Color(white: 0.23)))
                var body = Path()
                body.move(to: CGPoint(x: 22 * s, y: 150 * s))
                body.addCurve(to: CGPoint(x: 100 * s, y: 92 * s), control1: CGPoint(x: 26 * s, y: 110 * s), control2: CGPoint(x: 56 * s, y: 92 * s))
                body.addCurve(to: CGPoint(x: 178 * s, y: 150 * s), control1: CGPoint(x: 144 * s, y: 92 * s), control2: CGPoint(x: 174 * s, y: 110 * s))
                body.closeSubpath()
                ctx.fill(body, with: .color(Color(white: 0.23)))
            }
            .frame(width: w, height: h)
            .position(x: box.size.width / 2, y: box.size.height - h / 2)
        }
        .allowsHitTesting(false)
    }
}

/// UI_STATE=pull: the still picture in an AVSampleBufferDisplayLayer, as the live window shows the camera, so the picture checks
/// the FocusPull sheet over the real layer type.
private struct VideoLayerPicture: NSViewRepresentable {
    let picture: NSImage

    func makeNSView(context: Context) -> NSView {
        let view = PreviewSurfaceView(frame: .zero)
        if let cg = picture.cgImage(forProposedRect: nil, context: nil, hints: nil), let sample = Self.sample(cg) {
            view.videoLayer.sampleBufferRenderer.enqueuePreview(sample)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    private static func sample(_ cg: CGImage) -> CMSampleBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, cg.width, cg.height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CIContext().render(CIImage(cgImage: cg), to: buffer)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        if let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
