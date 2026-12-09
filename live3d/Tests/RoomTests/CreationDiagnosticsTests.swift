import XCTest
@testable import LiveSplat
import LittleSetAccount

/// Room making as the owner and live.log see it: every failure cause is logged with secrets removed (L019), roomgen's real
/// --json-progress lines become calm stages, failures become actionable notices, the panels never cover the face (L020), and a
/// room in roomgen's format (set.json, custom_room.json, depth.exr) loads.
final class CreationDiagnosticsTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var rooms: URL!
    private var cli: URL!
    private var tokenFile: URL!
    private var log: LogCollector!
    private var sample: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("examples/sample-room")
    }

    final class LogCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.withLock { stored.append(line) } }
        var lines: [String] { lock.withLock { stored } }
        var text: String { lines.joined(separator: "\n") }
    }

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        rooms = base.appendingPathComponent("rooms", isDirectory: true)
        try fm.createDirectory(at: rooms, withIntermediateDirectories: true)
        tokenFile = base.appendingPathComponent("token")
        try "nb3-file-secret-7Qx9".write(to: tokenFile, atomically: true, encoding: .utf8)
        cli = base.appendingPathComponent("roomgen")
        try Self.fakeRoomgen.write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        log = LogCollector()
        let collector = log!
        RoomMakerLog.redirect { collector.add($0) }
        setenv("LS_TEST_API_KEY", "env-secret-55aa", 1)
    }

    override func tearDownWithError() throws {
        RoomMakerLog.redirect(nil)
        unsetenv("LS_TEST_API_KEY")
        try? fm.removeItem(at: base)
    }

    /// Speaks roomgen's JSON-lines contract (tools/roomgen README.md) and writes its room format.
    private static let fakeRoomgen = #"""
    #!/usr/bin/python3
    import argparse, json, os, pathlib, shutil, signal, sys, time
    p = argparse.ArgumentParser()
    p.add_argument("action"); p.add_argument("source", nargs="?")
    p.add_argument("--prompt"); p.add_argument("--photo"); p.add_argument("--out", type=pathlib.Path, required=True)
    p.add_argument("--json-progress", action="store_true", required=True)
    a = p.parse_args()
    def emit(**e): print(json.dumps(e), flush=True)
    def err(line): print(line, file=sys.stderr, flush=True)
    signal.signal(signal.SIGTERM, lambda *_: (emit(event="error", code="cancelled", message="Room creation was cancelled.", charge_credit=False), os._exit(143)))
    emit(event="progress", stage="validate", fraction=0.01, message="Checking your request")
    if a.prompt == "leak":
        err("[roomgen    0.4s] calling gateway with Authorization: Bearer abc.def-ghi_123")
        err("config token=plain-token-value-991 and api_key: 'k-77812'")
        err("file says " + open(os.environ["NB3_TOKEN_FILE"]).read())
        err("env says " + os.environ.get("LS_TEST_API_KEY", ""))
        err("key sk-ant-api03-AAAAAAAAAAAAAAAAAAAAAAAA and jwt eyJhbGciOiJI.eyJzdWIiOiIx.c2lnbmF0dXJl")
        for i in range(30): err(f"noise line {i}")
        err("[roomgen    9.1s] error internal_error: depth decode failed")
        emit(event="error", code="internal_error", message="Something went wrong while making the room. No credit was used.", charge_credit=False, calls=2, cost_usd=0.1)
        sys.exit(6)
    if a.prompt == "crash":
        err("Traceback (most recent call last):")
        err("ModuleNotFoundError: No module named 'cv2'")
        sys.exit(1)
    if a.prompt == "photo":
        emit(event="error", code="gate_failed", message="This photo could not be read. Try a JPEG or PNG photo of the room.", charge_credit=False)
        sys.exit(5)
    if a.prompt == "wait":
        while True: time.sleep(0.01)
    for stage, f in (("day", 0.05), ("extend", 0.22), ("night", 0.48), ("balls", 0.70), ("pack", 0.84), ("check", 0.93)):
        emit(event="progress", stage=stage, fraction=f, message=stage)
    dest = a.out / "rg-calm-green-den-20261209-191440"
    shutil.copytree(os.environ["FIXTURE_ROOM"], dest)
    emit(event="done", room_dir=str(dest), room_id=dest.name, display_name="Calm Green Den", charge_credit=True, calls=7, cost_usd=0.4, seconds=1.2)
    """#

    private func maker() -> LocalScriptRoomMaker {
        LocalScriptRoomMaker(configuration: .init(executable: cli.path, token_file: tokenFile.path, rooms_dir: rooms.path))
    }

    /// A room as roomgen writes it: set.json, custom_room.json, depth.exr, every plate as EXR, thumb.jpg and beauty.jpg.
    private func roomgenFixture() throws -> URL {
        let dir = base.appendingPathComponent("fixture", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in RoomCatalog.names {
            for pass in ["fg", "person"] {
                try fm.copyItem(at: sample.appendingPathComponent("\(pass)_\(name).exr"), to: dir.appendingPathComponent("\(pass)_\(name).exr"))
            }
            try fm.copyItem(at: sample.appendingPathComponent("fg_\(name).exr"), to: dir.appendingPathComponent("bg_\(name).exr"))
        }
        try fm.copyItem(at: sample.appendingPathComponent("fg_key.exr"), to: dir.appendingPathComponent("depth.exr"))
        try fm.copyItem(at: sample.appendingPathComponent("beauty.jpg"), to: dir.appendingPathComponent("beauty.jpg"))
        try fm.copyItem(at: sample.appendingPathComponent("beauty.jpg"), to: dir.appendingPathComponent("thumb.jpg"))
        try "{}".write(to: dir.appendingPathComponent("material-probes.json"), atomically: true, encoding: .utf8)
        let set: [String: Any] = ["name": "Calm Green Den", "subtitle": "Made with words", "over": [1.1905, 2.6464], "tilt": 0.0,
                                  "size": 1.0, "head": [0.5, 0.52, 0.18], "wall": 6.105, "cam_z": 1.04, "head_z": 1.2,
                                  "ambient_exposure": ["half_lux": 250, "ceiling": 2.0, "unmetered_gain": 1.2]]
        try JSONSerialization.data(withJSONObject: set).write(to: dir.appendingPathComponent("set.json"))
        let custom: [String: Any] = ["created_by": "roomgen", "version": 1, "display_name": "Calm Green Den", "source": "prompt",
                                     "prompt": "a calm green den", "room_id": "rg-calm-green-den-20261209-191440"]
        try JSONSerialization.data(withJSONObject: custom).write(to: dir.appendingPathComponent("custom_room.json"))
        setenv("FIXTURE_ROOM", dir.path, 1)
        return dir
    }

    // MARK: Secrets

    func testScrubberRemovesEverySecretShape() {
        let text = """
        curl -H "Bearer abc.def-ghi_123"
        token=plain-token-value-991 api_key: 'k-77812' "password": "hunter22"
        sk-ant-api03-AAAAAAAAAAAAAAAAAAAAAAAA ghp_ABCDEFGHIJKLMNOPQRSTUV AIzaSyA1234567890abcdefgh
        eyJhbGciOiJI.eyJzdWIiOiIx.c2lnbmF0dXJl opaque QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5
        file nb3-file-secret-7Qx9 at /home/someone/Library/x
        """
        let out = SecretScrubber.scrub(text, secrets: ["nb3-file-secret-7Qx9\n"], home: "/home/someone")
        for secret in ["abc.def-ghi_123", "plain-token-value-991", "k-77812", "hunter22", "sk-ant-api03", "ghp_ABCD", "AIzaSyA",
                       "eyJhbGciOiJI", "QUJDREVGR0hJSktMTU5PUFFSU1RV", "nb3-file-secret-7Qx9", "/home/someone"] {
            XCTAssertFalse(out.contains(secret), "\(secret) leaked: \(out)")
        }
        XCTAssertTrue(out.contains("Bearer [redacted]"))
        XCTAssertTrue(out.contains("~/Library/x"))
        XCTAssertEqual(SecretScrubber.scrub("stage day 5% at 3.1 s, exit 6"), "stage day 5% at 3.1 s, exit 6", "plain lines stay readable")
        XCTAssertEqual(SecretScrubber.secretValues(in: ["NB3_TOKEN_FILE": "/x", "OPENAI_API_KEY": "v", "PATH": "/bin"]).sorted(), ["/x", "v"])
    }

    func testStderrTailIsBoundedByLinesAndBytes() {
        let tail = StderrTail(maxLines: 20, maxBytes: 4096)
        for i in 0..<500 { tail.append(Data("line \(i) \(String(repeating: "x", count: 40))\n".utf8)) }
        XCTAssertEqual(tail.lines.count, 20)
        XCTAssertTrue(tail.lines.last!.hasPrefix("line 499"))
        XCTAssertLessThanOrEqual(tail.lines.joined().utf8.count, 4096)
    }

    // MARK: Failures reach live.log (L019)

    func testFailureLogsCodeExitStatusAndScrubbedStderrTail() async throws {
        do { _ = try await maker().createRoom(prompt: "leak", progress: { _ in }); XCTFail("expected a failure") }
        catch { XCTAssertEqual(error as? RoomMakerError, .generationFailed("")) }
        let text = log.text
        XCTAssertTrue(text.contains("room maker: start new from words (4 chars)"), text)
        XCTAssertTrue(text.contains("room maker: stage validate"), text)
        XCTAssertTrue(text.contains("code=internal_error"), text)
        XCTAssertTrue(text.contains("status=exit 6"), text)
        XCTAssertTrue(text.contains("Something went wrong while making the room"), text)
        XCTAssertTrue(text.contains("room maker: | [roomgen    9.1s] error internal_error: depth decode failed"), text)
        XCTAssertTrue(text.contains("last 20 stderr lines"), text)
        for secret in ["abc.def-ghi_123", "plain-token-value-991", "k-77812", "nb3-file-secret-7Qx9", "env-secret-55aa", "sk-ant-api03", "eyJhbGciOiJI"] {
            XCTAssertFalse(text.contains(secret), "\(secret) reached the log")
        }
        XCTAssertFalse(text.contains(NSHomeDirectory() + "/"), "the home folder is written as ~")
    }

    func testCrashWithoutAnEventLogsTheTraceback() async throws {
        do { _ = try await maker().createRoom(prompt: "crash", progress: { _ in }); XCTFail("expected a failure") }
        catch { XCTAssertEqual(error as? RoomMakerError, .generationFailed("")) }
        XCTAssertTrue(log.text.contains("code=no_result"), log.text)
        XCTAssertTrue(log.text.contains("status=exit 1"), log.text)
        XCTAssertTrue(log.text.contains("room maker: | ModuleNotFoundError: No module named 'cv2'"), log.text)
    }

    func testMissingGeneratorIsLogged() async throws {
        let missing = LocalScriptRoomMaker(configuration: .init(executable: base.appendingPathComponent("gone").path, rooms_dir: rooms.path))
        do { _ = try await missing.createRoom(prompt: "a room", progress: { _ in }); XCTFail("expected a failure") }
        catch { XCTAssertEqual(error as? RoomMakerError, .generationFailed("")) }
        XCTAssertTrue(log.text.contains("code=launch_failed"), log.text)
    }

    func testPhotoGateFailureBecomesAPhotoNotice() async throws {
        do { _ = try await maker().createRoom(prompt: "photo", progress: { _ in }); XCTFail("expected a failure") }
        catch {
            XCTAssertEqual(error as? RoomMakerError, .photoUnusable(""))
            XCTAssertEqual(CreationNotice.failure(error)?.actions, [.choosePhoto, .dismiss])
        }
        XCTAssertTrue(log.text.contains("code=gate_failed"), log.text)
        XCTAssertTrue(log.text.contains("status=exit 5"), log.text)
    }

    func testSuccessLogsStagesAndElapsedTimeAndLoadsTheRoomgenFormat() async throws {
        _ = try roomgenFixture()
        let seen = LogCollector()
        let result = try await maker().createRoom(prompt: "green den", progress: { seen.add($0.stage?.rawValue ?? "-") })
        XCTAssertEqual(result.directory.lastPathComponent, "rg-calm-green-den-20261209-191440")
        XCTAssertTrue(result.chargesCredit)
        XCTAssertEqual(Array(NSOrderedSet(array: seen.lines)) as? [String], ["checking", "designing", "lighting", "finishing"])
        let text = log.text
        for stage in ["validate", "day", "extend", "night", "balls", "pack", "check"] {
            XCTAssertTrue(text.contains("room maker: stage \(stage)"), "\(stage) missing: \(text)")
        }
        XCTAssertNotNil(text.range(of: #"room maker: done rg-calm-green-den-20261209-191440 in \d+\.\d s, 7 gateway calls"#, options: .regularExpression), text)
    }

    func testCancelStopsTheGeneratorAndIsLogged() async throws {
        let maker = maker()
        let task = Task { try await maker.createRoom(prompt: "wait", progress: { _ in }) }
        let deadline = Date().addingTimeInterval(5)
        while !log.text.contains("stage validate"), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        maker.cancelCurrentJob()
        do { _ = try await task.value; XCTFail("expected cancel") }
        catch { XCTAssertEqual(error as? RoomMakerError, .cancelled) }
        XCTAssertTrue(log.text.contains("cancel requested"), log.text)
        XCTAssertTrue(log.text.contains("may still be billed"), log.text)
    }

    // MARK: roomgen's format

    func testRoomgenFolderLoadsAsAPersonalRoomAndCanBeChosen() throws {
        let fixture = try roomgenFixture()
        let dest = rooms.appendingPathComponent("rg-calm-green-den-20261209-191440")
        try fm.copyItem(at: fixture, to: dest)
        for file in ["set.json", "custom_room.json", "depth.exr"] { XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent(file).path)) }
        let found = RoomCatalog.discover(bundled: nil, user: rooms, development: nil, packaged: true)
        let room = try XCTUnwrap(found.first { $0.id == "rg-calm-green-den-20261209-191440" })
        XCTAssertEqual(room.name, "Calm Green Den")
        XCTAssertEqual(room.detail, "Made with words")
        XCTAssertTrue(room.isUserOwned)
        XCTAssertNotNil(RoomCatalog.picture(for: room))
        let suite = "CreationDiagnosticsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        RoomCatalog.remember(room, defaults: defaults)
        XCTAssertEqual(RoomCatalog.selected(in: found, defaults: defaults)?.id, room.id)
    }

    /// A real roomgen folder, read only: LITTLESET_ROOMGEN_SAMPLE=<room folder> swift test --filter RealRoomgen
    func testRealRoomgenOutputLoadsWhenGiven() throws {
        guard let path = ProcessInfo.processInfo.environment["LITTLESET_ROOMGEN_SAMPLE"] else { throw XCTSkip("no real roomgen room given") }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        for file in ["set.json", "custom_room.json", "depth.exr"] { XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(file).path), file) }
        let room = try XCTUnwrap(RoomCatalog.room(at: dir), "RoomCatalog refused \(dir.lastPathComponent)")
        XCTAssertEqual(room.id, dir.lastPathComponent)
        XCTAssertNotNil(RoomCatalog.picture(for: room))
        let found = RoomCatalog.discover(bundled: nil, user: dir.deletingLastPathComponent(), development: nil, packaged: true)
        XCTAssertTrue(found.contains { $0.id == room.id && $0.isUserOwned })
        print("real roomgen room loads: \(room.id) named \(room.name)")
    }

    // MARK: Progress and copy

    func testRoomgenEventsParseAsTheReadmeSays() {
        XCTAssertEqual(RoomgenEvent.parse(Data(#"{"event": "progress", "stage": "night", "fraction": 0.48, "message": "Making the night light and the depth"}"#.utf8)),
                       .progress(stage: "night", fraction: 0.48, message: "Making the night light and the depth"))
        XCTAssertEqual(RoomgenEvent.parse(Data(#"{"event":"done","room_dir":"/r/rg-x","room_id":"rg-x","display_name":"X","charge_credit":true,"calls":7,"cost_usd":0.4,"seconds":151.2}"#.utf8)),
                       .done(roomDir: "/r/rg-x", chargeCredit: true, calls: 7, seconds: 151.2))
        XCTAssertEqual(RoomgenEvent.parse(Data(#"{"event":"error","code":"network_error","message":"m","charge_credit":false,"calls":0,"cost_usd":0.0}"#.utf8)),
                       .error(code: "network_error", message: "m"))
        XCTAssertEqual(RoomgenEvent.parse(Data(#"{"event":"progress","stage":"day","fraction":7}"#.utf8)), .progress(stage: "day", fraction: 1, message: nil))
        XCTAssertNil(RoomgenEvent.parse(Data("[roomgen 1.0s] a log line".utf8)))
        XCTAssertNil(RoomgenEvent.parse(Data(#"{"event":"done","room_dir":"/r"}"#.utf8)), "done without charge_credit is not trusted")
    }

    func testEveryRoomgenStageHasACalmLabel() {
        let expected: [String: RoomCreationStage] = ["validate": .checking, "day": .designing, "extend": .designing, "night": .lighting,
                                                     "glass": .lighting, "balls": .lighting, "pack": .finishing, "check": .finishing]
        for (stage, mapped) in expected { XCTAssertEqual(RoomCreationStage(roomgen: stage), mapped, stage) }
        XCTAssertNil(RoomCreationStage(roomgen: "something-new"))
        XCTAssertLessThan(RoomCreationStage.checking, .finishing)
        XCTAssertEqual(RoomCreationStage.lighting.label(editing: false), L10n.t("maker.stage.lighting"))
        XCTAssertEqual(RoomCreationStage.designing.label(editing: true), L10n.t("maker.stage.changing"))
    }

    func testWaitCopyIsHonestInEveryLanguage() throws {
        XCTAssertEqual(L10n.t("maker.wait", language: .en), "Usually 2 to 3 minutes")
        XCTAssertEqual(L10n.t("maker.wait", language: .es), "Suele tardar 2 a 3 minutos")
        XCTAssertEqual(L10n.t("maker.cancel", language: .en), "Cancel")
        XCTAssertEqual(L10n.t("maker.cancel", language: .es), "Cancelar")
        XCTAssertEqual(L10n.t("maker.cancelFree", language: .en), "Nothing is charged")
        for lang in AppLanguage.supported {
            let table = try XCTUnwrap(L10n.tables[lang])
            for (key, value) in table where key.hasPrefix("maker.") {
                XCTAssertFalse(value.lowercased().contains("about a minute") || value.contains("un minuto"), "\(key) promises a minute")
                XCTAssertFalse(value.contains("\u{2014}"), "\(key) has a long dash")
            }
        }
    }

    // MARK: Actionable notices

    func testEveryFailureSaysWhatToDoAndThatNothingWasCharged() {
        let cases: [(RoomMakerError, CreationNotice.Cause, [CreationNotice.Action])] = [
            (.networkUnavailable(""), .connection, [.retry, .dismiss]),
            (.personInPhoto(""), .person, [.choosePhoto, .dismiss]),
            (.photoUnusable(""), .photo, [.choosePhoto, .dismiss]),
            (.policyRefused(""), .wording, [.editDescription, .dismiss]),
            (.promptTooLong(maxCharacters: 500), .tooLong, [.editDescription, .dismiss]),
            (.emptyPrompt, .empty, [.editDescription, .dismiss]),
            (.generationFailed(""), .generator, [.retry, .openLog, .dismiss]),
            (.noCreditsRemaining, .noCredits, [.dismiss]),
        ]
        for (error, cause, actions) in cases {
            let notice = try! XCTUnwrap(CreationNotice.failure(error))
            XCTAssertEqual(notice.cause, cause)
            XCTAssertEqual(notice.actions, actions)
            XCTAssertTrue(notice.detail?.hasSuffix(L10n.t("maker.refund")) == true, "\(cause) must say nothing was charged")
            XCTAssertFalse(notice.title.contains("Try again"), "the title names the cause, not a bare Try again")
            for action in actions { XCTAssertFalse(CreationNotice.label(action).hasPrefix("maker."), "\(action) has no label") }
        }
        XCTAssertNil(CreationNotice.failure(RoomMakerError.cancelled), "a cancel is the owner's choice: no notice")
        XCTAssertEqual(CreationNotice.failure(URLError(.timedOut))?.cause, .generator)
        XCTAssertEqual(RoomMakerError.roomgen(code: "gate_failed", message: "The camera was tilted too far."), .photoUnusable(""))
        XCTAssertEqual(RoomMakerError.roomgen(code: "gate_failed", message: "seat card out of range"), .generationFailed(""))
        XCTAssertEqual(RoomMakerError.roomgen(code: "internal_error", message: nil), .generationFailed(""))
    }

    // MARK: Layout keeps the face clear (L020)

    func testNoPanelOfAnyLayoutCoversTheFace() {
        for width in [640.0, 880, 1280, 1920, 2560] {
            let size = CGSize(width: width, height: width * 9 / 16)
            let face = CreationLayout.faceZone(in: size)
            let window = CGRect(origin: .zero, size: size)
            for layout in CreationLayout.allCases {
                for panel in CreationLayout.Panel.allCases {
                    let r = layout.frame(panel, in: size)
                    XCTAssertFalse(r.intersects(face), "\(layout) \(panel) covers the face at \(Int(width)) pt: \(r) vs \(face)")
                    XCTAssertTrue(window.contains(r), "\(layout) \(panel) leaves the window at \(Int(width)) pt")
                    XCTAssertGreaterThan(r.width, 150, "\(layout) \(panel) too narrow at \(Int(width)) pt")
                }
                // Clear of `···` and the update pill at the top right.
                XCTAssertGreaterThanOrEqual(layout.frame(.rooms, in: size).minY, size.height * 0.70 > CreationLayout.topClearance ? CreationLayout.topClearance : 0)
            }
        }
    }

    func testComposerGivesSeveralLinesAtTheDefaultWindow() {
        let size = CGSize(width: 880, height: 495)
        for layout in CreationLayout.allCases {
            XCTAssertGreaterThanOrEqual(layout.frame(.composer, in: size).height, 130, "\(layout) composer too short for 3 lines")
        }
        for width in [640.0, 880, 1280, 1920, 2560] {
            let window = CGSize(width: width, height: width * 9 / 16)
            for layout in CreationLayout.allCases {
                let panel = layout.frame(.composer, in: window).size
                let lines = RoomComposer.lines(for: layout, panel: panel)
                XCTAssertGreaterThanOrEqual(lines, width >= 880 ? 3 : 2, "\(layout) at \(width): only \(lines) lines")
                XCTAssertLessThanOrEqual(RoomComposer.height(for: layout, panel: panel), panel.height,
                                         "\(layout) at \(width): the composer grows past its panel, toward the face")
                XCTAssertLessThanOrEqual(RoomComposer.height(for: layout, panel: panel, photo: true), panel.height,
                                         "\(layout) at \(width): with a photo the composer grows past its panel")
            }
        }
        XCTAssertEqual(CreationLayout.recommended, .side)
        XCTAssertGreaterThan(RoomListPanel.tileSize(for: .side, panel: CreationLayout.side.frame(.rooms, in: size).size).width, 180)
    }
}
