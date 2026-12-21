import XCTest
@testable import LiveSplat
import LittleSetAccount

final class RoomsUIStateTests: XCTestCase {
    private func make(_ committed: String = "b") -> RoomsUIState {
        RoomsUIState(rooms: ["a", "b", "c"], committed: committed)
    }

    // MARK: Capsule and strip

    func testRestingStateShowsOnlyTheCapsule() {
        let ui = make()
        XCTAssertFalse(ui.stripOpen)
        XCTAssertNil(ui.highlighted)
        XCTAssertEqual(ui.shown, "b")
    }

    func testCapsuleTogglesTheStrip() {
        var ui = make()
        ui.togglePill()
        XCTAssertTrue(ui.stripOpen)
        ui.togglePill()
        XCTAssertFalse(ui.stripOpen)
    }

    func testArrowsStayWithinFilteredGroup() {
        var ui = make("b")
        XCTAssertEqual(ui.step(1, within: ["a", "c"]), .commit("a"))
        XCTAssertEqual(ui.step(-1, within: ["a", "c"]), .commit("c"))
        XCTAssertNil(ui.step(1, within: []))
        XCTAssertEqual(ui.shown, "c")
    }

    func testKeyboardFocusDoesNotChangeThePictureUntilConfirmed() throws {
        var ui = make()
        ui.togglePill()
        XCTAssertNil(ui.step(1))
        XCTAssertEqual(ui.focusedRoom, "c")
        XCTAssertEqual(ui.shown, "b")
        let choice = try XCTUnwrap(ui.focusedRoom)
        XCTAssertEqual(ui.select(choice), .commit("c"))
        XCTAssertTrue(ui.stripOpen)
        XCTAssertNil(ui.focusedRoom)
    }

    // MARK: Hover never switches the room (L020)

    /// Regression for preview 201: the pointer over a tile changed the live room. Now hover only moves the ring.
    func testHoveringEveryTileNeverChangesTheLiveRoom() {
        var ui = make()
        ui.togglePill()
        for _ in 0..<2 {
            for id in ui.rooms + ["zz", "new"] {
                ui.hover(id)
                XCTAssertEqual(ui.committed, "b", "hover over \(id) changed the kept room")
                XCTAssertEqual(ui.shown, "b", "hover over \(id) changed the room in the picture")
                XCTAssertEqual(ui.highlighted, ui.rooms.contains(id) ? id : nil)
            }
            ui.hover(nil)
            XCTAssertNil(ui.highlighted)
            XCTAssertEqual(ui.shown, "b")
        }
    }

    func testHoverRingOnlyWithTheStripOpen() {
        var ui = make()
        ui.hover("c")
        XCTAssertNil(ui.highlighted)
        XCTAssertEqual(ui.shown, "b")
    }

    func testClosingTheStripClearsTheRing() {
        var ui = make()
        ui.togglePill()
        ui.hover("a")
        ui.togglePill()
        XCTAssertFalse(ui.stripOpen)
        XCTAssertNil(ui.highlighted)
        XCTAssertEqual(ui.shown, "b")
    }

    /// The model level: hovering every tile never asks the engine to load a room, and a click does.
    @MainActor func testHoveringEveryTileInTheWindowNeverLoadsARoom() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("examples/sample-room")
        for name in ["one", "two", "three"] {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            try fm.copyItem(at: sample, to: base.appendingPathComponent(name))
        }
        let switcher = CountingSwitcher()
        let suite = "RoomsUIStateTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppUIModel(engine: nil, setDir: base.appendingPathComponent("two").path, defaults: defaults,
                               maker: ComingSoonRoomMaker(), ownedRoot: base.appendingPathComponent("personal"),
                               readCatalog: { RoomCatalog.discover(bundled: base, user: nil, development: nil, packaged: true) },
                               roomSwitcher: switcher)
        XCTAssertEqual(model.rooms.map(\.id), ["one", "three", "two"])
        model.togglePill()
        for room in model.rooms { model.hoverTile(room.id) }
        model.hoverTile(nil)
        XCTAssertEqual(switcher.loads, [], "hover loaded a room")
        XCTAssertEqual(model.roomID, "two")
        XCTAssertEqual(model.shownRoomID, "two")
        model.selectRoom("three")
        XCTAssertEqual(switcher.loads, ["three"], "a click loads the room")
    }

    private final class CountingSwitcher: RoomSwitching {
        var loads: [String] = []
        func switchRoom(to directory: URL, swapDelay: TimeInterval, willSwap: (() -> Void)?, completion: @escaping (Bool) -> Void) {
            loads.append(directory.lastPathComponent)
        }
    }

    // MARK: Select

    func testClickingATileKeepsTheStripOpen() {
        var ui = make()
        ui.togglePill()
        ui.hover("c")
        XCTAssertEqual(ui.select("c"), .commit("c"))
        XCTAssertEqual(ui.committed, "c")
        XCTAssertNil(ui.highlighted)
        XCTAssertTrue(ui.stripOpen)
    }

    func testSelectingAnUnknownRoomDoesNothing() {
        var ui = make()
        ui.togglePill()
        XCTAssertNil(ui.select("new"), "there is no New room tile and no such action")
        XCTAssertTrue(ui.stripOpen)
        XCTAssertEqual(ui.committed, "b")
    }

    // MARK: Arrows and keys

    func testArrowsWrapAround() {
        var ui = make("c")
        XCTAssertEqual(ui.step(1), .commit("a"))
        XCTAssertEqual(ui.step(-1), .commit("c"))
        XCTAssertEqual(ui.step(-1), .commit("b"))
        XCTAssertEqual(ui.step(-1), .commit("a"))
        XCTAssertEqual(ui.step(-1), .commit("c"))
    }

    func testArrowsWithOneRoomDoNothing() {
        var ui = RoomsUIState(rooms: ["only"], committed: "only")
        XCTAssertNil(ui.step(1))
        var two = RoomsUIState(rooms: ["only", "x"], committed: "only")
        XCTAssertNil(two.step(2), "a full turn lands on the kept room: nothing to load")
    }

    func testArrowsWithNoRoomsDoNothing() {
        var ui = RoomsUIState(rooms: [], committed: "x")
        XCTAssertNil(ui.step(1))
    }

    func testArrowsFromARoomNotInTheListStartAtAnEnd() {
        var ui = RoomsUIState(rooms: ["a", "b"], committed: "gone")
        XCTAssertEqual(ui.step(1), .commit("a"))
        var back = RoomsUIState(rooms: ["a", "b"], committed: "gone")
        XCTAssertEqual(back.step(-1), .commit("b"))
    }

    func testChangingGroupClearsUnconfirmedChoice() {
        var ui = make()
        ui.togglePill()
        _ = ui.step(-1)
        ui.resetFocus()
        XCTAssertNil(ui.focusedRoom)
        XCTAssertEqual(ui.committed, "b")
    }

    func testEscapeClosesShelfAndDiscardsFocus() {
        var ui = make()
        ui.togglePill()
        _ = ui.step(1)
        XCTAssertTrue(ui.escape())
        XCTAssertFalse(ui.stripOpen)
        XCTAssertNil(ui.focusedRoom)
        XCTAssertEqual(ui.committed, "b")
        XCTAssertFalse(ui.escape())
    }

    func testRemovingFocusedTileKeepsCurrentRoom() {
        var ui = make()
        ui.togglePill()
        _ = ui.step(1)
        ui.setRooms(["a", "b"])
        XCTAssertNil(ui.focusedRoom)
        XCTAssertEqual(ui.committed, "b")
    }

    // MARK: Rooms reloaded

    func testRemovedHighlightedRoomLosesItsRing() {
        var ui = make()
        ui.togglePill()
        ui.hover("c")
        ui.setRooms(["a", "b"])
        XCTAssertNil(ui.highlighted)
        XCTAssertEqual(ui.shown, "b")
    }

    @MainActor func testLiveConfirmationFailsClosedWithoutViewer() throws {
        let suite = "RoomsUIStateTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory
        let rooms = ["studio", "loft"].map { id in
            RoomInfo(id: id, name: id, detail: "", symbol: "house", directory: root.appendingPathComponent(id))
        }
        let switcher = CountingSwitcher()
        let model = AppUIModel(engine: nil, setDir: root.appendingPathComponent("studio").path, defaults: defaults,
                               maker: ComingSoonRoomMaker(), ownedRoot: root, readCatalog: { rooms }, roomSwitcher: switcher)
        model.callCameraLive = true
        model.stepRoom(1)
        XCTAssertEqual(model.ui.committed, "studio")
        XCTAssertTrue(switcher.loads.isEmpty)
        model.toggle()
        XCTAssertTrue(model.on)
        model.callCameraLive = false
        model.toggle()
        XCTAssertFalse(model.on)
        model.callCameraLive = true
        model.toggle()
        XCTAssertFalse(model.on)
        model.pickRoom(rooms[1])
        XCTAssertFalse(model.on)
        XCTAssertTrue(switcher.loads.isEmpty)
        model.callCameraLive = false
        model.pickRoom(rooms[1])
        XCTAssertEqual(switcher.loads, ["loft"])
    }

    func testRemoteJobDoesNotUseLocalAllowance() throws {
        let suite = "RoomsUIStateTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoomCreationStore(defaults: defaults)
        for _ in 0..<store.previewRoomCreditsTotal {
            let job = try store.reserve()
            store.finish(job.id, charge: true)
        }
        XCTAssertThrowsError(try store.reserve())
        for _ in 0..<15 {
            let job = try store.reserve(remote: true)
            XCTAssertThrowsError(try store.reserve(remote: true))
            store.finish(job.id, charge: true)
        }
        XCTAssertEqual(store.previewRoomCreditsRemaining, 0)
    }

    func testExpandedWindowUsesSpaceAboveWhenNearBottom() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = CGRect(x: 20, y: 70, width: 960, height: 540)
        let expanded = ViewerLayout.expanded(frame, visible: screen)
        XCTAssertEqual(expanded.maxY, 716)
        XCTAssertEqual(expanded.minY, screen.minY)
        let video = ViewerLayout.picture(in: expanded.size, expanded: true)
        XCTAssertEqual(video, frame.size)
        let pinned = CGRect(x: 20, y: 300, width: 960, height: 540)
        XCTAssertEqual(ViewerLayout.expanded(pinned, visible: screen).maxY, pinned.maxY)
        XCTAssertEqual(ViewerLayout.expanded(screen, visible: screen), screen)
    }

    // MARK: Strings

    func testRoomsStringsInEveryLanguageWithoutLongDashes() throws {
        let keys = ["calls.useRoom", "calls.useRoomDetail", "ui.rooms", "ui.show_rooms", "ui.hide_rooms", "ui.previous_room", "ui.next_room", "ui.more",
                    "ui.who_in_picture", "ui.zoom", "ui.live_in", "ui.live", "maker.wait", "maker.cancelFree", "maker.done",
                    "maker.clear", "maker.photo", "maker.removePhoto", "maker.title.new", "maker.title.edit"]
                    + RoomCreationStage.allCases.map { "maker.stage.\($0.rawValue)" } + ["maker.stage.changing"]
        for lang in AppLanguage.supported {
            let table = try XCTUnwrap(L10n.tables[lang])
            for key in keys { XCTAssertNotNil(table[key], "\(lang.rawValue) misses \(key)") }
            for (key, value) in table { XCTAssertFalse(value.contains("\u{2014}"), "\(lang.rawValue).\(key) has a long dash") }
        }
        XCTAssertEqual(L10n.f("ui.live_in", "Zoom"), L10n.t("ui.live_in").replacingOccurrences(of: "%@", with: "Zoom"))
    }

    func testNewRoomActionIsLocalized() {
        XCTAssertEqual(L10n.t("maker.new", language: .en), "New room")
        XCTAssertEqual(L10n.t("maker.new", language: .es), "Nuevo fondo")
    }
}
