import XCTest
@testable import LiveSplat

final class FirstRunTipTests: XCTestCase {
    func testOnlyAnExplicitCameraRequestFollowedByAVisiblePreviewOffersRooms() {
        var tip = FirstRunTip(seen: false)
        XCTAssertEqual(tip.visible(cameraAvailable: true, roomsAvailable: true), .camera)
        tip.displayedPreview()
        XCTAssertEqual(tip, .camera)
        tip.requestedCamera()
        XCTAssertNil(tip.visible(cameraAvailable: true, roomsAvailable: true))
        tip.displayedPreview()
        XCTAssertEqual(tip.visible(cameraAvailable: false, roomsAvailable: true), .rooms)
        tip.displayedPreview()
        XCTAssertEqual(tip, .rooms)
    }

    func testReturningDeniedAndBusyViewersKeepTheirExistingControls() {
        let newViewer = FirstRunTip(seen: false)
        XCTAssertNil(newViewer.visible(cameraAvailable: false, roomsAvailable: true))
        var seenViewer = FirstRunTip(seen: true)
        seenViewer.requestedCamera()
        seenViewer.displayedPreview()
        XCTAssertNil(seenViewer.visible(cameraAvailable: true, roomsAvailable: true))
        var waiting = FirstRunTip(seen: false)
        waiting.requestedCamera()
        XCTAssertNil(waiting.visible(cameraAvailable: false, roomsAvailable: true))
        waiting.displayedPreview()
        XCTAssertNil(waiting.visible(cameraAvailable: false, roomsAvailable: false))
    }

    func testRoomInstructionMatchesTheOpenOrClosedShelf() {
        let closed = FirstRunTip.roomTextKey(shelfOpen: false)
        let open = FirstRunTip.roomTextKey(shelfOpen: true)
        XCTAssertEqual(L10n.tables[.en]?[closed], "Use the arrows to try another background")
        XCTAssertEqual(L10n.tables[.en]?[open], "Pick another background below")
        XCTAssertEqual(L10n.tables[.es]?[closed], "Probá otro fondo con las flechas")
        XCTAssertEqual(L10n.tables[.es]?[open], "Elegí otro fondo abajo")
    }

    func testFinishingTheTipsIgnoresLatePreviewCallbacks() {
        var tip = FirstRunTip(seen: false)
        tip.requestedCamera()
        tip = .finished
        tip.displayedPreview()
        XCTAssertNil(tip.visible(cameraAvailable: true, roomsAvailable: true))
    }
}
