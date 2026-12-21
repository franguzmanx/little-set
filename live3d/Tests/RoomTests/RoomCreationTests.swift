import CoreImage
import CoreMedia
import XCTest
@testable import LiveSplat

final class RoomCreationTests: XCTestCase {
    private var base: URL!
    private var personal: URL!
    private var bundled: URL!
    private var original: URL!
    private var cli: URL!
    private var defaults: UserDefaults!
    private let suite = "RoomCreationTests.\(UUID())"
    private let fm = FileManager.default
    private var sample: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("examples/sample-room")
    }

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
        try fm.removeItem(at: base)
    }

    /// Parses the real argument list and only publishes a completed sample room.
    private static let fakeCLI = #"""
    #!/usr/bin/python3
    import argparse, json, os, pathlib, shutil, signal, sys, time
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["new", "edit"])
    parser.add_argument("source", nargs="?")
    parser.add_argument("--prompt")
    parser.add_argument("--out", type=pathlib.Path, required=True)
    parser.add_argument("--photo", type=pathlib.Path)
    parser.add_argument("--variants", action="store_true")
    parser.add_argument("--variant")
    parser.add_argument("--variants-dir", type=pathlib.Path)
    parser.add_argument("--json-progress", action="store_true", required=True)
    a = parser.parse_args()
    root = a.out.parent
    def emit(**event):
        print(json.dumps(event), flush=True)
    def refuse(code):
        emit(event="error", code=code, message="internal diagnostic", charge_credit=False)
        sys.exit(1)
    def cancel(*args):
        (root / "terminated").touch()
        refuse("cancelled")
    signal.signal(signal.SIGTERM, cancel)
    (root / "invoked").touch()
    emit(event="progress", stage="day", fraction=0.25)
    if a.prompt == "wait":
        while True: time.sleep(0.01)
    if a.prompt in ("network_error", "gate_failed", "policy_refused", "prompt_too_long"):
        refuse(a.prompt)
    if a.photo and a.photo.name == "person.jpg": refuse("person_detected")
    if a.photo:
        assert a.photo.read_bytes()[:2] == b"\xff\xd8"
    if a.variants:
        # A photo: the versions to pick from (tools/roomgen variants.py), each a copy of the photo here.
        session = a.out / ".roomgen-variants-fixture"
        (session / "thumbs").mkdir(parents=True, exist_ok=True)
        (session / "hint.txt").write_text(a.prompt or "")
        def entry(vid):
            shutil.copyfile(a.photo, session / (vid + ".png"))
            shutil.copyfile(a.photo, session / "thumbs" / (vid + ".jpg"))
            return {"id": vid, "kind": vid, "title": vid, "subtitle": "", "image_path": str(session / (vid + ".png")),
                    "thumb_path": str(session / "thumbs" / (vid + ".jpg")), "identity_score": 1.0, "retried": False, "passed_gate": True}
        versions = [entry(v) for v in ("best_day", "makeover", "study")]
        for v in versions: emit(event="variant", **v)
        emit(event="done", mode="variants", session_dir=str(session), original=entry("original"), aspect="4:5", variants=versions,
             charge_credit=False, calls=3)
        sys.exit(0)
    if a.variant:
        hint = (a.variants_dir / "hint.txt").read_text()
        dest = a.out / "from-photo"
        shutil.copytree(root / "included" / "original", dest)
        (dest / "edit.txt").write_text(hint)
        shutil.rmtree(a.variants_dir)
        emit(event="done", room_dir=str(dest), room_id="from-photo", display_name="from-photo", charge_credit=True)
        sys.exit(0)
    if a.prompt == "configured":
        assert os.environ.get("NB3_TOKEN_FILE") == str(root / "runtime-input")
    if a.prompt == "slow":
        time.sleep(0.65)
    name = "edited" if a.action == "edit" else ("from-photo" if a.photo else "from-words")
    dest = a.out / name
    shutil.copytree(pathlib.Path(a.source) if a.source else root / "included" / "original", dest)
    (dest / "edit.txt").write_text(a.prompt or "")
    emit(event="done", room_dir=str(dest), room_id=name, display_name=name, charge_credit=True)
    """#

    /// A photo first brings the versions picker; a click on one builds the room.
    @MainActor private func pickWhenReady(_ ui: AppUIModel, _ id: String = "original") async throws {
        try await waitUntil("versions to pick") { ui.variantPicker?.finished == true }
        ui.pickVariant(id)
    }

    private func runner() -> LocalScriptRoomMaker {
        LocalScriptRoomMaker(configuration: .init(executable: cli.path, rooms_dir: personal.path))
    }

    private func catalog() -> [RoomInfo] {
        RoomCatalog.discover(bundled: bundled, user: personal, development: nil, packaged: true)
    }

    private final class FrameQueue: RoomSwitching {
        let queue = DispatchQueue(label: "fixture frames")
        private(set) var directory: URL?
        var accept = true

        func inbox(notify expectation: XCTestExpectation) -> CameraInbox {
            CameraInbox(waitForSpace: {}, consume: { _ in self.queue.async { expectation.fulfill() } })
        }

        func switchRoom(to directory: URL, swapDelay: TimeInterval, willSwap: (() -> Void)?, completion: @escaping (Bool) -> Void) {
            queue.async {
                if self.accept { self.directory = directory }
                completion(self.accept)
            }
        }
    }

    @MainActor private func model(_ maker: (any RoomMaker)? = nil, frames: FrameQueue? = nil, start: URL? = nil) -> AppUIModel {
        AppUIModel(engine: nil, setDir: (start ?? original).path, defaults: defaults, maker: maker ?? runner(),
                   ownedRoot: personal, readCatalog: catalog, roomSwitcher: frames)
    }

    @MainActor private func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                                      _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(check(), description, file: file, line: line)
    }

    @MainActor func testWordsDuringCallKeepRoomWhileFrameQueueAdvancesUntilTry() async throws {
        let frames = FrameQueue()
        let ui = model(frames: frames)
        ui.callCameraLive = true
        ui.openComposer(.create)
        ui.submitRoom(prompt: "slow")
        try await waitUntil("generator is running") { self.fm.fileExists(atPath: self.base.appendingPathComponent("invoked").path) }
        // The same bounded inbox used by AVCapture keeps accepting frames during generation.
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        let format = try CMVideoFormatDescription(imageBuffer: buffer)
        let consumed = expectation(description: "all camera frames consumed")
        consumed.expectedFulfillmentCount = 8
        let inbox = frames.inbox(notify: consumed)
        inbox.setActive(true)
        for index in 0..<8 {
            let pts = CMTime(value: Int64(index), timescale: 30)
            let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            let frame = try CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing)
            XCTAssertNil(inbox.offer(frame, at: pts.seconds))
            try await Task.sleep(for: .milliseconds(33))
        }
        await fulfillment(of: [consumed], timeout: 1)
        XCTAssertNotNil(ui.credits.pending)
        XCTAssertEqual(ui.roomID, "original")
        try await waitUntil("ready") { ui.creationStatus == .ready("from-words") }
        XCTAssertEqual(ui.roomID, "original")
        XCTAssertEqual(ui.shownRoomID, "original")
        XCTAssertNil(frames.directory)
        XCTAssertTrue(ui.rooms.contains { $0.id == "from-words" && $0.isUserOwned })
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 4)
        ui.tryCreatedRoom()
        XCTAssertFalse(ui.loadingRoom)
        XCTAssertEqual(ui.ui.committed, "original")
        XCTAssertEqual(ui.creationStatus, .ready("from-words"))
        XCTAssertNil(frames.directory)
        ui.callCameraLive = false
        ui.tryCreatedRoom()
        try await waitUntil("chosen room loaded") { ui.roomID == "from-words" && !ui.loadingRoom }
        XCTAssertEqual(frames.directory?.resolvingSymlinksInPath().path, self.personal.appendingPathComponent("from-words").resolvingSymlinksInPath().path)
    }

    @MainActor func testPhotoWithHintAndEditSaveSeparateCopies() async throws {
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "soft light", photo: .file(sample.appendingPathComponent("beauty.jpg")))
        try await pickWhenReady(ui, "makeover")
        try await waitUntil("photo room") { ui.creationStatus == .ready("from-photo") }
        let source = try XCTUnwrap(ui.rooms.first { $0.id == "from-photo" })
        let dir = try XCTUnwrap(source.directory)
        let metadata = try Data(contentsOf: dir.appendingPathComponent("set.json"))
        ui.openComposer(.edit(source))
        ui.submitRoom(prompt: "Add a sign")
        try await waitUntil("edited copy") { ui.creationStatus == .ready("edited") }
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("edit.txt"), encoding: .utf8), "soft light")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("set.json")), metadata)
        XCTAssertEqual(try String(contentsOf: personal.appendingPathComponent("edited/edit.txt"), encoding: .utf8), "Add a sign")
        XCTAssertEqual(ui.rooms.count, 3)
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 3)
    }

    @MainActor func testPersonNetworkPolicyLengthAndGenerationErrorsReturnReservation() async throws {
        let ui = model()
        let cases: [(String, URL?, RoomMakerError)] = [
            ("", base.appendingPathComponent("person.jpg"), .personInPhoto("")),
            ("network_error", nil, .networkUnavailable("")), ("gate_failed", nil, .generationFailed("")),
            ("policy_refused", nil, .policyRefused("")), ("prompt_too_long", nil, .promptTooLong(maxCharacters: 500)),
            (String(repeating: "a", count: 501), nil, .promptTooLong(maxCharacters: 500)),
            ("pornographic mural", nil, .policyRefused("")), ("   ", nil, .emptyPrompt)
        ]
        for (prompt, photo, error) in cases {
            let marker = base.appendingPathComponent("invoked")
            if fm.fileExists(atPath: marker.path) { try fm.removeItem(at: marker) }
            ui.openComposer(.create)
            ui.submitRoom(prompt: prompt, photo: photo.map(RoomPhotoInput.file))
            try await waitUntil("reservation settled") { ui.credits.pending == nil }
            XCTAssertEqual(ui.creationNotice, CreationNotice.failure(error))
            XCTAssertTrue(ui.creationNotice?.detail?.hasSuffix(L10n.t("maker.refund")) == true)
            XCTAssertFalse(error.chargesCredit)
            XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
            XCTAssertEqual(ui.rooms.count, 1)
            if prompt.count > 500 || prompt == "   " || prompt.contains("mural") { XCTAssertFalse(fm.fileExists(atPath: marker.path)) }
        }
    }

    @MainActor func testFailureNoticeOffersRetryAndEditWithTheSameWords() async throws {
        let ui = model()
        ui.openComposer(.create)
        ui.draft.prompt = "network_error"
        ui.submitRoom(prompt: ui.draft.prompt)
        try await waitUntil("network failure reported") { ui.creationNotice != nil && ui.credits.pending == nil }
        XCTAssertEqual(ui.creationNotice?.cause, .connection)
        XCTAssertEqual(ui.creationNotice?.actions, [.retry, .dismiss])
        XCTAssertNil(ui.composer)
        ui.performNoticeAction(.editDescription)
        XCTAssertEqual(ui.composer, .create)
        XCTAssertEqual(ui.draft.prompt, "network_error", "Edit description brings the words back")
        XCTAssertNil(ui.creationNotice)
        let marker = base.appendingPathComponent("invoked")
        try fm.removeItem(at: marker)
        ui.dismissComposer()
        XCTAssertEqual(ui.draft.prompt, "network_error", "closing the composer keeps the draft")
        ui.creationNotice = CreationNotice.failure(RoomMakerError.networkUnavailable(""))
        ui.performNoticeAction(.retry)
        try await waitUntil("retry ran the generator again") { self.fm.fileExists(atPath: marker.path) && ui.credits.pending == nil }
        XCTAssertEqual(ui.creationNotice?.cause, .connection)
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
        ui.performNoticeAction(.dismiss)
        XCTAssertNil(ui.creationNotice)
    }

    @MainActor func testCancelTerminatesChildAndRefundsOnlyOnce() async throws {
        let ui = model()
        ui.openComposer(.create)
        ui.submitRoom(prompt: "wait")
        try await waitUntil("child installed termination handler") { self.fm.fileExists(atPath: self.base.appendingPathComponent("invoked").path) }
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 4)
        ui.cancelRoomCreation()
        ui.cancelRoomCreation()
        XCTAssertEqual(ui.creationStatus, .idle)
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
        try await waitUntil("child received termination") { self.fm.fileExists(atPath: self.base.appendingPathComponent("terminated").path) }
        ui.openComposer(.create)
        ui.submitRoom(prompt: "A fresh room")
        try await waitUntil("new job completes after cancellation") { ui.creationStatus == .ready("from-words") }
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 4)
        XCTAssertNil(ui.creationNotice)
    }

    @MainActor func testCountdownCapturesRawJPEGAndCleansPrivateFile() async throws {
        let ui = model()
        let photo = RoomCameraPhoto(queue: DispatchQueue(label: "fixture camera"))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 32, 24, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        CIContext().render(CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 24)), to: pixel)
        ui.takeRoomPhoto = {
            photo.queue.asyncAfter(deadline: .now() + 0.1) { photo.offer(pixel) }
            return try await photo.take()
        }
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .camera)
        XCTAssertEqual(ui.creationStatus, .countdown(3))
        let temporary = try XCTUnwrap(ui.credits.pending?.tempPhoto)
        XCTAssertFalse(fm.fileExists(atPath: temporary.path))
        try await waitUntil("versions to pick") { ui.variantPicker?.finished == true }
        XCTAssertFalse(fm.fileExists(atPath: temporary.path), "the raw capture is gone once roomgen holds its cleaned copy")
        ui.pickVariant("original")
        try await waitUntil("clean camera frame passed to the photo command") { ui.creationStatus == .ready("from-photo") }
        XCTAssertFalse(fm.fileExists(atPath: temporary.path))
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 4)
    }

    @MainActor func testDroppedImageDataBecomesPrivateTemporaryJPEG() async throws {
        let ui = model()
        let bytes = try Data(contentsOf: sample.appendingPathComponent("beauty.jpg"))
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .image(bytes))
        let temp = try XCTUnwrap(ui.credits.pending?.tempPhoto)
        try await pickWhenReady(ui)
        try await waitUntil("drop delivered to photo command") { ui.creationStatus == .ready("from-photo") }
        XCTAssertFalse(fm.fileExists(atPath: temp.path))
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 4)
    }

    @MainActor func testCancellingCountdownKeepsCameraClosedAndCreditAvailable() async throws {
        let ui = model()
        ui.takeRoomPhoto = { XCTFail("Camera was read after cancellation"); return Data() }
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .camera)
        ui.cancelRoomCreation()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(ui.creationStatus, .idle)
        XCTAssertNil(ui.credits.pending)
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
        XCTAssertFalse(fm.fileExists(atPath: base.appendingPathComponent("invoked").path))
    }

    @MainActor func testFailedFallbackPreservesActivePersonalRoom() async throws {
        let own = personal.appendingPathComponent("mine", isDirectory: true)
        try fm.copyItem(at: sample, to: own)
        let frames = FrameQueue()
        frames.accept = false
        let ui = model(frames: frames, start: own)
        ui.confirmDelete(try XCTUnwrap(ui.room))
        try await waitUntil("failed switch reported") { ui.creationNotice != nil }
        XCTAssertTrue(fm.fileExists(atPath: own.path))
        XCTAssertEqual(ui.roomID, "mine")
    }

    func testReopeningRecoversReservationAndOnlyItsCapturedPhoto() throws {
        let env = ProcessInfo.processInfo.environment
        if let sharedSuite = env["ROOM_TEST_SUITE"], let path = env["ROOM_TEST_TEMP"] {
            let temp = URL(fileURLWithPath: path, isDirectory: true)
            let first = RoomCreationStore(defaults: try XCTUnwrap(UserDefaults(suiteName: sharedSuite)), temp: temp)
            let pending = try first.reserve(capture: true)
            let captured = try XCTUnwrap(pending.tempPhoto)
            try Data([1]).write(to: captured)
            try captured.lastPathComponent.write(to: temp.appendingPathComponent("capture-name"), atomically: true, encoding: .utf8)
            XCTAssertEqual(first.previewRoomCreditsRemaining, 4)
            return // This process exits with the reservation still pending.
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "RoomTests.RoomCreationTests/testReopeningRecoversReservationAndOnlyItsCapturedPhoto",
                           Bundle(for: Self.self).bundlePath]
        child.environment = env.merging(["ROOM_TEST_SUITE": suite, "ROOM_TEST_TEMP": base.path]) { _, value in value }
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        let file = try String(contentsOf: base.appendingPathComponent("capture-name"), encoding: .utf8)
        let captured = base.appendingPathComponent(file)
        XCTAssertTrue(fm.fileExists(atPath: captured.path))
        let reopened = RoomCreationStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), temp: base)
        XCTAssertFalse(fm.fileExists(atPath: captured.path))
        XCTAssertTrue(fm.fileExists(atPath: sample.appendingPathComponent("beauty.jpg").path))
        XCTAssertNil(reopened.pending)
        XCTAssertEqual(reopened.previewRoomCreditsRemaining, 5)
        for _ in 1...5 {
            let job = try reopened.reserve()
            reopened.finish(job.id, charge: true)
        }
        XCTAssertThrowsError(try reopened.reserve()) { XCTAssertEqual($0 as? RoomMakerError, .noCreditsRemaining) }
        XCTAssertEqual(RoomCreationStore(defaults: defaults, temp: base).previewRoomCreditsRemaining, 0)
    }

    private struct IncludedMaker: RoomMaker {
        let source: URL
        let destination: URL
        func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
            try FileManager.default.copyItem(at: source, to: destination)
            return .init(directory: destination, chargesCredit: false)
        }
        func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
            throw RoomMakerError.generationFailed("")
        }
        func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
            throw RoomMakerError.generationFailed("")
        }
        func generateVariants(photoURL: URL, hint: String?, onVariant: @escaping VariantHandler, progress: @escaping RoomProgressHandler) async throws -> VariantManifest {
            throw RoomMakerError.generationFailed("")
        }
        func buildVariant(id: String, sessionDir: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
            throw RoomMakerError.generationFailed("")
        }
        func discardVariants(sessionDir: String) {}
        func cancelCurrentJob() {}
    }

    @MainActor func testSuccessfulNoChargeResultReleasesCreditAndOffersRoom() async throws {
        let fake = IncludedMaker(source: sample, destination: personal.appendingPathComponent("included-preview", isDirectory: true))
        let ui = model(fake)
        ui.openComposer(.create)
        ui.submitRoom(prompt: "Skylit studio")
        try await waitUntil("free result is ready") { ui.creationStatus == .ready("included-preview") }
        XCTAssertEqual(ui.credits.previewRoomCreditsRemaining, 5)
        XCTAssertNil(ui.credits.pending)
        XCTAssertEqual(ui.shownRoomID, "original")
    }

    func testEveryStructuredErrorIsFree() {
        let errors: [RoomMakerError] = [.personInPhoto(""), .policyRefused(""), .promptTooLong(maxCharacters: 500),
                                       .emptyPrompt, .networkUnavailable(""), .cancelled, .generationFailed(""),
                                       .noCreditsRemaining, .comingSoon]
        for error in errors {
            XCTAssertFalse(error.chargesCredit)
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testFactoryConfigFileEnvironmentAndComingSoon() async throws {
        let config = base.appendingPathComponent("config.json")
        let stub = RoomMakerFactory.makeDefault(environment: [:], configURL: config)
        XCTAssertTrue(stub is ComingSoonRoomMaker)
        do { _ = try await stub.createRoom(prompt: "Oak", progress: { _ in }); XCTFail("Expected unavailable") }
        catch { XCTAssertEqual(error as? RoomMakerError, .comingSoon) }
        let json = ["executable": cli.path, "python": "/usr/bin/python3", "rooms_dir": personal.path,
                    "token_file": base.appendingPathComponent("runtime-input").path]
        try JSONEncoder().encode(json).write(to: config)
        let configured = RoomMakerFactory.makeDefault(environment: [:], configURL: config)
        let output = try await configured.createRoom(prompt: "configured", progress: { _ in })
        XCTAssertEqual(output.directory.lastPathComponent, "from-words")
        let env = RoomMakerFactory.makeDefault(environment: ["LITTLESET_ROOMGEN": cli.path, "LITTLESET_ROOMGEN_ROOMS_DIR": personal.path], configURL: config)
        XCTAssertNil((env as? LocalScriptRoomMaker)?.configuration.token_file)
    }

    @MainActor func testRenameConfirmedDeleteAndActiveFallback() async throws {
        let own = personal.appendingPathComponent("my-room", isDirectory: true)
        try fm.copyItem(at: sample, to: own)
        let frames = FrameQueue()
        let ui = model(frames: frames, start: own)
        let room = try XCTUnwrap(ui.room)
        let builtin = try XCTUnwrap(ui.rooms.first { !$0.isUserOwned })
        XCTAssertThrowsError(try RoomCatalog.delete(builtin, under: personal))
        XCTAssertThrowsError(try RoomCatalog.rename(builtin, to: "Wrong", under: personal))
        ui.renameRoom(room, to: "  My Studio  ")
        XCTAssertEqual(ui.room?.localizedName, "My Studio")
        XCTAssertEqual(RoomCatalog.metadata(in: own)?["name"] as? String, "My Studio")
        XCTAssertTrue(fm.fileExists(atPath: own.path))
        ui.confirmDelete(room)
        XCTAssertTrue(fm.fileExists(atPath: own.path), "Keep active folder until replacement loads")
        try await waitUntil("confirmed delete switches then removes") { !self.fm.fileExists(atPath: own.path) }
        XCTAssertEqual(ui.roomID, builtin.id)
        XCTAssertEqual(frames.directory?.path, builtin.directory?.path)
        XCTAssertEqual(ui.rooms.map(\.id), [builtin.id])
    }

    func testSymlinkToBundledRoomCannotBeManaged() throws {
        let link = personal.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: original)
        XCTAssertFalse(RoomCatalog.owns(link, under: personal))
        let alias = try XCTUnwrap(catalog().first { $0.id == "alias" })
        XCTAssertThrowsError(try RoomCatalog.delete(alias, under: personal))
        XCTAssertTrue(fm.fileExists(atPath: original.path))
    }

    func testStripSelectionAcrossTwelveRooms() {
        let ids = (1...12).map { "room-\($0)" }
        var ui = RoomsUIState(rooms: ids, committed: ids[0])
        ui.togglePill()
        XCTAssertEqual(ui.rooms, ids)
        XCTAssertEqual(ui.select(ids[11]), .commit(ids[11]))
        XCTAssertTrue(ui.stripOpen)
        XCTAssertNil(ui.step(1))
        XCTAssertEqual(ui.focusedRoom, ids[0])
        XCTAssertEqual(ui.committed, ids[11])
        ui.closeStrip()
        XCTAssertEqual(ui.step(1), .commit(ids[0]))
        XCTAssertEqual(ui.step(-1), .commit(ids[11]))
    }
}
