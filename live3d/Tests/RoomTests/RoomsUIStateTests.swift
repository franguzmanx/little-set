import XCTest
@testable import LiveSplat
import LittleSetAccount

/// The rooms interface of the main window (RoomsUI.swift): the capsule, the strip, previews, arrows, the `···` menu, Escape and the
/// call guard. RoomsUIState holds all of it without AppKit, so every rule is checked here.
final class RoomsUIStateTests: XCTestCase {
    private func make(_ committed: String = "b") -> RoomsUIState {
        RoomsUIState(rooms: ["a", "b", "c"], committed: committed)
    }

    // MARK: Capsule and strip

    func testRestingStateShowsOnlyTheCapsule() {
        let ui = make()
        XCTAssertFalse(ui.stripOpen)
        XCTAssertFalse(ui.menuOpen)
        XCTAssertNil(ui.previewing)
        XCTAssertEqual(ui.shown, "b")
    }

    func testCapsuleTogglesTheStrip() {
        var ui = make()
        XCTAssertNil(ui.togglePill())
        XCTAssertTrue(ui.stripOpen)
        XCTAssertNil(ui.togglePill())
        XCTAssertFalse(ui.stripOpen)
    }

    func testOpeningTheStripClosesTheMenu() {
        var ui = make()
        _ = ui.toggleMenu()
        XCTAssertTrue(ui.menuOpen)
        _ = ui.togglePill()
        XCTAssertTrue(ui.stripOpen)
        XCTAssertFalse(ui.menuOpen)
    }

    func testOpeningTheMenuClosesTheStripAndEndsThePreview() {
        var ui = make()
        _ = ui.togglePill()
        XCTAssertEqual(ui.hover("c"), .show("c"))
        XCTAssertEqual(ui.toggleMenu(), .show("b"))
        XCTAssertTrue(ui.menuOpen)
        XCTAssertFalse(ui.stripOpen)
        XCTAssertNil(ui.previewing)
    }

    func testStripIsAboutAQuarterOfTheWindowHigh() {
        XCTAssertEqual(RoomsChrome.stripHeight(for: CGSize(width: 880, height: 495)), 114)     // 23% of 495
        XCTAssertEqual(RoomsChrome.stripHeight(for: CGSize(width: 1920, height: 1080)), (1080 * 0.23).rounded())
        XCTAssertGreaterThanOrEqual(RoomsChrome.tileWidth(for: CGSize(width: 640, height: 360)), 104)
    }

    // MARK: Hover preview

    func testHoverPreviewsAndLeavingRevertsToTheKeptRoom() {
        var ui = make()
        _ = ui.togglePill()
        XCTAssertEqual(ui.hover("c"), .show("c"))
        XCTAssertEqual(ui.shown, "c")
        XCTAssertEqual(ui.committed, "b", "a preview never changes the kept room")
        XCTAssertEqual(ui.hover("a"), .show("a"))
        XCTAssertEqual(ui.endPreview(), .show("b"))
        XCTAssertEqual(ui.shown, "b")
        XCTAssertNil(ui.endPreview(), "leaving twice does nothing")
    }

    func testHoverOnTheKeptRoomGoesBackToIt() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.hover("c")
        XCTAssertEqual(ui.hover("b"), .show("b"))
        XCTAssertNil(ui.previewing)
        XCTAssertNil(ui.hover("b"), "already shown")
    }

    func testNoPreviewWithTheStripClosed() {
        var ui = make()
        XCTAssertNil(ui.hover("c"))
        XCTAssertEqual(ui.shown, "b")
    }

    func testNoPreviewWhenNotAllowed() {
        var ui = make()
        _ = ui.togglePill()
        XCTAssertNil(ui.hover("c", allowed: false), "room off or a test clip recording")
        XCTAssertNil(ui.hover("zz"), "unknown or coming-soon room")
    }

    func testClosingTheStripRevertsThePreview() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.hover("a")
        XCTAssertEqual(ui.togglePill(), .show("b"))
        XCTAssertFalse(ui.stripOpen)
        XCTAssertEqual(ui.shown, "b")
    }

    // MARK: Live call guard

    func testNoPreviewDuringACall() {
        var ui = make()
        _ = ui.togglePill()
        XCTAssertNil(ui.setCallLive(true))
        XCTAssertNil(ui.hover("c"), "a call must never see a preview")
        XCTAssertEqual(ui.shown, "b")
        XCTAssertNil(ui.endPreview())
    }

    func testACallStartingDuringAPreviewGetsTheKeptRoomAtOnce() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.hover("c")
        XCTAssertEqual(ui.setCallLive(true), .show("b"))
        XCTAssertNil(ui.previewing)
        XCTAssertEqual(ui.shown, "b")
    }

    func testPreviewWorksAgainAfterTheCall() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.setCallLive(true)
        XCTAssertNil(ui.setCallLive(false))
        XCTAssertEqual(ui.hover("c"), .show("c"))
    }

    func testNothingButTheOwnerChangesTheRoomDuringACall() {
        // During a call only explicit choices (click, arrow, key) produce a commit; no event produces one on its own.
        var ui = make()
        _ = ui.setCallLive(true)
        _ = ui.togglePill()
        XCTAssertNil(ui.hover("a"))
        XCTAssertNil(ui.endPreview())
        XCTAssertNil(ui.togglePill())
        XCTAssertNil(ui.toggleMenu())
        XCTAssertEqual(ui.escape().action, nil)
        XCTAssertNil(ui.setRooms(["a", "b", "c", "d"]))
        XCTAssertEqual(ui.committed, "b")
        XCTAssertEqual(ui.select("a"), .commit("a"), "a click is the owner's choice and still works")
    }

    // MARK: Select

    func testClickingATileKeepsItAndClosesTheStrip() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.hover("c")
        XCTAssertEqual(ui.select("c"), .commit("c"))
        XCTAssertEqual(ui.committed, "c")
        XCTAssertNil(ui.previewing)
        XCTAssertFalse(ui.stripOpen)
    }

    func testSelectingAnUnknownRoomDoesNothing() {
        var ui = make()
        _ = ui.togglePill()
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
    }

    func testArrowThatLandsOnTheKeptRoomStillEndsThePreview() {
        var ui = RoomsUIState(rooms: ["only", "x"], committed: "only")
        _ = ui.togglePill()
        _ = ui.hover("x")
        var one = RoomsUIState(rooms: ["only"], committed: "only")
        XCTAssertNil(one.step(1))
        XCTAssertEqual(ui.step(2), .show("only"), "a full turn comes back to the kept room and drops the preview")
        XCTAssertNil(ui.previewing)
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
        _ = ui.togglePill()
        XCTAssertFalse(ui.arrowsAllowed)
        _ = ui.toggleMenu()
        XCTAssertFalse(ui.arrowsAllowed)
        ui.closeMenu()
        XCTAssertTrue(ui.arrowsAllowed)
    }

    func testArrowKeyDuringAPreviewKeepsTheNextRoom() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.hover("a")
        XCTAssertEqual(ui.step(1), .commit("c"))
        XCTAssertNil(ui.previewing)
    }

    // MARK: Escape and dismiss

    func testEscapeClosesTheMenuFirstThenTheStrip() {
        var ui = make()
        _ = ui.toggleMenu()
        XCTAssertTrue(ui.menuOpen)
        var r = ui.escape()
        XCTAssertTrue(r.handled); XCTAssertFalse(ui.menuOpen)
        _ = ui.togglePill()
        _ = ui.hover("a")
        r = ui.escape()
        XCTAssertTrue(r.handled); XCTAssertEqual(r.action, .show("b")); XCTAssertFalse(ui.stripOpen)
        r = ui.escape()
        XCTAssertFalse(r.handled, "nothing open: Escape goes on to the window (full screen)")
    }

    func testClickOnThePictureClosesEverything() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.hover("c")
        XCTAssertEqual(ui.dismissAll(), .show("b"))
        XCTAssertFalse(ui.stripOpen)
        _ = ui.toggleMenu()
        XCTAssertNil(ui.dismissAll())
        XCTAssertFalse(ui.menuOpen)
    }

    // MARK: Rooms reloaded

    func testRemovedPreviewedRoomReverts() {
        var ui = make()
        _ = ui.togglePill()
        _ = ui.hover("c")
        XCTAssertEqual(ui.setRooms(["a", "b"]), .show("b"))
        XCTAssertNil(ui.previewing)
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
                    "ui.who_in_picture", "ui.zoom", "ui.live_in", "ui.live"]
        for lang in AppLanguage.supported {
            let table = try XCTUnwrap(L10n.tables[lang])
            for key in keys { XCTAssertNotNil(table[key], "\(lang.rawValue) misses \(key)") }
            for (key, value) in table { XCTAssertFalse(value.contains("\u{2014}"), "\(lang.rawValue).\(key) has a long dash") }
        }
        XCTAssertEqual(L10n.f("ui.live_in", "Zoom"), L10n.t("ui.live_in").replacingOccurrences(of: "%@", with: "Zoom"))
    }

    func testNoNewRoomControlIsOffered() throws {
        // This version makes no rooms: no string, so no tile or button, may offer it.
        for lang in AppLanguage.supported {
            let table = try XCTUnwrap(L10n.tables[lang])
            for (key, value) in table {
                let v = value.lowercased()
                XCTAssertFalse(v.contains("new room") || v.contains("nuevo fondo") || v.contains("make room"), "\(lang.rawValue).\(key)")
            }
        }
    }
}
