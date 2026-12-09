import XCTest
@testable import LiveSplat
import LittleSetAccount

/// The rooms interface of the main window (RoomsUI.swift): the capsule, the room list, the hover ring (never a room change), arrows,
/// the `···` menu and Escape. RoomsUIState holds all of it without AppKit, so every rule is checked here.
final class RoomsUIStateTests: XCTestCase {
    private func make(_ committed: String = "b") -> RoomsUIState {
        RoomsUIState(rooms: ["a", "b", "c"], committed: committed)
    }

    // MARK: Capsule and strip

    func testRestingStateShowsOnlyTheCapsule() {
        let ui = make()
        XCTAssertFalse(ui.stripOpen)
        XCTAssertFalse(ui.menuOpen)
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

    func testOpeningTheStripClosesTheMenu() {
        var ui = make()
        ui.toggleMenu()
        XCTAssertTrue(ui.menuOpen)
        ui.togglePill()
        XCTAssertTrue(ui.stripOpen)
        XCTAssertFalse(ui.menuOpen)
    }

    func testOpeningTheMenuClosesTheStripAndClearsTheRing() {
        var ui = make()
        ui.togglePill()
        ui.hover("c")
        ui.toggleMenu()
        XCTAssertTrue(ui.menuOpen)
        XCTAssertFalse(ui.stripOpen)
        XCTAssertNil(ui.highlighted)
        XCTAssertEqual(ui.shown, "b")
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

    func testClickingATileKeepsItAndClosesTheStrip() {
        var ui = make()
        ui.togglePill()
        ui.hover("c")
        XCTAssertEqual(ui.select("c"), .commit("c"))
        XCTAssertEqual(ui.committed, "c")
        XCTAssertNil(ui.highlighted)
        XCTAssertFalse(ui.stripOpen)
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
        XCTAssertFalse(ui.arrowsAllowed)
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

    func testArrowsHideWithTheStripOrMenuOpen() {
        var ui = make()
        XCTAssertTrue(ui.arrowsAllowed)
        ui.togglePill()
        XCTAssertFalse(ui.arrowsAllowed)
        ui.toggleMenu()
        XCTAssertFalse(ui.arrowsAllowed)
        ui.closeMenu()
        XCTAssertTrue(ui.arrowsAllowed)
    }

    // MARK: Escape and dismiss

    func testEscapeClosesTheMenuFirstThenTheStrip() {
        var ui = make()
        ui.toggleMenu()
        XCTAssertTrue(ui.escape()); XCTAssertFalse(ui.menuOpen)
        ui.togglePill()
        ui.hover("a")
        XCTAssertTrue(ui.escape()); XCTAssertFalse(ui.stripOpen); XCTAssertNil(ui.highlighted)
        XCTAssertFalse(ui.escape(), "nothing open: Escape goes on to the window (full screen)")
        XCTAssertEqual(ui.shown, "b")
    }

    func testClickOnThePictureClosesEverything() {
        var ui = make()
        ui.togglePill()
        ui.hover("c")
        ui.dismissAll()
        XCTAssertFalse(ui.stripOpen)
        ui.toggleMenu()
        ui.dismissAll()
        XCTAssertFalse(ui.menuOpen)
        XCTAssertEqual(ui.shown, "b")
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

    // MARK: Menu

    func testZoomStepsStayInsideTheRealZoomRange() {
        XCTAssertEqual(RoomsMenu.zoomSteps.first, ManualZoom.range.lowerBound)
        XCTAssertEqual(RoomsMenu.zoomSteps.last, ManualZoom.range.upperBound)
        for step in RoomsMenu.zoomSteps { XCTAssertTrue(ManualZoom.range.contains(step), "\(step)x would be a dead button") }
        XCTAssertEqual(RoomsMenu.nearestStep(1.0), 1.0)
        XCTAssertEqual(RoomsMenu.nearestStep(1.2), 1.25)
        XCTAssertEqual(RoomsMenu.nearestStep(1.45), 1.5)
        XCTAssertEqual(RoomsMenu.label(1.25), "1.25×")
        XCTAssertEqual(RoomsMenu.label(1), "1×")
    }

    // MARK: Live badge

    func testLiveBadgeNamesTheOneRunningCallApp() {
        XCTAssertEqual(LiveBadge.appName(runningBundleIDs: ["com.apple.finder", "us.zoom.xos", "com.google.Chrome"]), "Zoom")
        XCTAssertEqual(LiveBadge.appName(runningBundleIDs: ["com.microsoft.teams", "com.microsoft.teams2"]), "Teams")
    }

    func testLiveBadgeSaysOnlyLiveWhenUnsure() {
        XCTAssertNil(LiveBadge.appName(runningBundleIDs: []))
        XCTAssertNil(LiveBadge.appName(runningBundleIDs: ["com.google.Chrome", "com.apple.Safari"]), "a browser says nothing about the call")
        XCTAssertNil(LiveBadge.appName(runningBundleIDs: ["us.zoom.xos", "com.tinyspeck.slackmacgap"]), "two call apps: unknown")
    }

    // MARK: Strings

    func testRoomsStringsInEveryLanguageWithoutLongDashes() throws {
        let keys = ["ui.rooms", "ui.show_rooms", "ui.hide_rooms", "ui.previous_room", "ui.next_room", "ui.more",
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
