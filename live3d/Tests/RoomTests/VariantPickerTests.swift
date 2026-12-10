import XCTest
import AppKit
@testable import LiveSplat
import LittleSetAccount

/// "Use a photo of your room": versions to pick from, then the build of the chosen one (roomgen `new --photo P --variants` and
/// `new --variant ID --variants-dir S`). A fake roomgen stands in for the real one; it behaves as tools/roomgen does.
final class VariantPickerTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var personal: URL!
    private var bundled: URL!
    private var original: URL!
    private var cli: URL!
    private var defaults: UserDefaults!
    private let suite = "VariantPickerTests.\(UUID())"
    private var sample: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("examples/sample-room")
    }
    private var photo: URL { sample.appendingPathComponent("beauty.jpg") }
    private var session: URL { personal.appendingPathComponent(".roomgen-variants-test-0001") }

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        personal = base.appendingPathComponent("personal", isDirectory: true)
        bundled = base.appendingPathComponent("included", isDirectory: true)
        original = bundled.appendingPathComponent("original", isDirectory: true)
        try fm.createDirectory(at: personal, withIntermediateDirectories: true)
        try fm.createDirectory(at: bundled, withIntermediateDirectories: true)
        try fm.copyItem(at: sample, to: original)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cli = base.appendingPathComponent("generator")
        try Self.fakeCLI.write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    }

    override func tearDownWithError() throws {
        defaults?.removePersistentDomain(forName: suite)
        try? fm.removeItem(at: base)
    }

    // MARK: JSON lines

    func testParseVariantEvent() throws {
        let line = Data(#"{"event":"variant","id":"best_day","kind":"best_day","title":"Best day","subtitle":"Your room, tidy and fresh","image_path":"/s/best_day.png","thumb_path":"/s/thumbs/best_day.jpg","identity_score":0.99,"retried":false,"passed_gate":true}"#.utf8)
        guard case .variant(let v)? = RoomgenEvent.parse(line) else { return XCTFail("expected a variant line") }
        XCTAssertEqual(v.id, "best_day")
        XCTAssertEqual(v.title, "Best day")
        XCTAssertEqual(v.identityScore, 0.99)
        XCTAssertEqual(v.thumbPath, "/s/thumbs/best_day.jpg")
        XCTAssertTrue(v.passedGate)
        XCTAssertTrue(v.pickable)
    }

    /// roomgen writes null paths and score for a version that failed the gate twice. It is parsed (so it is logged) and never shown.
    func testFailedGateVersionHasNoPictureAndIsNotPickable() throws {
        let line = Data(#"{"event":"variant","id":"study","kind":"study","title":"Call study","subtitle":"","image_path":null,"thumb_path":null,"identity_score":null,"retried":true,"passed_gate":false}"#.utf8)
        guard case .variant(let v)? = RoomgenEvent.parse(line) else { return XCTFail("expected a variant line") }
        XCTAssertFalse(v.passedGate)
        XCTAssertTrue(v.retried)
        XCTAssertNil(v.imagePath)
        XCTAssertNil(v.identityScore)
        XCTAssertFalse(v.pickable)
        // A version that says it passed but has no picture is not shown either.
        let noPicture = RoomVariant(id: "makeover", kind: "makeover", title: "", subtitle: "", imagePath: nil, thumbPath: nil,
                                    identityScore: 0.99, retried: false, passedGate: true)
        XCTAssertFalse(noPicture.pickable)
    }

    func testVariantsDoneTilesArePassedVersionsInOrderThenTheOriginal() throws {
        let line = Data(#"""
        {"event":"done","mode":"variants","session_dir":"/r/.roomgen-variants-1","aspect":"16:9","original":{"id":"original","kind":"original","title":"Keep it as it is","subtitle":"Your photo, as it is","image_path":"/r/.roomgen-variants-1/original.png","thumb_path":"/r/.roomgen-variants-1/thumbs/original.jpg","identity_score":1.0,"retried":false,"passed_gate":true},"variants":[{"id":"study","kind":"study","title":"Call study","subtitle":"","image_path":"/r/.roomgen-variants-1/study.png","thumb_path":"/r/.roomgen-variants-1/thumbs/study.jpg","identity_score":0.95,"retried":false,"passed_gate":true},{"id":"makeover","kind":"makeover","title":"Designer makeover","subtitle":"","image_path":null,"thumb_path":null,"identity_score":null,"retried":true,"passed_gate":false},{"id":"best_day","kind":"best_day","title":"Best day","subtitle":"","image_path":"/r/.roomgen-variants-1/best_day.png","thumb_path":"/r/.roomgen-variants-1/thumbs/best_day.jpg","identity_score":1,"retried":false,"passed_gate":true}],"charge_credit":false,"calls":4,"cost_usd":0.2534,"seconds":31.2}
        """#.utf8)
        guard case .variantsDone(let m)? = RoomgenEvent.parse(line) else { return XCTFail("expected a variants done line") }
        XCTAssertEqual(m.sessionDir, "/r/.roomgen-variants-1")
        XCTAssertEqual(m.aspect, "16:9")
        XCTAssertEqual(m.variants.count, 3)
        XCTAssertEqual(m.calls, 4)
        XCTAssertEqual(m.costUSD, 0.2534, accuracy: 1e-9)
        XCTAssertFalse(m.chargeCredit)
        XCTAssertEqual(m.tiles.map(\.id), ["best_day", "study", "original"], "failed makeover hidden, fixed order, original last")
    }

    /// "Keep it as it is" is always offered, even when every version failed the gate.
    func testOriginalTileIsAlwaysOffered() {
        let orig = RoomVariant(id: "original", kind: "original", title: "", subtitle: "", imagePath: "/o.png", thumbPath: "/o.jpg",
                               identityScore: 1, retried: false, passedGate: true)
        let failed = RoomVariant(id: "best_day", kind: "best_day", title: "", subtitle: "", imagePath: nil, thumbPath: nil,
                                 identityScore: nil, retried: true, passedGate: false)
        let m = VariantManifest(sessionDir: "/r/.roomgen-variants-1", aspect: "4:5", original: orig, variants: [failed],
                                chargeCredit: false, calls: 2, costUSD: 0.12, seconds: 20)
        XCTAssertEqual(m.tiles.map(\.id), ["original"])
    }

    func testRegularDoneIsNotAVariantsDone() {
        let line = Data(#"{"event":"done","room_dir":"/r/room","charge_credit":true,"calls":6,"seconds":58.6}"#.utf8)
        guard case .done(let path, let charge, let calls, _)? = RoomgenEvent.parse(line) else { return XCTFail("expected done") }
        XCTAssertEqual(path, "/r/room")
        XCTAssertTrue(charge)
        XCTAssertEqual(calls, 6)
    }

    func testVariantsDoneWithoutOriginalIsIgnored() {
        let line = Data(#"{"event":"done","mode":"variants","session_dir":"/r/.roomgen-variants-1","variants":[]}"#.utf8)
        XCTAssertNil(RoomgenEvent.parse(line))
    }

    func testStageMapping() {
        XCTAssertEqual(RoomCreationStage(roomgen: "validate"), .checking)
        XCTAssertEqual(RoomCreationStage(roomgen: "person_check"), .checking)
        XCTAssertNil(RoomCreationStage(roomgen: "variants"))
        XCTAssertEqual(RoomCreationStage(roomgen: "day"), .designing)
        XCTAssertEqual(RoomCreationStage(roomgen: "depth"), .lighting)
        XCTAssertEqual(RoomCreationStage(roomgen: "package"), .finishing)
    }

    // MARK: Session folder safety

    func testOnlyAVariantsSessionDirectlyInTheRoomsFolderCountsAsOne() {
        let rooms = URL(fileURLWithPath: "/tmp/rooms")
        XCTAssertTrue(LocalScriptRoomMaker.isVariantSession(rooms.appendingPathComponent(".roomgen-variants-20261209-1"), under: rooms))
        XCTAssertFalse(LocalScriptRoomMaker.isVariantSession(rooms.appendingPathComponent(".roomgen-variants-"), under: rooms))
        XCTAssertFalse(LocalScriptRoomMaker.isVariantSession(rooms.appendingPathComponent("my-room"), under: rooms))
        XCTAssertFalse(LocalScriptRoomMaker.isVariantSession(rooms, under: rooms))
        XCTAssertFalse(LocalScriptRoomMaker.isVariantSession(URL(fileURLWithPath: "/tmp/other/.roomgen-variants-1"), under: rooms))
        XCTAssertFalse(LocalScriptRoomMaker.isVariantSession(URL(fileURLWithPath: "/tmp/rooms/a/.roomgen-variants-1"), under: rooms))
        XCTAssertFalse(LocalScriptRoomMaker.isVariantSession(URL(fileURLWithPath: "/tmp/rooms/../.roomgen-variants-1"), under: rooms))
    }

    func testDiscardNeverDeletesAnythingElse() throws {
        let maker = runner()
        let room = personal.appendingPathComponent("my-room")
        let elsewhere = base.appendingPathComponent(".roomgen-variants-elsewhere")
        try fm.createDirectory(at: room, withIntermediateDirectories: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        maker.discardVariants(sessionDir: room.path)
        maker.discardVariants(sessionDir: elsewhere.path)
        maker.discardVariants(sessionDir: personal.path)
        XCTAssertTrue(fm.fileExists(atPath: room.path))
        XCTAssertTrue(fm.fileExists(atPath: elsewhere.path))
        try fm.createDirectory(at: session, withIntermediateDirectories: true)
        maker.discardVariants(sessionDir: session.path)
        XCTAssertFalse(fm.fileExists(atPath: session.path))
    }

    func testBuildRefusesAnUnknownVersionOrSession() async throws {
        let maker = runner()
        try fm.createDirectory(at: session, withIntermediateDirectories: true)
        await assertThrows { _ = try await maker.buildVariant(id: "../x", sessionDir: self.session.path, progress: { _ in }) }
        await assertThrows { _ = try await maker.buildVariant(id: "makeover", sessionDir: self.base.path, progress: { _ in }) }
        XCTAssertNil(try? String(contentsOf: base.appendingPathComponent("args.jsonl"), encoding: .utf8), "roomgen never ran")
    }

    // MARK: Commands

    func testCommandsAreTheTwoStepRoomgenCalls() async throws {
        let maker = runner()
        let seen = Collector()
        let manifest = try await maker.generateVariants(photoURL: photo, hint: "warm light", onVariant: { seen.add($0) }, progress: { _ in })
        XCTAssertEqual(Set(seen.all.map(\.id)), ["best_day", "makeover", "study"])
        XCTAssertEqual(manifest.sessionDir, session.path)
        XCTAssertEqual(manifest.tiles.map(\.id), ["best_day", "makeover", "study", "original"])
        let built = try await maker.buildVariant(id: "study", sessionDir: manifest.sessionDir, progress: { _ in })
        XCTAssertEqual(built.directory.lastPathComponent, "built-study")
        XCTAssertTrue(built.chargesCredit)
        let calls = try commands()
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0], ["new", "--photo", photo.path, "--variants", "--out", personal.path, "--prompt", "warm light", "--json-progress"])
        XCTAssertEqual(calls[1], ["new", "--variant", "study", "--variants-dir", session.path, "--out", personal.path, "--json-progress"])
    }

    func testSessionOutsideTheRoomsFolderIsRejected() async throws {
        try "outside".write(to: base.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        await assertThrows { _ = try await self.runner().generateVariants(photoURL: self.photo, hint: nil, onVariant: { _ in }, progress: { _ in }) }
    }

    // MARK: The flow in the app model

    @MainActor func testPhotoShowsVersionsAsTheyArriveThenBuildsTheClickedOne() async throws {
        try "step".write(to: base.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(photo))
        XCTAssertNil(ui.composer)
        try await waitUntil("first version shown while the rest are made") { ui.variantPicker?.tiles.map(\.id) == ["makeover"] }
        XCTAssertEqual(ui.variantPicker?.finished, false)
        XCTAssertEqual(ui.variantPicker?.sessionDir, session.path, "known from the first version, so Cancel can delete it")
        XCTAssertNotNil(ui.variantImages["makeover"])
        ui.pickVariant("makeover")                                   // not finished: a click does nothing yet
        XCTAssertNotNil(ui.variantPicker)
        try "".write(to: base.appendingPathComponent("go"), atomically: true, encoding: .utf8)
        try await waitUntil("all versions in") { ui.variantPicker?.finished == true }
        let picker = try XCTUnwrap(ui.variantPicker)
        XCTAssertEqual(picker.tiles.map(\.id), ["best_day", "makeover", "study", "original"])
        XCTAssertEqual(Set(ui.variantImages.keys), ["best_day", "makeover", "study", "original"])
        XCTAssertEqual(ui.creationStatus, .idle)
        XCTAssertNotNil(ui.credits.pending, "the one creation stays reserved while the owner chooses")
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 4)

        ui.pickVariant("nonsense")
        XCTAssertNotNil(ui.variantPicker, "only an offered version can be picked")
        ui.pickVariant("makeover")
        XCTAssertNil(ui.variantPicker)
        try await waitUntil("room ready") { ui.creationStatus == .ready("built-makeover") }
        XCTAssertEqual(try commands().last?[2], "makeover")
        XCTAssertNil(ui.credits.pending)
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 4, "previews and build are one creation")
        XCTAssertFalse(fm.fileExists(atPath: session.path))
        XCTAssertTrue(ui.rooms.contains { $0.id == "built-makeover" && $0.isUserOwned })
    }

    @MainActor func testVersionThatFailedTheGateIsNotShown() async throws {
        try "fail-study".write(to: base.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(photo))
        try await waitUntil("versions in") { ui.variantPicker?.finished == true }
        XCTAssertEqual(ui.variantPicker?.tiles.map(\.id), ["best_day", "makeover", "original"])
        XCTAssertNil(ui.variantImages["study"])
    }

    @MainActor func testPersonInPhotoShowsTheNoticeAndReturnsTheCreation() async throws {
        try "person".write(to: base.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(photo))
        try await waitUntil("notice shown") { ui.creationNotice != nil && ui.credits.pending == nil }
        XCTAssertEqual(ui.creationNotice?.cause, .person)
        XCTAssertNil(ui.variantPicker)
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
    }

    @MainActor func testCancelWhileVersionsAreMadeStopsRoomgenAndDeletesTheSession() async throws {
        try "wait".write(to: base.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(photo))
        try await waitUntil("first version shown") { ui.variantPicker?.tiles.isEmpty == false }
        XCTAssertTrue(fm.fileExists(atPath: session.path))
        ui.cancelRoomCreation()
        XCTAssertNil(ui.variantPicker)
        XCTAssertNil(ui.credits.pending)
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
        XCTAssertEqual(ui.creationStatus, .idle)
        try await waitUntil("roomgen stopped") { self.fm.fileExists(atPath: self.base.appendingPathComponent("terminated").path) }
        try await waitUntil("session deleted") { !self.fm.fileExists(atPath: self.session.path) }
        XCTAssertNil(ui.creationNotice, "a cancel is not a failure")
    }

    @MainActor func testClosingThePickerWithoutChoosingDeletesTheSession() async throws {
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(photo))
        try await waitUntil("versions in") { ui.variantPicker?.finished == true }
        XCTAssertTrue(fm.fileExists(atPath: session.path))
        ui.cancelRoomCreation()
        XCTAssertNil(ui.variantPicker)
        XCTAssertTrue(ui.variantImages.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: session.path))
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
        XCTAssertEqual(try commands().count, 1, "nothing was built")
    }

    @MainActor func testFailedBuildDeletesTheSessionAndChargesNothing() async throws {
        try "build-fail".write(to: base.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(photo))
        try await waitUntil("versions in") { ui.variantPicker?.finished == true }
        ui.pickVariant("original")
        try await waitUntil("notice shown") { ui.creationNotice != nil && ui.credits.pending == nil }
        XCTAssertFalse(fm.fileExists(atPath: session.path))
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
        XCTAssertEqual(try commands().last?[2], "original")
    }

    @MainActor func testWordsOnlyStillMakeARoomWithoutVersions() async throws {
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "a quiet library")
        try await waitUntil("room ready") { ui.creationStatus == .ready("from-words") }
        XCTAssertNil(ui.variantPicker)
        XCTAssertEqual(try commands().first?.prefix(3).map { $0 }, ["new", "--prompt", "a quiet library"])
    }

    // MARK: Picker layout (L020)

    /// Window sizes to check: the app's 16:9 window from its smallest (640 x 360) to 5K, plus taller shapes.
    private var pickerSizes: [CGSize] {
        [640.0, 880, 1280, 1920, 2560].flatMap { w in [w * 9 / 16, w * 10 / 16, w * 3 / 4].map { CGSize(width: w, height: $0) } }
    }

    /// L027: the tray opens from its own trigger, the room pill. It grows up from the pill: its bottom sits just above the pill,
    /// on the pill's centre line (the pill's right edge in the corner layout), and it never overlaps the pill.
    func testPickerTrayIsAnchoredOnTheRoomPill() {
        for size in pickerSizes {
            for layout in CreationLayout.allCases {
                let pill = layout.frame(.pill, in: size)
                for aspect in [4.0 / 5.0, 16.0 / 9.0] {
                    for count in [2, 3, VariantPickerCard.slots] {
                        let card = VariantPickerCard.cardFrame(layout, in: size, aspect: aspect, count: count)
                        let what = "\(layout) \(Int(size.width))x\(Int(size.height)) aspect \(aspect) count \(count)"
                        XCTAssertEqual(card.maxY, pill.minY - CreationLayout.pickerGap, accuracy: 0.001, "\(what): not standing on the pill")
                        XCTAssertFalse(card.intersects(pill), "\(what): over the pill")
                        if layout == .corner {
                            XCTAssertEqual(card.maxX, pill.maxX, accuracy: 0.001, "\(what): not on the pill's right edge")
                        } else {
                            XCTAssertEqual(card.midX, pill.midX, accuracy: 0.5, "\(what): not centred on the pill")
                        }
                        XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: CreationLayout.margin - 0.001, dy: 0).contains(card),
                                      "\(what): leaves the window margins")
                    }
                }
            }
        }
        // The default window: the tray stands on the bottom-centre pill.
        let size = CGSize(width: 880, height: 495)
        let pill = CreationLayout.side.frame(.pill, in: size)
        let card = VariantPickerCard.cardFrame(.side, in: size, aspect: 16.0 / 9.0)
        XCTAssertEqual(pill.midX, size.width / 2)
        XCTAssertEqual(card.midX, pill.midX, accuracy: 0.5)
        XCTAssertEqual(pill.minY - card.maxY, CreationLayout.pickerGap, accuracy: 0.001)
    }

    /// L027 / L020: the tray stays strictly below the chin line, 0 points over the face box, in every layout and window size,
    /// for tall and wide rooms; it is never bigger than its panel and the tiles stay usable.
    func testPickerTrayNeverCoversTheFace() {
        for size in pickerSizes {
            let face = CreationLayout.faceZone(in: size)
            for layout in CreationLayout.allCases {
                let panel = layout.frame(.picker, in: size)
                XCTAssertGreaterThan(panel.minY, face.maxY, "\(layout) \(size): the tray's space starts on the chin line")
                for aspect in [4.0 / 5.0, 16.0 / 9.0] {
                    let m = VariantPickerCard.metrics(panel: panel.size, aspect: aspect)
                    let card = VariantPickerCard.cardFrame(layout, in: size, aspect: aspect)
                    let what = "\(layout) \(Int(size.width))x\(Int(size.height)) aspect \(aspect)"
                    let overlap = card.intersection(face)
                    XCTAssertTrue(overlap.isNull || overlap.width * overlap.height == 0, "\(what): \(overlap) over the face")
                    XCTAssertGreaterThan(card.minY, face.maxY, "\(what): not strictly below the chin line")
                    XCTAssertTrue(panel.contains(card), "\(what): bigger than its panel")
                    XCTAssertGreaterThanOrEqual(m.size.height - 2 * VariantPickerCard.padding, VariantPickerCard.compactInfoHeight,
                                                "\(what): too short for the title and Cancel")
                    XCTAssertGreaterThanOrEqual(m.tile.height, 30, "\(what): tiles too small")
                    XCTAssertLessThanOrEqual(m.tile.height, VariantPickerCard.maxTileHeight)
                    XCTAssertLessThanOrEqual(m.tile.height, m.size.height - 2 * VariantPickerCard.padding)
                }
            }
        }
    }

    /// The tray is compact: one row of four tiles, as tall as a tile; the default and a common window give readable tiles.
    func testPickerTrayIsOneCompactRow() {
        let common = CGSize(width: 1280, height: 720)
        let wide = VariantPickerCard.metrics(panel: CreationLayout.side.frame(.picker, in: common).size, aspect: 16.0 / 9.0)
        XCTAssertEqual(wide.tile.height, VariantPickerCard.maxTileHeight, "capped: compact also in a large window")
        XCTAssertGreaterThanOrEqual(wide.tile.width, 200)
        XCTAssertFalse(wide.compact)
        let small = VariantPickerCard.metrics(panel: CreationLayout.side.frame(.picker, in: CGSize(width: 880, height: 495)).size,
                                              aspect: 16.0 / 9.0)
        XCTAssertGreaterThanOrEqual(small.tile.width, 120, "the default window still shows the rooms clearly")
        let big = VariantPickerCard.metrics(panel: CreationLayout.side.frame(.picker, in: CGSize(width: 2560, height: 1440)).size,
                                            aspect: 16.0 / 9.0)
        XCTAssertLessThanOrEqual(big.size.height, VariantPickerCard.maxTileHeight + 2 * VariantPickerCard.padding)
    }

    /// While the versions are on show the room pill stays, in every layout, so the tray always has its trigger under it.
    func testPillStaysUnderTheTray() {
        for layout in CreationLayout.allCases {
            XCTAssertTrue(layout.showsPill(stripOpen: false, composing: false, busy: true, choosing: true), "\(layout)")
            XCTAssertFalse(layout.showsPill(stripOpen: false, composing: true, busy: true, choosing: true) && layout != .side, "\(layout)")
        }
    }

    func testRoomShapeFollowsThePhoto() throws {
        func png(_ w: Int, _ h: Int) throws -> URL {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 3,
                                                     hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let url = base.appendingPathComponent("\(w)x\(h).png")
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
            return url
        }
        XCTAssertEqual(AppUIModel.roomAspect(try png(400, 500)), 4.0 / 5.0)
        XCTAssertEqual(AppUIModel.roomAspect(try png(1600, 900)), 16.0 / 9.0)
        XCTAssertEqual(AppUIModel.roomAspect(try png(1000, 1000)), 16.0 / 9.0)
        XCTAssertEqual(AppUIModel.aspect("16:9")!, 16.0 / 9.0, accuracy: 1e-9)
        XCTAssertNil(AppUIModel.aspect("tall"))
    }

    func testVersionNamesAreTranslated() {
        let v = RoomVariant(id: "study", kind: "study", title: "Call study", subtitle: "", imagePath: nil, thumbPath: nil,
                            identityScore: nil, retried: false, passedGate: false)
        XCTAssertEqual(L10n.t("maker.variant.study", language: .en), "Call study")
        XCTAssertEqual(L10n.t("maker.variant.study", language: .es), "Estudio para llamadas")
        XCTAssertFalse(v.localizedTitle.isEmpty)
        for id in RoomVariant.buildableIDs {
            for language in [AppLanguage.en, .es] {
                XCTAssertNotEqual(L10n.t("maker.variant.\(id)", language: language), "maker.variant.\(id)")
                XCTAssertNotEqual(L10n.t("maker.variant.\(id).detail", language: language), "maker.variant.\(id).detail")
            }
        }
    }

    // MARK: Helpers

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [RoomVariant] = []
        func add(_ v: RoomVariant) { lock.withLock { items.append(v) } }
        var all: [RoomVariant] { lock.withLock { items } }
    }

    private func runner() -> LocalScriptRoomMaker {
        LocalScriptRoomMaker(configuration: .init(executable: cli.path, rooms_dir: personal.path))
    }

    private func commands() throws -> [[String]] {
        let text = try String(contentsOf: base.appendingPathComponent("args.jsonl"), encoding: .utf8)
        return try text.split(separator: "\n").map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }

    private func catalog() -> [RoomInfo] {
        RoomCatalog.discover(bundled: bundled, user: personal, development: nil, packaged: true)
    }

    @MainActor private func model() -> AppUIModel {
        AppUIModel(engine: nil, setDir: original.path, defaults: defaults, maker: runner(), ownedRoot: personal, readCatalog: catalog)
    }

    @MainActor private func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                                      _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(check(), description, file: file, line: line)
    }

    private func assertThrows(file: StaticString = #filePath, line: UInt = #line, _ body: @escaping () async throws -> Void) async {
        do { try await body(); XCTFail("expected an error", file: file, line: line) } catch {}
    }

    /// Behaves as tools/roomgen does for these two commands. `mode` in the test folder picks a case: step (wait for `go` after
    /// the first version), wait (hang after the first version), fail-study, person, build-fail, outside.
    private static let fakeCLI = #"""
    #!/usr/bin/python3
    import argparse, json, pathlib, shutil, signal, sys, time
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=["new", "edit"])
    p.add_argument("source", nargs="?")
    p.add_argument("--prompt")
    p.add_argument("--out", type=pathlib.Path, required=True)
    p.add_argument("--photo", type=pathlib.Path)
    p.add_argument("--variants", action="store_true")
    p.add_argument("--variant", choices=["original", "best_day", "makeover", "study"])
    p.add_argument("--variants-dir", type=pathlib.Path)
    p.add_argument("--json-progress", action="store_true", required=True)
    a = p.parse_args()
    root = a.out.parent
    mode_file = root / "mode"
    mode = mode_file.read_text().strip() if mode_file.exists() else ""
    with open(root / "args.jsonl", "a") as f:
        f.write(json.dumps(sys.argv[1:]) + "\n")
    def emit(**e):
        print(json.dumps(e), flush=True)
    def cancel(*_):
        (root / "terminated").touch()
        emit(event="error", code="cancelled", message="cancelled")
        sys.exit(143)
    signal.signal(signal.SIGTERM, cancel)
    if a.variants:
        emit(event="progress", stage="validate", fraction=0.01)
        if mode == "person":
            emit(event="error", code="person_detected", message="Someone is in the photo.")
            sys.exit(3)
        session = (root / "elsewhere" if mode == "outside" else a.out) / ".roomgen-variants-test-0001"
        (session / "thumbs").mkdir(parents=True, exist_ok=True)
        shutil.copyfile(a.photo, session / "original.png")
        shutil.copyfile(a.photo, session / "thumbs" / "original.jpg")
        emit(event="progress", stage="variants", fraction=0.05)
        entries = []
        for vid, title in [("makeover", "Designer makeover"), ("best_day", "Best day"), ("study", "Call study")]:
            ok = not (mode == "fail-study" and vid == "study")
            e = {"id": vid, "kind": vid, "title": title, "subtitle": "", "image_path": None, "thumb_path": None,
                 "identity_score": None, "retried": not ok, "passed_gate": ok}
            if ok:
                shutil.copyfile(a.photo, session / (vid + ".png"))
                shutil.copyfile(a.photo, session / "thumbs" / (vid + ".jpg"))
                e.update(image_path=str(session / (vid + ".png")), thumb_path=str(session / "thumbs" / (vid + ".jpg")), identity_score=0.98)
            emit(event="variant", **e)
            entries.append(e)
            if mode == "wait":
                while True: time.sleep(0.01)
            if mode == "step" and vid == "makeover":
                while not (root / "go").exists(): time.sleep(0.01)
        orig = {"id": "original", "kind": "original", "title": "Keep it as it is", "subtitle": "Your photo, as it is",
                "image_path": str(session / "original.png"), "thumb_path": str(session / "thumbs" / "original.jpg"),
                "identity_score": 1.0, "retried": False, "passed_gate": True}
        emit(event="done", mode="variants", session_dir=str(session), manifest_path=str(session / "manifest.json"),
             original_path=str(session / "original.png"), original=orig, aspect="4:5", variants=entries,
             charge_credit=False, calls=3, cost_usd=0.19, seconds=26.7)
    elif a.variant:
        session = a.variants_dir
        assert (session / "original.png").exists()
        for stage, f in [("day", 0.06), ("night", 0.4), ("depth", 0.7), ("pack", 0.9)]:
            emit(event="progress", stage=stage, fraction=f)
        if mode == "build-fail":
            emit(event="error", code="generation_failed", message="The room maker could not finish.")
            sys.exit(1)
        dest = a.out / ("built-" + a.variant)
        shutil.copytree(root / "included" / "original", dest)
        shutil.rmtree(session)
        emit(event="done", room_dir=str(dest), charge_credit=True, calls=6, cost_usd=0.4, seconds=58.6)
    else:
        dest = a.out / "from-words"
        shutil.copytree(root / "included" / "original", dest)
        emit(event="done", room_dir=str(dest), charge_credit=True)
    """#
}
