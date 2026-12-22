import CoreImage
import Foundation
import ImageIO
import XCTest
@testable import LiveSplat
import LittleSetAccount

/// Mocked URLProtocol for RemoteRoomMakerTests. No request leaves the process.
final class MockRoomURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data?

        var jsonBody: [String: Any]? {
            guard let body, !body.isEmpty else { return nil }
            return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        }
    }

    struct StubResponse: Sendable {
        let status: Int
        let body: Data
        let contentType: String
        var headers: [String: String] = [:]

        static func json(_ status: Int, _ object: [String: Any]) -> StubResponse {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
            return StubResponse(status: status, body: data, contentType: "application/json")
        }

        static func binary(_ status: Int, _ data: Data, contentType: String = "application/zip") -> StubResponse {
            StubResponse(status: status, body: data, contentType: contentType)
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [RecordedRequest] = []
    nonisolated(unsafe) private static var handler: (@Sendable (RecordedRequest) throws -> StubResponse)?

    static func reset(handler: @escaping @Sendable (RecordedRequest) throws -> StubResponse) {
        lock.withLock {
            recorded = []
            self.handler = handler
        }
    }

    static var requests: [RecordedRequest] {
        lock.withLock { recorded }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buf, maxLength: buf.count)
                if count <= 0 { break }
                data.append(buf, count: count)
            }
            body = data
        }
        let rec = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url ?? URL(string: "https://invalid.local")!,
            headers: request.allHTTPHeaderFields ?? [:],
            body: body
        )
        let currentHandler: (@Sendable (RecordedRequest) throws -> StubResponse)? = Self.lock.withLock {
            Self.recorded.append(rec)
            return Self.handler
        }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let reply = try currentHandler(rec)
            let response = HTTPURLResponse(
                url: rec.url,
                statusCode: reply.status,
                httpVersion: "HTTP/1.1",
                headerFields: reply.headers.merging(["Content-Type": reply.contentType, "Cache-Control": "no-store"]) { _, new in new }
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private struct StubPersonDetector: LocalPhotoPersonDetector {
    let result: Bool
    func containsPerson(in imageData: Data) throws -> Bool { result }
}

private final class ReferencePersonDetector: LocalPhotoPersonDetector, @unchecked Sendable {
    private let lock = NSLock()
    private var passes: [Data] = []
    let remainingPerson: Bool
    let boxes: [CGRect]
    let repeatsForEachPhoto: Bool

    init(remainingPerson: Bool = false, boxes: [CGRect] = [CGRect(x: 0.2, y: 0.12, width: 0.24, height: 0.42)],
         repeatsForEachPhoto: Bool = false) {
        self.remainingPerson = remainingPerson
        self.boxes = boxes
        self.repeatsForEachPhoto = repeatsForEachPhoto
    }
    var checked: [Data] { lock.withLock { passes } }
    func containsPerson(in imageData: Data) throws -> Bool { true }
    func privacyRegions(in imageData: Data) throws -> [CGRect] {
        lock.withLock {
            passes.append(imageData)
            if passes.count == 1 || remainingPerson || (repeatsForEachPhoto && passes.count % 2 == 1) {
                return boxes
            }
            return []
        }
    }
}

final class RemoteRoomMakerTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var roomsDir: URL!
    private var bundledDir: URL!
    private var sampleRoom: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("examples/sample-room")
    }
    private let apiBase = URL(string: "https://api.littleset.test")!
    private let testToken = "signed-plan-token-demo-value-12345"
    private let tinyPngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("remote-room-tests-\(UUID().uuidString)", isDirectory: true)
        roomsDir = base.appendingPathComponent("Rooms", isDirectory: true)
        bundledDir = base.appendingPathComponent("Bundled", isDirectory: true)
        try fm.createDirectory(at: roomsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: bundledDir, withIntermediateDirectories: true)
        MockRoomURLProtocol.reset { _ in
            XCTFail("Unexpected HTTP request in test")
            return .json(500, ["error": "unexpected"])
        }
    }

    override func tearDownWithError() throws {
        RoomMakerLog.redirect(nil)
        try? fm.removeItem(at: base)
    }

    private func makeSessionConfig() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockRoomURLProtocol.self]
        return cfg
    }

    private func makeMaker(
        plan: EffectivePlan = .pro(email: "buyer@example.com", confidence: .purchased),
        token: String? = nil,
        roomsRemaining: Int? = 3,
        personDetector: any LocalPhotoPersonDetector = StubPersonDetector(result: false),
        pollInterval: Duration = .milliseconds(10),
        onRoomsUpdated: (@Sendable (Int) -> Void)? = nil
    ) -> RemoteRoomMaker {
        let resolvedToken = token ?? testToken
        let state = RemoteRoomAccountState(plan: plan, signedPlanToken: resolvedToken, roomsRemaining: roomsRemaining)
        return RemoteRoomMaker(configuration: .init(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: { state },
            sessionConfiguration: makeSessionConfig(),
            personDetector: personDetector,
            pollInterval: pollInterval,
            maxPollAttempts: 40,
            onRoomsUpdated: onRoomsUpdated
        ))
    }

    private func makeInlineRoomPack(roomId: String = "oak-custom-101") throws -> [String: Any] {
        var files: [String: [String: Any]] = [:]
        let items = try fm.contentsOfDirectory(at: sampleRoom, includingPropertiesForKeys: [.isRegularFileKey])
        for item in items {
            let values = try item.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let data = try Data(contentsOf: item)
            files[item.lastPathComponent] = [
                "mimeType": "application/octet-stream",
                "base64": data.base64EncodedString(),
                "bytes": data.count,
            ]
        }
        // Include nested roomgen/ aux assets just like the real server pack.
        let tinyData = try XCTUnwrap(Data(base64Encoded: tinyPngBase64))
        files["roomgen/normals_fused.png"] = ["mimeType": "image/png", "base64": tinyPngBase64, "bytes": tinyData.count]
        files["roomgen/seg_classes.png"] = ["mimeType": "image/png", "base64": tinyPngBase64, "bytes": tinyData.count]
        return [
            "roomId": roomId,
            "displayName": "Oak Custom",
            "files": files,
            "checkRoomPassed": true,
        ]
    }

    private func makeSampleRoomZip(wrappedFolder: String = "rg-remote-room", malicious: String? = nil) throws -> Data {
        let stage = base.appendingPathComponent("zip-stage-\(UUID().uuidString)", isDirectory: true)
        let folder = stage.appendingPathComponent(wrappedFolder, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try fm.copyItem(at: sampleRoom, to: folder)
        try Data(base64Encoded: tinyPngBase64)?.write(to: folder.appending(path: "beauty.png"))
        var metadata = try XCTUnwrap(RoomCatalog.metadata(in: folder))
        metadata["name"] = "Desk"
        metadata["subtitle"] = "Daylight"
        try JSONSerialization.data(withJSONObject: metadata).write(to: folder.appending(path: "set.json"))
        if malicious == "link" {
            try fm.createSymbolicLink(atPath: folder.appending(path: "link").path, withDestinationPath: "beauty.png")
        } else if malicious != nil {
            try Data("test".utf8).write(to: folder.appending(path: "x"))
        }
        let zipURL = base.appendingPathComponent("room-\(UUID().uuidString).zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--keepParent", folder.path, zipURL.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        var zip = try Data(contentsOf: zipURL)
        if let malicious, malicious != "link" {
            let original = Data("wrapped/x".utf8)
            let replacement = Data(malicious.utf8)
            XCTAssertEqual(original.count, replacement.count)
            var replaced = 0
            while let range = zip.range(of: original) {
                zip.replaceSubrange(range, with: replacement)
                replaced += 1
            }
            XCTAssertEqual(replaced, 2)
        }
        return zip
    }

    // MARK: 1. Local guards (ZERO network calls)

    func testPersonInPhotoIsBlockedLocallyWithZeroHTTPCalls() async throws {
        let maker = makeMaker(personDetector: StubPersonDetector(result: true))
        let photo = sampleRoom.appendingPathComponent("beauty.jpg")
        do {
            _ = try await maker.createRoom(photoURL: photo, hint: "cozy lamp", progress: { _ in })
            XCTFail("Expected personInPhoto error")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .personInPhoto(""))
            XCTAssertFalse(error.chargesCredit)
        }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 0, "Person photo must be refused locally with 0 HTTP calls")
    }

    func testRealVisionPersonDetectorAllowsEmptyRoomPhotoAndRejectsCorruptData() throws {
        let detector = VisionPhotoPersonDetector()
        let emptyRoomBytes = try Data(contentsOf: sampleRoom.appendingPathComponent("beauty.jpg"))
        XCTAssertFalse(try detector.containsPerson(in: emptyRoomBytes), "Empty room photo must pass local Vision person check")
        XCTAssertThrowsError(try detector.containsPerson(in: Data("not-an-image".utf8))) { error in
            XCTAssertEqual(error as? RoomMakerError, .photoUnusable(""))
        }
    }

    func testFreeAccountIsBlockedLocallyWithZeroHTTPCallsAndClearPaywall() async throws {
        for freePlan in [EffectivePlan.anonymousFree, .free(email: "free@example.com"), .lapsed(email: "old@example.com")] {
            MockRoomURLProtocol.reset { _ in
                XCTFail("Free plan must not make HTTP calls")
                return .json(500, [:])
            }
            let maker = makeMaker(plan: freePlan, token: "free-token", roomsRemaining: 0)
            do {
                _ = try await maker.createRoom(prompt: "warm walnut study", progress: { _ in })
                XCTFail("Expected upgradeRequired for \(freePlan)")
            } catch let error as RoomMakerError {
                XCTAssertEqual(error, .upgradeRequired)
                let notice = try XCTUnwrap(CreationNotice.failure(error))
                XCTAssertEqual(notice.cause, .upgrade)
                XCTAssertEqual(notice.actions, [.upgrade, .dismiss])
                let detail = try XCTUnwrap(notice.detail)
                XCTAssertTrue(detail.contains("29.95"), detail)
                XCTAssertTrue(detail.contains("3"), detail)
                XCTAssertTrue(detail.contains("9.99"), detail)
                XCTAssertTrue(detail.contains("24.99"), detail)
                XCTAssertFalse(detail.contains("\u{2014}"), "No em-dash allowed")
                XCTAssertFalse(notice.title.contains("\u{2014}"), "No em-dash allowed")
            }
            XCTAssertEqual(MockRoomURLProtocol.requests.count, 0, "Free tier must make 0 HTTP calls")
        }
    }

    func testPaidAccountWithZeroRoomsIsBlockedLocallyWithZeroHTTPCalls() async throws {
        let maker = makeMaker(plan: .pro(email: "paid@example.com", confidence: .purchased), roomsRemaining: 0)
        do {
            _ = try await maker.createRoom(prompt: "bright studio", progress: { _ in })
            XCTFail("Expected upgradeRequired when roomsRemaining == 0")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .upgradeRequired)
        }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 0, "0 rooms must be blocked locally with 0 HTTP calls")
    }

    func testMissingSignedPlanTokenIsBlockedLocallyWithZeroHTTPCalls() async throws {
        let state = RemoteRoomAccountState(plan: .pro(email: "paid@example.com", confidence: .purchased), signedPlanToken: nil, roomsRemaining: 3)
        let maker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: { state },
            sessionConfiguration: makeSessionConfig(),
            personDetector: StubPersonDetector(result: false),
            pollInterval: .milliseconds(10)
        ))
        do {
            _ = try await maker.createRoom(prompt: "bright studio", progress: { _ in })
            XCTFail("Expected signInRequired when token is missing")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .signInRequired)
        }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 0)
    }

    // MARK: 2. Two-stage server contract: balance, preview, re-roll, still-edit, build, inline roomPack unpack

    func testFetchBalanceReportsRoomsRemainingAndPacks() async throws {
        let token = testToken
        MockRoomURLProtocol.reset { req in
            XCTAssertEqual(req.method, "GET")
            XCTAssertEqual(req.url.path, "/api/rooms/balance")
            XCTAssertEqual(req.headers["Authorization"], "Bearer \(token)")
            return .json(200, [
                "roomsRemaining": 3,
                "roomsReserved": 0,
                "totalPurchased": 3,
                "totalSpent": 0,
                "packs": [
                    ["id": "pack_5", "label": "5 more rooms", "rooms": 5, "priceUsd": 9.99],
                    ["id": "pack_15", "label": "15 more rooms", "rooms": 15, "priceUsd": 24.99],
                ],
            ])
        }
        let maker = makeMaker(roomsRemaining: nil)
        let balance = try await maker.fetchBalance()
        XCTAssertEqual(balance.roomsRemaining, 3)
        XCTAssertEqual(balance.roomsReserved, 0)
        XCTAssertEqual(balance.totalPurchased, 3)
        XCTAssertEqual(balance.packs.count, 2)
        XCTAssertEqual(balance.packs[0].label, "5 more rooms")
        XCTAssertEqual(balance.packs[1].label, "15 more rooms")
        XCTAssertEqual(maker.lastKnownRoomsRemaining, 3)
    }

    func testTwoStagePreviewRerollEditAndInlinePackBuild() async throws {
        let packData = try JSONSerialization.data(withJSONObject: try makeInlineRoomPack(roomId: "oak-custom-101"))
        let png = tinyPngBase64
        let previewLock = NSLock()
        nonisolated(unsafe) var previewCount = 0
        nonisolated(unsafe) var pollCount = 0

        MockRoomURLProtocol.reset { req in
            if req.method == "POST" && ["/api/rooms/preview", "/api/rooms/generate"].contains(req.url.path) {
                let body = req.jsonBody ?? [:]
                let n = previewLock.withLock { () -> Int in previewCount += 1; return previewCount }
                if n > 2 && body["sessionId"] != nil && body["editPrompt"] == nil {
                    return .json(409, [
                        "error": "preview_cap_reached",
                        "previewsUsed": 2,
                        "maxPreviews": 2,
                    ])
                }
                let pid = "pv-\(n)"
                return .json(200, [
                    "sessionId": "rs-two-stage-1",
                    "kind": body["kind"] as? String ?? "words",
                    "previewsUsed": n,
                    "maxPreviews": 2,
                    "roomsRemaining": 2,
                    "previewId": pid,
                    "previewImageBase64": png,
                    "previewMimeType": "image/png",
                    "previews": [[
                        "previewId": pid,
                        "mimeType": "image/png",
                        "imageBase64": png,
                        "aspectRatio": "16:9",
                    ]],
                ])
            }
            if req.method == "POST" && req.url.path == "/api/rooms/build" {
                let body = req.jsonBody ?? [:]
                XCTAssertEqual(body["sessionId"] as? String, "rs-two-stage-1")
                XCTAssertEqual(body["previewId"] as? String, "pv-2")
                return .json(202, [
                    "jobId": "job-inline-1",
                    "sessionId": "rs-two-stage-1",
                    "previewId": "pv-2",
                    "status": "queued",
                    "stage": "queued",
                    "progress": 0.05,
                    "roomsRemaining": 2,
                ])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-inline-1" {
                let p = previewLock.withLock { () -> Int in pollCount += 1; return pollCount }
                if p == 1 {
                    return .json(200, ["jobId": "job-inline-1", "status": "running", "stage": "extend", "progress": 0.35])
                }
                if p == 2 {
                    return .json(200, ["jobId": "job-inline-1", "status": "running", "stage": "depth_normals", "progress": 0.75])
                }
                let packObj = (try? JSONSerialization.jsonObject(with: packData)) as? [String: Any] ?? [:]
                return .json(200, [
                    "jobId": "job-inline-1",
                    "status": "completed",
                    "stage": "completed",
                    "progress": 1.0,
                    "roomCharged": true,
                    "refunded": false,
                    "roomsRemaining": 2,
                    "roomPack": packObj,
                ])
            }
            return .json(404, ["error": "not_found"])
        }

        let stageLock = NSLock()
        nonisolated(unsafe) var stages: [RoomCreationStage] = []
        nonisolated(unsafe) var updatedRooms: Int?
        let maker = makeMaker(onRoomsUpdated: { c in stageLock.withLock { updatedRooms = c } })

        // 1. Preview
        let s1 = try await maker.createPreview(prompt: "warm oak studio with plants")
        XCTAssertEqual(s1.sessionId, "rs-two-stage-1")
        XCTAssertEqual(s1.previewsUsed, 1)
        XCTAssertEqual(s1.roomsRemaining, 2)
        XCTAssertEqual(s1.latestPreview.previewId, "pv-1")

        // 2. Typed still-edit on preview
        let s2 = try await maker.editPreview(sessionId: s1.sessionId, basePreviewId: "pv-1", editPrompt: "warmer desk lamp")
        XCTAssertEqual(s2.previewsUsed, 2)
        XCTAssertEqual(s2.latestPreview.previewId, "pv-2")

        // 3. Re-roll past cap returns previewLimitReached
        do {
            _ = try await maker.rerollPreview(sessionId: s1.sessionId)
            XCTFail("Expected previewLimitReached")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .previewLimitReached(used: 2, max: 2))
            let notice = try XCTUnwrap(CreationNotice.failure(error))
            XCTAssertEqual(notice.cause, .previewLimit)
            XCTAssertFalse(notice.title.contains("\u{2014}"))
            XCTAssertFalse((notice.detail ?? "").contains("\u{2014}"))
        }

        // 4. Build confirmed preview and unpack inline roomPack (including roomgen/ subdirectory)
        let built = try await maker.buildRoom(sessionId: s1.sessionId, previewId: "pv-2") { update in
            if let st = update.stage { stageLock.withLock { stages.append(st) } }
        }
        XCTAssertTrue(built.chargesCredit)
        XCTAssertEqual(built.directory.lastPathComponent, "oak-custom-101")
        XCTAssertTrue(RoomCatalog.owns(built.directory, under: roomsDir))
        XCTAssertNotNil(RoomCatalog.room(at: built.directory))
        XCTAssertTrue(fm.fileExists(atPath: built.directory.appendingPathComponent("roomgen/normals_fused.png").path))
        XCTAssertTrue(fm.fileExists(atPath: built.directory.appendingPathComponent("roomgen/seg_classes.png").path))
        XCTAssertEqual(stageLock.withLock { updatedRooms }, 2)
        XCTAssertEqual(maker.lastKnownRoomsRemaining, 2)

        let seenStages = stageLock.withLock { stages }
        XCTAssertTrue(seenStages.contains(.checking))
        XCTAssertTrue(seenStages.contains(.designing))
        XCTAssertTrue(seenStages.contains(.lighting))
        XCTAssertTrue(seenStages.contains(.finishing))
    }

    func testPhotoAndEditModesSendTwoStagePreviewAndBuildPayloads() async throws {
        let zipData = try makeSampleRoomZip(wrappedFolder: "photo-room")
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            if req.url.path == "/api/rooms" { return .json(200, ["roomIds": ["mode-room"]]) }
            if req.method == "POST" && ["/api/rooms/refine", "/api/rooms/generate"].contains(req.url.path) {
                let body = req.jsonBody ?? [:]
                return .json(200, [
                    "sessionId": "rs-mode-1",
                    "kind": body["kind"] as? String ?? "photo",
                    "previewsUsed": 1,
                    "maxPreviews": 3,
                    "roomsRemaining": 1,
                    "previewId": "pv-mode-1",
                    "previewImageBase64": png,
                    "previewMimeType": "image/png",
                ])
            }
            if req.method == "POST" && req.url.path == "/api/rooms/build" {
                return .json(202, ["jobId": "job-mode", "status": "queued", "roomsRemaining": 1])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-mode" {
                return .json(200, [
                    "jobId": "job-mode",
                    "status": "completed",
                    "roomId": MockRoomURLProtocol.requests.contains { $0.url.path == "/api/rooms/refine" } ? "refined-room" : "mode-room",
                    "bundleUrl": "https://api.littleset.test/bundles/job-mode.zip?expires=123&sig=fixture",
                    "roomCharged": true,
                    "roomsRemaining": 1,
                ])
            }
            if req.method == "GET" && req.url.absoluteString == "https://api.littleset.test/bundles/job-mode.zip?expires=123&sig=fixture" {
                return .binary(200, zipData)
            }
            return .json(404, [:])
        }

        let maker = makeMaker(personDetector: StubPersonDetector(result: false))
        let photoURL = sampleRoom.appendingPathComponent("beauty.jpg")
        let created = try await maker.createRoom(photoURL: photoURL, hint: "warmer lamp", progress: { _ in })
        XCTAssertNotNil(RoomCatalog.room(at: created.directory))

        let photoPrev = try XCTUnwrap(MockRoomURLProtocol.requests.first { $0.url.path == "/api/rooms/generate" })
        let photoJSON = try XCTUnwrap(photoPrev.jsonBody)
        XCTAssertEqual(photoJSON["kind"] as? String, "photo")
        XCTAssertEqual(photoJSON["prompt"] as? String, "warmer lamp")
        let b64 = try XCTUnwrap(photoJSON["photoBase64"] as? String)
        XCTAssertFalse(b64.isEmpty)
        XCTAssertNotNil(Data(base64Encoded: b64))

        let dlReq = try XCTUnwrap(MockRoomURLProtocol.requests.first { $0.url.absoluteString == "https://api.littleset.test/bundles/job-mode.zip?expires=123&sig=fixture" })
        XCTAssertEqual(dlReq.headers["Authorization"], "Bearer \(testToken)")

        let edited = try await maker.editRoom(sourceRoomURL: created.directory, prompt: "add a plant", progress: { _ in })
        XCTAssertNotNil(RoomCatalog.room(at: edited.directory))
        XCTAssertNotEqual(edited.directory.lastPathComponent, created.directory.lastPathComponent, "Edit saves a separate copy")

        let editPrev = try XCTUnwrap(MockRoomURLProtocol.requests.last { $0.url.path == "/api/rooms/refine" })
        let editJSON = try XCTUnwrap(editPrev.jsonBody)
        XCTAssertNotNil(RoomCatalog.room(at: created.directory))
        XCTAssertNil(editJSON["sourceDayBase64"])
        XCTAssertEqual(editJSON["kind"] as? String, "edit")
        XCTAssertEqual(editJSON["prompt"] as? String, "add a plant")
        XCTAssertEqual(editJSON["sourceRoomId"] as? String, created.directory.lastPathComponent)
    }

    // MARK: 3. Cancel & failure refund handling

    func testCancelSendsCancelEndpointWithBearerTokenAndUpdatesRoomsRemaining() async throws {
        let cancelCalled = expectation(description: "POST /api/rooms/jobs/job-cancel-9/cancel called")
        let pollReached = expectation(description: "first poll reached")
        let onceLock = NSLock()
        nonisolated(unsafe) var fulfilledPoll = false
        nonisolated(unsafe) var fulfilledCancel = false
        let png = tinyPngBase64

        MockRoomURLProtocol.reset { req in
            if req.method == "POST" && req.url.path == "/api/rooms/generate" {
                return .json(200, [
                    "sessionId": "rs-cancel-9",
                    "previewsUsed": 1,
                    "maxPreviews": 5,
                    "roomsRemaining": 2,
                    "previewId": "pv-cancel-9",
                    "previewImageBase64": png,
                ])
            }
            if req.method == "POST" && req.url.path == "/api/rooms/build" {
                return .json(202, ["jobId": "job-cancel-9", "status": "queued", "roomsRemaining": 2,
                                   "cancelUrl": "/api/rooms/jobs/job-cancel-9/cancel?confirm=1"])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-cancel-9" {
                let shouldFulfill = onceLock.withLock { () -> Bool in
                    if !fulfilledPoll { fulfilledPoll = true; return true }
                    return false
                }
                if shouldFulfill { pollReached.fulfill() }
                return .json(200, ["jobId": "job-cancel-9", "status": "running", "stage": "night", "progress": 0.2])
            }
            if req.method == "POST" && req.url.path == "/api/rooms/jobs/job-cancel-9/cancel" {
                XCTAssertEqual(req.url.query, "confirm=1")
                let shouldFulfill = onceLock.withLock { () -> Bool in
                    if !fulfilledCancel { fulfilledCancel = true; return true }
                    return false
                }
                if shouldFulfill { cancelCalled.fulfill() }
                return .json(200, ["status": "cancelled", "refunded": true, "roomsRemaining": 3])
            }
            return .json(404, [:])
        }

        let maker = makeMaker(pollInterval: .milliseconds(30))
        let task = Task {
            try await maker.createRoom(prompt: "sunny library", progress: { _ in })
        }

        await fulfillment(of: [pollReached], timeout: 3)
        maker.cancelCurrentJob()
        maker.cancelCurrentJob() // idempotent: cancel endpoint called once

        await fulfillment(of: [cancelCalled], timeout: 3)
        do {
            _ = try await task.value
            XCTFail("Expected RoomMakerError.cancelled")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .cancelled)
        }

        await maker.waitForCancellation()
        XCTAssertEqual(maker.lastKnownRoomsRemaining, 3)
        let cancelReqs = MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/jobs/job-cancel-9/cancel" }
        XCTAssertEqual(cancelReqs.count, 1)
        XCTAssertEqual(cancelReqs.first?.method, "POST")
        XCTAssertEqual(cancelReqs.first?.headers["Authorization"], "Bearer \(testToken)")
    }

    func testBuildFailureRefundRestoresRoomsRemaining() async throws {
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            if req.method == "POST" && req.url.path == "/api/rooms/generate" {
                return .json(200, [
                    "sessionId": "rs-fail-1",
                    "previewsUsed": 1,
                    "maxPreviews": 5,
                    "roomsRemaining": 2,
                    "previewId": "pv-fail-1",
                    "previewImageBase64": png,
                ])
            }
            if req.method == "POST" && req.url.path == "/api/rooms/build" {
                return .json(202, ["jobId": "job-fail-1", "status": "queued", "roomsRemaining": 2])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-fail-1" {
                return .json(200, [
                    "jobId": "job-fail-1",
                    "status": "failed",
                    "errorCode": "gateway_error",
                    "error": "Gateway temporary failure",
                    "refunded": true,
                    "roomsRemaining": 3,
                ])
            }
            return .json(404, [:])
        }

        let maker = makeMaker()
        do {
            _ = try await maker.createRoom(prompt: "quiet study", progress: { _ in })
            XCTFail("Expected generationFailed")
        } catch let error as RoomRequestFailure {
            XCTAssertFalse(error.reason.chargesCredit)
            XCTAssertTrue(error.refunded)
            XCTAssertTrue(error.buildNotRunning)
        }
        XCTAssertEqual(maker.lastKnownRoomsRemaining, 3, "Failed build refund must restore cached roomsRemaining")
    }

    // MARK: 4. 401 / 402 / 429 error mapping & crisp notices (zero em-dashes)

    func testHTTP401MapsToSignInRequiredWithCrispNotice() async throws {
        MockRoomURLProtocol.reset { _ in .json(401, ["error": "unauthorized"]) }
        let maker = makeMaker()
        do {
            _ = try await maker.createRoom(prompt: "minimal desk", progress: { _ in })
            XCTFail("Expected signInRequired")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .signInRequired)
            let notice = try XCTUnwrap(CreationNotice.failure(error))
            XCTAssertEqual(notice.cause, .signIn)
            XCTAssertEqual(notice.actions, [.signIn, .dismiss])
            XCTAssertFalse(notice.title.contains("\u{2014}"))
            XCTAssertFalse((notice.detail ?? "").contains("\u{2014}"))
            XCTAssertTrue((notice.detail ?? "").hasSuffix(L10n.t("maker.refund")))
        }
    }

    func testHTTP402NoRoomsRemainingMapsToUpgradeRequiredAndCachesZeroRooms() async throws {
        MockRoomURLProtocol.reset { _ in
            .json(402, [
                "error": "no_rooms_remaining",
                "roomsRemaining": 0,
                "packs": [
                    ["id": "pack_5", "label": "5 more rooms", "rooms": 5, "priceUsd": 9.99],
                    ["id": "pack_15", "label": "15 more rooms", "rooms": 15, "priceUsd": 24.99],
                ],
            ])
        }
        let maker = makeMaker(roomsRemaining: nil)
        do {
            _ = try await maker.createRoom(prompt: "minimal desk", progress: { _ in })
            XCTFail("Expected upgradeRequired")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .upgradeRequired)
            let notice = try XCTUnwrap(CreationNotice.failure(error))
            XCTAssertEqual(notice.cause, .upgrade)
            XCTAssertEqual(notice.actions, [.upgrade, .dismiss])
            let detail = try XCTUnwrap(notice.detail)
            XCTAssertTrue(detail.contains("9.99"), detail)
            XCTAssertTrue(detail.contains("24.99"), detail)
            XCTAssertFalse(detail.contains("\u{2014}"))
        }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 1)
        XCTAssertEqual(maker.lastKnownRoomsRemaining, 0)
        XCTAssertEqual(maker.lastKnownPacks.count, 2)

        // Follow-up call with same token is now guarded locally with 0 additional HTTP calls.
        do {
            _ = try await maker.createRoom(prompt: "second try", progress: { _ in })
            XCTFail("Expected local upgradeRequired after 402")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .upgradeRequired)
        }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 1, "Second call after 402 should hit local 0-room guard")
    }

    func testHTTP429MapsToRateLimitedWithCrispNotice() async throws {
        MockRoomURLProtocol.reset { _ in .json(429, ["error": "rate_limited"]) }
        let maker = makeMaker()
        do {
            _ = try await maker.createRoom(prompt: "minimal desk", progress: { _ in })
            XCTFail("Expected rateLimited")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .rateLimited)
            let notice = try XCTUnwrap(CreationNotice.failure(error))
            XCTAssertEqual(notice.cause, .rateLimit)
            XCTAssertEqual(notice.actions, [.retry, .dismiss])
            XCTAssertFalse(notice.title.contains("\u{2014}"))
            XCTAssertFalse((notice.detail ?? "").contains("\u{2014}"))
            XCTAssertTrue((notice.detail ?? "").hasSuffix(L10n.t("maker.refund")))
        }
    }

    // MARK: 5. Factory selection & AppUIModel integration

    func testFactoryUsesRemoteWhenConfiguredAndDevConfigStillWins() throws {
        let missingConfig = base.appendingPathComponent("missing-roomgen-dev.json")
        let remoteConfig = RemoteRoomMaker.Configuration(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: { .init(plan: .anonymousFree, signedPlanToken: nil, roomsRemaining: 0) },
            sessionConfiguration: makeSessionConfig()
        )
        let shipping = RoomMakerFactory.makeDefault(environment: [:], configURL: missingConfig, remote: remoteConfig)
        XCTAssertTrue(shipping is RemoteRoomMaker)

        let devConfig = base.appendingPathComponent("roomgen-dev.json")
        try JSONEncoder().encode(["executable": "/usr/bin/true", "rooms_dir": roomsDir.path]).write(to: devConfig)
        let localDev = RoomMakerFactory.makeDefault(environment: [:], configURL: devConfig, remote: remoteConfig)
        XCTAssertTrue(localDev is LocalScriptRoomMaker)
    }

    private nonisolated static func makeCatalogReader(bundled: URL, user: URL) -> () -> [RoomInfo] {
        { RoomCatalog.discover(bundled: bundled, user: user, development: nil, packaged: true) }
    }

    @MainActor func testAppUIModelBlocksReferenceWithoutUsableSceneOrNetwork() async throws {
        let original = bundledDir.appendingPathComponent("original", isDirectory: true)
        try fm.copyItem(at: sampleRoom, to: original)
        let suite = "RemoteRoomMakerTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let maker = makeMaker(personDetector: StubPersonDetector(result: true))
        let ui = AppUIModel(
            engine: nil,
            setDir: original.path,
            defaults: defaults,
            maker: maker,
            ownedRoot: roomsDir,
            readCatalog: Self.makeCatalogReader(bundled: bundledDir, user: roomsDir)
        )
        ui.readOnly = true
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(sampleRoom.appendingPathComponent("beauty.jpg")))
        let deadline = ContinuousClock.now + .seconds(4)
        while ui.creationNotice == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.creationNotice?.cause, .photo)
        XCTAssertNil(ui.variantPicker)
        XCTAssertNil(ui.credits.pending)
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 0)
    }

    @MainActor func testAppUIModelPreviewFirstFlowUpdatesRoomsRemainingAndBuilds() async throws {
        let original = bundledDir.appendingPathComponent("original", isDirectory: true)
        try fm.copyItem(at: sampleRoom, to: original)
        let packData = try JSONSerialization.data(withJSONObject: try makeInlineRoomPack(roomId: "preview-first-room"))
        let png = tinyPngBase64
        let suite = "RemoteRoomMakerTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        MockRoomURLProtocol.reset { req in
            if req.method == "POST" && ["/api/rooms/preview", "/api/rooms/generate"].contains(req.url.path) {
                let body = req.jsonBody ?? [:]
                let isReroll = body["sessionId"] != nil
                let pid = isReroll ? "pv-ui-2" : "pv-ui-1"
                return .json(200, [
                    "sessionId": "rs-ui-1",
                    "kind": "words",
                    "previewsUsed": isReroll ? 2 : 1,
                    "maxPreviews": 5,
                    "roomsRemaining": 2,
                    "previewId": pid,
                    "previewImageBase64": png,
                ])
            }
            if req.method == "POST" && req.url.path == "/api/rooms/build" {
                XCTAssertEqual(req.jsonBody?["previewId"] as? String, "pv-ui-1")
                XCTAssertEqual(req.jsonBody?["displayName"] as? String, "Cedar Studio")
                return .json(202, ["jobId": "job-ui-1", "status": "queued", "roomsRemaining": 2])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-ui-1" {
                let packObj = (try? JSONSerialization.jsonObject(with: packData)) as? [String: Any] ?? [:]
                return .json(200, [
                    "jobId": "job-ui-1",
                    "status": "completed",
                    "roomCharged": true,
                    "roomsRemaining": 2,
                    "roomPack": packObj,
                ])
            }
            return .json(404, [:])
        }

        let maker = makeMaker()
        let ui = AppUIModel(
            engine: nil,
            setDir: original.path,
            defaults: defaults,
            maker: maker,
            ownedRoot: roomsDir,
            readCatalog: Self.makeCatalogReader(bundled: bundledDir, user: roomsDir)
        )
        ui.readOnly = true
        ui.openComposer(.create)
        ui.submitRoom(prompt: "Quiero que salga ese fondo que está detrás pero estoy en una casa que tiene un ventanal alto de madera, bien rústico, estilo como colonial pero de lujo")
        let previewDeadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreview == nil, ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.remoteRoomsRemaining, 2)
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "pv-ui-1")
        XCTAssertEqual(ui.draft.displayName, "Ventanal colonial")

        await ui.rerollRemotePreview()
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "pv-ui-2")
        XCTAssertEqual(ui.remotePreview?.previewsUsed, 2)
        XCTAssertEqual(ui.remotePreview?.previews.map(\.previewId), ["pv-ui-1", "pv-ui-2"])

        ui.remotePreview?.selectedPreviewId = "pv-ui-1"
        ui.draft.displayName = "  Cedar Studio  "
        ui.confirmRemotePreviewBuild()
        ui.confirmRemotePreviewBuild()
        XCTAssertNotNil(ui.remoteBuildStarted)
        XCTAssertNotNil(ui.creationFraction)
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "pv-ui-1")
        let deadline = ContinuousClock.now + .seconds(4)
        while ui.creationStatus != .ready("preview-first-room"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.creationStatus, .ready("preview-first-room"))
        XCTAssertEqual(ui.remoteRoomsRemaining, 2)
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "pv-ui-1")
        XCTAssertEqual(MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/build" }.count, 1)
        ui.selectRoom("preview-first-room")
        XCTAssertEqual(ui.creationStatus, .idle)
        XCTAssertNil(ui.remotePreview)
    }

    func testInfoPlistAPIBaseAndExtraHeadersDefaultCleanlyAndStayScopedToAPIBase() async throws {
        // Default shipped configuration always targets https://littleset.com with empty extra headers.
        let defaultURL = RemoteRoomMaker.Configuration.resolvedAPIBase(environment: [:], infoDictionary: [:])
        XCTAssertEqual(defaultURL.absoluteString, "https://littleset.com")
        XCTAssertEqual(RemoteRoomMaker.Configuration.resolvedExtraHeaders(infoDictionary: [:]), [:])

        // Info.plist override applies HTTPS URL; non-localhost HTTP is rejected cleanly.
        let plistURL = RemoteRoomMaker.Configuration.resolvedAPIBase(
            environment: [:],
            infoDictionary: ["LittleSetRoomsAPIBaseURL": "https://preview.example.test"]
        )
        XCTAssertEqual(plistURL.absoluteString, "https://preview.example.test")

        let insecureRejected = RemoteRoomMaker.Configuration.resolvedAPIBase(
            environment: [:],
            infoDictionary: ["LittleSetRoomsAPIBaseURL": "http://evil.example.test"]
        )
        XCTAssertEqual(insecureRejected.absoluteString, "https://littleset.com")

        // Environment override takes precedence over Info.plist.
        let envWins = RemoteRoomMaker.Configuration.resolvedAPIBase(
            environment: ["LITTLESET_ROOMS_API": "http://127.0.0.1:4321"],
            infoDictionary: ["LittleSetRoomsAPIBaseURL": "https://preview.example.test"]
        )
        XCTAssertEqual(envWins.absoluteString, "http://127.0.0.1:4321")

        // Extra headers strip reserved names and are sent ONLY to apiBase.
        let headers = RemoteRoomMaker.Configuration.resolvedExtraHeaders(infoDictionary: [
            "LittleSetRoomsExtraHeaders": [
                "x-custom-preview-gate": "gate-token-abc",
                "Authorization": "Bearer spoofed",
                "Host": "evil.example.test",
            ],
        ])
        XCTAssertEqual(headers, ["x-custom-preview-gate": "gate-token-abc"])

        MockRoomURLProtocol.reset { _ in
            .json(200, [
                "roomsRemaining": 3,
                "roomsReserved": 0,
                "totalPurchased": 3,
                "totalSpent": 0,
                "packs": [],
            ])
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockRoomURLProtocol.self]
        let tok = testToken
        let maker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase,
            extraHeaders: headers,
            roomsDirectory: roomsDir,
            accountState: { RemoteRoomAccountState(plan: .pro(email: "buyer@example.com", confidence: .purchased), signedPlanToken: tok, roomsRemaining: nil) },
            sessionConfiguration: cfg,
            personDetector: StubPersonDetector(result: false)
        ))
        let balance = try await maker.fetchBalance()
        XCTAssertEqual(balance.roomsRemaining, 3)
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 1)
        XCTAssertEqual(MockRoomURLProtocol.requests[0].headers["x-custom-preview-gate"], "gate-token-abc")
        XCTAssertEqual(MockRoomURLProtocol.requests[0].headers["Authorization"], "Bearer \(testToken)")
    }

    // MARK: 6. Hygiene: zero hardcoded secrets, paths, team IDs, em-dashes; logs scrubbed

    func testLogsNeverContainSignedPlanTokenAndSourceHasNoSecretsOrHardcodedPaths() async throws {
        let lock = NSLock()
        nonisolated(unsafe) var lines: [String] = []
        RoomMakerLog.redirect { line in lock.withLock { lines.append(line) } }

        MockRoomURLProtocol.reset { _ in .json(401, ["error": "unauthorized"]) }
        let maker = makeMaker()
        _ = try? await maker.createRoom(prompt: "cozy office", progress: { _ in })

        let combined = lock.withLock { lines.joined(separator: "\n") }
        XCTAssertFalse(combined.contains(testToken), "Signed plan token leaked to log: \(combined)")

        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/LiveSplat")
        let secretPatterns: [(String, String)] = [
            (#"\bsk-[A-Za-z0-9_\-]{12,}"#, "OpenAI/Stripe/Anthropic key literal"),
            (#"\bAIza[A-Za-z0-9_\-]{10,}"#, "Google API key literal"),
            (#"\bAKIA[0-9A-Z]{16}\b"#, "AWS key literal"),
            (#"\bghp_[A-Za-z0-9]{20,}"#, "GitHub token literal"),
            (#"\beyJ[A-Za-z0-9_\-]{12,}\.[A-Za-z0-9_\-]{12,}\.[A-Za-z0-9_\-]{12,}"#, "JWT literal"),
        ]
        for filename in ["RemoteRoomMaker.swift", "RoomMaker.swift", "L10n.swift", "AppUI.swift", "RoomsUI.swift", "RoomCatalog.swift", "ShellShot.swift"] {
            let content = try String(contentsOf: sourcesDir.appendingPathComponent(filename), encoding: .utf8)
            XCTAssertNil(content.range(of: #"\/Users\/"#, options: .regularExpression), "\(filename) must not contain hardcoded home paths")
            XCTAssertFalse(content.contains("\u{2014}"), "\(filename) must not contain em-dashes")
            for (pattern, label) in secretPatterns {
                XCTAssertNil(content.range(of: pattern, options: .regularExpression), "\(filename) must not contain \(label)")
            }
        }
    }

    func testApprovedSevenRoomsCatalogueNamesAndInfoPlistRemotePrecedenceAndCopyHygiene() throws {
        let expected: [(String, String, String)] = [
            ("A1_tower_real", "Tower", "Torre"),
            ("A2_tower_clean", "Skyline", "Ciudad"),
            ("A3_river_balcony", "Balcony", "Balcón"),
            ("A4_glass_meeting", "Meeting Room", "Sala"),
            ("A5_warehouse", "Warehouse", "Taller"),
            ("A6_corner_glass_park_tower", "Park", "Parque"),
            ("A7_glass_pavilion_lake_mountains", "Lake", "Lago"),
        ]
        for (i, (id, name, spanish)) in expected.enumerated() {
            XCTAssertEqual(RoomCatalog.known[id]?.name, name)
            let key = "room.a\(i + 1).name"
            XCTAssertEqual(L10n.t(key, language: .en), name)
            XCTAssertEqual(L10n.t(key, language: .es), spanish)
            XCTAssertEqual(L10n.roomName(id: id, fallback: id), L10n.t(key))
        }

        let devConfig = base.appendingPathComponent("roomgen-dev-precedence.json")
        try JSONEncoder().encode(["executable": "/usr/bin/true", "rooms_dir": roomsDir.path]).write(to: devConfig)
        let remoteConfig = RemoteRoomMaker.Configuration(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: { .init(plan: .anonymousFree, signedPlanToken: nil, roomsRemaining: 0) },
            sessionConfiguration: makeSessionConfig()
        )
        let remoteWins = RoomMakerFactory.makeDefault(
            environment: [:],
            configURL: devConfig,
            remote: remoteConfig,
            infoDictionary: ["LittleSetRoomsAPIBaseURL": "https://preview.example.test"]
        )
        XCTAssertTrue(remoteWins is RemoteRoomMaker)

        let forbidden = try NSRegularExpression(pattern: #"\b(credits?|cr[eé]ditos?|unlimited|ilimitad[oa]s?)\b"#, options: [.caseInsensitive])
        for (lang, table) in L10n.tables {
            for (key, value) in table {
                XCTAssertFalse(value.contains("\u{2014}"), "L10n \(lang) \(key) must not contain em-dash")
                let range = NSRange(value.startIndex..<value.endIndex, in: value)
                XCTAssertNil(forbidden.firstMatch(in: value, range: range), "L10n \(lang) \(key) has forbidden wording: \(value)")
            }
        }
    }

    func testSingleRetryUsesRotatedEntitlementAndIdenticalBody() async throws {
        let token = testToken
        let png = tinyPngBase64
        let maker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase, roomsDirectory: roomsDir,
            accountState: { .init(plan: .pro(email: nil, confidence: .purchased), signedPlanToken: token) },
            roomToken: { rejected in
                if let rejected { XCTAssertEqual(rejected, token); return "renewed" }
                return token
            }, sessionConfiguration: makeSessionConfig()
        ))
        MockRoomURLProtocol.reset { req in
            XCTAssertEqual(req.url.path, "/api/rooms/generate")
            if req.headers["Authorization"] == "Bearer \(token)" { return .json(401, ["error": "token_invalid"]) }
            XCTAssertEqual(req.headers["Authorization"], "Bearer renewed")
            return .json(200, ["sessionId": "s", "previewId": "p", "previewImageBase64": png])
        }
        _ = try await maker.createPreview(prompt: "desk")
        let requests = MockRoomURLProtocol.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.body, requests.last?.body)
        MockRoomURLProtocol.reset { _ in .json(401, ["error": "auth_required"]) }
        do {
            _ = try await maker.fetchBalance()
            XCTFail("Second 401 must end the request")
        } catch { XCTAssertEqual(error as? RoomMakerError, .signInRequired) }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 2)
    }

    func testCheckoutOnlyUpdatesBalanceFromServer() async throws {
        let maker = makeMaker(roomsRemaining: nil)
        MockRoomURLProtocol.reset { req in
            if req.url.path == "/api/rooms/balance" {
                return .json(200, ["roomsRemaining": MockRoomURLProtocol.requests.count > 3 ? 5 : 0])
            }
            XCTAssertEqual(req.method, "POST")
            XCTAssertEqual(req.url.path, "/api/rooms/packs/checkout")
            let pack = try XCTUnwrap(req.jsonBody?["packId"] as? String)
            return .json(200, ["packId": pack, "url": "https://checkout.example.test/\(pack)"])
        }
        _ = try await maker.fetchBalance()
        for id in ["pack_5", "pack_15"] {
            let url = try await maker.checkout(packId: id)
            XCTAssertEqual(url.lastPathComponent, id)
            XCTAssertEqual(maker.lastKnownRoomsRemaining, 0)
        }
        _ = try await maker.fetchBalance()
        XCTAssertEqual(maker.lastKnownRoomsRemaining, 5)
    }

    func testExactFileBodyPixelAndTextLimits() async throws {
        let maker = makeMaker()
        XCTAssertThrowsError(try RemoteRoomMaker.validatePhoto(Data(count: RemoteRoomMaker.maxPhotoBytes + 1))) {
            XCTAssertEqual($0 as? RoomMakerError, .payloadTooLarge)
        }
        XCTAssertNoThrow(try RemoteRoomMaker.validatePixels(width: 8000, height: 4000))
        XCTAssertThrowsError(try RemoteRoomMaker.validatePixels(width: 8001, height: 4000))
        XCTAssertNoThrow(try RemoteRoomMaker.checkedPrompt(String(repeating: "x", count: 4000)))
        XCTAssertThrowsError(try RemoteRoomMaker.checkedPrompt(String(repeating: "x", count: 4001)))
        XCTAssertNoThrow(try RemoteRoomMaker.checkedPrompt(String(repeating: "🌿", count: 2000)))
        XCTAssertThrowsError(try RemoteRoomMaker.checkedPrompt(String(repeating: "🌿", count: 2001)))
        XCTAssertEqual(try RemoteRoomMaker.encode(String(repeating: "a", count: 4_399_998)).count, 4_400_000)
        XCTAssertThrowsError(try RemoteRoomMaker.encode(String(repeating: "a", count: 4_399_999)))
        do {
            _ = try await maker.buildRoom(sessionId: "s", previewId: "p", displayName: String(repeating: "x", count: 81)) { _ in }
            XCTFail("Oversized name")
        } catch { XCTAssertEqual(error as? RoomMakerError, .promptTooLong(maxCharacters: 80)) }
        do {
            _ = try await maker.buildRoom(sessionId: String(repeating: "s", count: 4096), previewId: "p") { _ in }
            XCTFail("Oversized build")
        } catch { XCTAssertEqual(error as? RoomMakerError, .payloadTooLarge) }
        XCTAssertTrue(MockRoomURLProtocol.requests.isEmpty)
    }

    @MainActor func testBuildFailureKeepsSelectionAndNameForReentry() async throws {
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            switch req.url.path {
            case "/api/rooms/generate":
                return .json(200, ["sessionId": "s", "previewId": "picked", "previewImageBase64": png])
            case "/api/rooms/build":
                return .json(202, ["jobId": "build"])
            case "/api/rooms/jobs/build":
                return .json(200, ["jobId": "build", "status": "failed", "errorCode": "generation_failed"])
            default:
                return .json(404, [:])
            }
        }
        let suite = "PreviewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults,
                            maker: makeMaker(), ownedRoot: roomsDir, readCatalog: { [] })
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.prompt = "Warm studio"
        ui.draft.displayName = "Oak Light"
        ui.submitRoom(prompt: ui.draft.prompt)
        let previewDeadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreview == nil, ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        ui.remotePreviewEditPrompt = "an unapplied change"
        ui.confirmRemotePreviewBuild()
        XCTAssertFalse(MockRoomURLProtocol.requests.contains { $0.url.path == "/api/rooms/build" })
        ui.remotePreviewEditPrompt = ""
        ui.confirmRemotePreviewBuild()
        let buildDeadline = ContinuousClock.now + .seconds(3)
        while !ui.remoteBuildFailed, ContinuousClock.now < buildDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(ui.remoteBuildFailed)
        XCTAssertNil(ui.remoteBuildStarted)
        XCTAssertNil(ui.credits.pending)
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "picked")
        XCTAssertEqual(ui.draft.displayName, "Oak Light")
        ui.restartRemoteRoomDraft()
        XCTAssertEqual(ui.composer, .create)
        XCTAssertNil(ui.remotePreview)
        XCTAssertEqual(ui.draft.displayName, "Oak Light")
        XCTAssertEqual(ui.draft.prompt, "Warm studio")
    }

    @MainActor func testComposerInlineRetryUsesEditedDraftAndSameReferenceOnce() async throws {
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            guard req.url.path == "/api/rooms/generate" else { return .json(404, [:]) }
            if req.jsonBody?["prompt"] as? String == "original draft" {
                return .json(422, ["error": "preview_rejected", "refunded": true, "roomsRemaining": 3])
            }
            let previews = (1...3).map { ["previewId": "p\($0)", "imageBase64": png] }
            return .json(200, ["sessionId": "s", "kind": "reference", "previews": previews, "roomsRemaining": 2])
        }
        let suite = "PreviewRetry.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults, maker: makeMaker(),
                            ownedRoot: roomsDir, readCatalog: { [] })
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.prompt = "original draft"
        ui.draft.photo = .file(sampleRoom.appending(path: "beauty.jpg"))
        ui.draft.threePreviews = true
        ui.submitComposerDraft()
        let failureDeadline = ContinuousClock.now + .seconds(3)
        while ui.creationNotice == nil, ContinuousClock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.creationNotice?.title, L10n.t("maker.preview.rejected"))
        XCTAssertEqual(ui.creationNotice?.detail, L10n.t("maker.reservationReturned"))
        XCTAssertEqual(ui.composerSubmitLabel, L10n.t("maker.action.retry"))
        ui.draft.prompt = "edited draft"
        ui.submitComposerDraft()
        ui.submitComposerDraft()
        XCTAssertNil(ui.creationNotice)
        let successDeadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreview == nil, ContinuousClock.now < successDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.remotePreview?.previews.count, 3)
        let attempts = MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/generate" }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.map { $0.jsonBody?["prompt"] as? String }, ["original draft", "edited draft"])
        XCTAssertEqual(attempts.map { $0.jsonBody?["previewCount"] as? Int }, [3, 3])
        XCTAssertNotNil(attempts.first?.jsonBody?["photoBase64"] as? String)
        XCTAssertEqual(attempts.first?.jsonBody?["photoBase64"] as? String, attempts.last?.jsonBody?["photoBase64"] as? String)
        XCTAssertNil(CreationNotice.failure(RoomMakerError.previewRejected, remote: true)?.detail)
    }

    @MainActor func testLostInitialReferenceResponseReusesExactBodyAtZeroRooms() async throws {
        let png = tinyPngBase64
        let route = "/api/rooms/generate"
        MockRoomURLProtocol.reset { req in
            guard req.url.path == route else { return .json(404, [:]) }
            let attempts = MockRoomURLProtocol.requests.filter { $0.url.path == route }.count
            switch attempts {
            case 1: throw URLError(.networkConnectionLost)
            case 2: return .json(409, ["error": "preview_in_progress"])
            case 3: return .json(200, ["sessionId": "reserved", "roomsRemaining": 0])
            default: return .json(200, ["sessionId": "reserved", "previewId": "recovered",
                                        "previewImageBase64": png, "roomsRemaining": 0])
            }
        }
        let suite = "LostInitialPreview.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let input = roomsDir.appendingPathComponent("original-reference.jpg")
        try fm.copyItem(at: sampleRoom.appendingPathComponent("beauty.jpg"), to: input)
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults, maker: makeMaker(),
                            ownedRoot: roomsDir, readCatalog: { [] })
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.prompt = "Quiet studio"
        ui.draft.photo = .file(input)

        for attempt in 1...4 {
            ui.submitComposerDraft()
            let deadline = ContinuousClock.now + .seconds(3)
            while ui.credits.pending != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            if attempt == 1 {
                try fm.removeItem(at: input)
                ui.remoteRoomsRemaining = 0
            }
            if attempt < 4 {
                XCTAssertTrue(ui.canRecoverInitialPreview)
                XCTAssertTrue(ui.creationNotice?.actions.contains(.retry) == true)
            }
            if attempt == 2 {
                XCTAssertEqual(ui.creationNotice?.title, L10n.t("maker.preview.processing"))
            }
        }

        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "recovered")
        XCTAssertEqual(ui.displayedRoomsRemaining, 0)
        let attempts = MockRoomURLProtocol.requests.filter { $0.url.path == route }
        XCTAssertEqual(attempts.count, 4)
        let original = try XCTUnwrap(attempts.first)
        let requestId = try XCTUnwrap(original.jsonBody?["requestId"] as? String)
        XCTAssertEqual(requestId, UUID(uuidString: requestId)?.uuidString.lowercased())
        XCTAssertNotNil(original.jsonBody?["photoBase64"] as? String)
        XCTAssertTrue(attempts.allSatisfy { $0.body == original.body })
    }

    @MainActor func testInitialAttemptChangesAfterDraftEditNewComposerAndConfirmedFailure() async throws {
        let route = "/api/rooms/generate"
        MockRoomURLProtocol.reset { req in
            guard req.url.path == route else { return .json(404, [:]) }
            let attempts = MockRoomURLProtocol.requests.filter { $0.url.path == route }.count
            if attempts == 3 {
                return .json(502, ["error": "network_error", "refunded": true, "roomsRemaining": 3])
            }
            if attempts == 6 {
                return .json(410, ["error": "preview_request_closed", "roomsRemaining": 3])
            }
            throw URLError(.networkConnectionLost)
        }
        let suite = "RotateInitialPreview.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults, maker: makeMaker(),
                            ownedRoot: roomsDir, readCatalog: { [] })
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.prompt = "Quiet studio"

        for attempt in 1...7 {
            ui.submitComposerDraft()
            let deadline = ContinuousClock.now + .seconds(3)
            while ui.credits.pending != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            switch attempt {
            case 1:
                XCTAssertTrue(ui.canRecoverInitialPreview)
                ui.draft.prompt = "Warmer quiet studio"
                XCTAssertFalse(ui.canRecoverInitialPreview)
            case 3, 6:
                XCTAssertFalse(ui.canRecoverInitialPreview)
            case 4:
                XCTAssertTrue(ui.canRecoverInitialPreview)
                ui.openComposer(.create)
                XCTAssertFalse(ui.canRecoverInitialPreview)
            default: break
            }
        }
        let attempts = MockRoomURLProtocol.requests.filter { $0.url.path == route }
        let ids = attempts.compactMap { $0.jsonBody?["requestId"] as? String }
        XCTAssertEqual(ids.count, 7)
        guard ids.count == 7 else { return }
        XCTAssertNotEqual(ids[0], ids[1])
        XCTAssertEqual(ids[1], ids[2])
        XCTAssertNotEqual(ids[2], ids[3])
        XCTAssertNotEqual(ids[3], ids[4])
        XCTAssertEqual(ids[4], ids[5])
        XCTAssertNotEqual(ids[5], ids[6])
    }

    @MainActor func testCameraPreviewRetryReusesCapturedBytesWithoutCapturingAgain() async throws {
        let bytes = try Data(contentsOf: sampleRoom.appending(path: "beauty.jpg"))
        MockRoomURLProtocol.reset { req in
            guard req.url.path == "/api/rooms/generate" else { return .json(404, [:]) }
            return .json(422, ["error": "preview_rejected", "refunded": true, "roomsRemaining": 3])
        }
        let suite = "CameraPreviewRetry.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults, maker: makeMaker(),
                            ownedRoot: roomsDir, readCatalog: { [] })
        var captures = 0
        ui.takeRoomPhoto = {
            captures += 1
            return bytes
        }
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.prompt = "first draft"
        ui.submitRoom(prompt: ui.draft.prompt, photo: .camera)
        let captureDeadline = ContinuousClock.now + .seconds(7)
        while ui.creationNotice == nil, ContinuousClock.now < captureDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.composer, .create)
        guard case .image(let attached) = ui.draft.photo else { return XCTFail("Capture was not attached to the draft") }
        XCTAssertEqual(attached, bytes)
        ui.draft.prompt = "edited draft"
        ui.submitComposerDraft()
        let failureDeadline = ContinuousClock.now + .seconds(3)
        while ui.creationNotice == nil, ContinuousClock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let attempts = MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/generate" }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.map { $0.jsonBody?["prompt"] as? String }, ["first draft", "edited draft"])
        XCTAssertEqual(attempts.first?.jsonBody?["photoBase64"] as? String, attempts.last?.jsonBody?["photoBase64"] as? String)
        XCTAssertEqual(captures, 1)
    }

    @MainActor func testReviewCancelAndEscapeWaitForReleaseAndPreserveDraftAfterFailure() async throws {
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            switch req.url.path {
            case "/api/rooms/generate": return .json(200, ["sessionId": "s", "previewId": "picked",
                                                          "previewImageBase64": png, "roomsRemaining": 2])
            case "/api/rooms/preview/cancel":
                XCTAssertEqual(req.method, "POST")
                XCTAssertEqual(req.jsonBody?["sessionId"] as? String, "s")
                let attempted = MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/preview/cancel" }.count
                if attempted == 1 { return .json(502, ["error": "network_error"]) }
                return .json(200, ["refunded": true, "roomsRemaining": 3])
            default: return .json(404, [:])
            }
        }
        let suite = "ReviewCancel.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults, maker: makeMaker(),
                            ownedRoot: roomsDir, readCatalog: { [] })
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.prompt = "Quiet studio"
        ui.draft.displayName = "Oak Light"
        ui.submitComposerDraft()
        let previewDeadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreview == nil, ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        ui.remotePreviewEditPrompt = "more daylight"
        ui.cancelRemotePreviewReview()
        XCTAssertTrue(ui.escapeKey())
        XCTAssertTrue(ui.remotePreviewBusy)
        XCTAssertNotNil(ui.remotePreview)
        let failureDeadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreviewBusy, ContinuousClock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.creationNotice?.title, L10n.t("maker.preview.cancelFailed"))
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "picked")
        XCTAssertEqual(ui.remotePreviewEditPrompt, "more daylight")
        XCTAssertEqual(ui.draft.displayName, "Oak Light")
        XCTAssertEqual(ui.remoteRoomsRemaining, 2)
        XCTAssertTrue(ui.escapeKey())
        let releaseDeadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreview != nil, ContinuousClock.now < releaseDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(ui.remotePreview)
        XCTAssertEqual(ui.remoteRoomsRemaining, 3)
        XCTAssertEqual(MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/preview/cancel" }.count, 2)
    }

    @MainActor func testUnconfirmedBuildNeverPostsAgainFromReview() async throws {
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            switch req.url.path {
            case "/api/rooms/generate": return .json(200, ["sessionId": "s", "previewId": "picked", "previewImageBase64": png])
            case "/api/rooms/build": return .json(502, ["error": "network_error"])
            default: return .json(404, [:])
            }
        }
        let suite = "BuildRecovery.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults, maker: makeMaker(),
                            ownedRoot: roomsDir, readCatalog: { [] })
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.prompt = "Quiet studio"
        ui.submitComposerDraft()
        let previewDeadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreview == nil, ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        ui.confirmRemotePreviewBuild()
        let failureDeadline = ContinuousClock.now + .seconds(3)
        while !ui.remoteBuildFailed, ContinuousClock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(ui.remoteBuildUnconfirmed)
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "picked")
        XCTAssertEqual(ui.creationNotice?.title, L10n.t("maker.build.unconfirmed"))
        ui.confirmRemotePreviewBuild()
        ui.restartRemoteRoomDraft()
        XCTAssertNil(ui.composer)
        XCTAssertEqual(MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/build" }.count, 1)
    }

    func testWordsRequestRejectsPartialBatchAndAcceptsThree() async throws {
        let png = tinyPngBase64
        for count in [2, 3] {
            MockRoomURLProtocol.reset { req in
                XCTAssertEqual(req.jsonBody?["kind"] as? String, "words")
                XCTAssertEqual(req.jsonBody?["previewCount"] as? Int, 3)
                let previews = (1...count).map { ["previewId": "p\($0)", "imageBase64": png] }
                return .json(200, ["sessionId": "words", "previews": previews, "roomsRemaining": 2])
            }
            let maker = makeMaker()
            if count == 2 {
                do {
                    _ = try await maker.createPreview(prompt: "Window light", count: 3)
                    XCTFail("A partial batch must not open a review")
                } catch {
                    XCTAssertEqual(error as? RoomMakerError, .incompleteVariants)
                    XCTAssertEqual(maker.lastKnownRoomsRemaining, 2)
                }
            } else {
                let session = try await maker.createPreview(prompt: "Window light", count: 3)
                XCTAssertEqual(session.previews.map(\.previewId), ["p1", "p2", "p3"])
            }
        }
    }

    @MainActor func testReferenceRetainsThreeChoicesWhenEditingOneStill() async throws {
        let png = tinyPngBase64
        let variants = ["best_day", "makeover", "study"]
        MockRoomURLProtocol.reset { req in
            let body = try XCTUnwrap(req.jsonBody)
            if req.url.path == "/api/rooms/generate" {
                XCTAssertEqual(body["kind"] as? String, "reference")
                XCTAssertEqual(body["previewCount"] as? Int, 3)
                XCTAssertEqual(body["localPersonCheckPassed"] as? Bool, true)
                let previews = variants.map { ["previewId": "id-\($0)", "variantId": $0, "imageBase64": png] }
                return .json(200, ["sessionId": "s", "kind": "reference", "previews": previews,
                                   "previewsUsed": 3, "maxPreviews": 5, "roomsRemaining": 0])
            }
            XCTAssertEqual(req.url.path, "/api/rooms/preview")
            XCTAssertEqual(body["sessionId"] as? String, "s")
            XCTAssertEqual(body["basePreviewId"] as? String, "id-makeover")
            XCTAssertEqual(body["editPrompt"] as? String, "More daylight")
            return .json(200, ["sessionId": "s", "kind": "reference", "previewsUsed": 4,
                               "maxPreviews": 5, "previews": [["previewId": "edited", "imageBase64": png]]])
        }
        let suite = "PreviewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = AppUIModel(engine: nil, setDir: "test", defaults: defaults, maker: makeMaker(roomsRemaining: nil),
                            ownedRoot: roomsDir, readCatalog: { [] })
        ui.readOnly = true
        ui.openComposer(.create)
        ui.draft.threePreviews = true
        ui.submitRoom(prompt: "", photo: .file(sampleRoom.appending(path: "beauty.jpg")))
        let deadline = ContinuousClock.now + .seconds(3)
        while ui.remotePreview == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(ui.remotePreview?.previews.compactMap(\.variantId), variants)
        ui.remotePreview?.selectedPreviewId = "id-makeover"
        XCTAssertEqual(ui.remotePreview?.previewsRemaining, 2)
        XCTAssertEqual(ui.remoteReviewSubmitLabel, L10n.t("maker.confirm.build"))
        ui.remotePreviewEditPrompt = "More daylight"
        XCTAssertEqual(ui.remoteReviewSubmitLabel, L10n.t("maker.preview.edit.apply"))
        await ui.submitRemoteReview()
        XCTAssertEqual(ui.remoteReviewSubmitLabel, L10n.t("maker.confirm.build"))
        XCTAssertEqual(ui.remotePreview?.previewsRemaining, 1)
        XCTAssertEqual(ui.remotePreview?.previews.map(\.previewId), ["id-best_day", "id-makeover", "id-study", "edited"])
        XCTAssertEqual(ui.remotePreview?.selectedPreviewId, "edited")
        XCTAssertEqual(ui.remotePreview?.canReroll, true)
        XCTAssertEqual(ui.remotePreview?.canEdit, true)
    }

    func testLargeOrientedPhonePhotoSendsThreeSafePreviewsWithLongSpanishPrompt() async throws {
        let width = 8000
        let height = 6000
        var pixels = Data(count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            if let address = buffer.baseAddress { arc4random_buf(address, buffer.count) }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let file = base.appending(path: "oriented-phone.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFSoftware: "private fixture marker"],
            kCGImageDestinationLossyCompressionQuality: 0.72,
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let originalSize = try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(originalSize, RemoteRoomMaker.maxPhotoBytes)
        XCTAssertGreaterThan(width * height, 32_000_000)

        let description = "Quiero que salga ese fondo que está detrás sin esas personas, obviamente, y eso va a salir detrás mío, ¿no? Yo estaría sentado como en esa mesa que aparece ahí. " +
            String(repeating: "Conservá los colores, la madera y la luz natural del lugar. ", count: 8).trimmingCharacters(in: .whitespaces)
        XCTAssertGreaterThan(description.utf16.count, 500)
        let detector = ReferencePersonDetector()
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            XCTAssertEqual(req.url.path, "/api/rooms/generate")
            let body = try XCTUnwrap(req.jsonBody)
            XCTAssertEqual(body["prompt"] as? String, description)
            XCTAssertEqual(body["kind"] as? String, "reference")
            XCTAssertEqual(body["previewCount"] as? Int, 3)
            XCTAssertNil(body["photos"])
            XCTAssertEqual(body["photoMimeType"] as? String, "image/jpeg")
            XCTAssertEqual(body["localPersonCheckPassed"] as? Bool, true)
            XCTAssertLessThanOrEqual(req.body?.count ?? Int.max, 4_400_000)
            let sent = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(body["photoBase64"] as? String)))
            XCTAssertLessThanOrEqual(sent.count, RemoteRoomMaker.maxPhotoBytes)
            XCTAssertLessThan(sent.count, originalSize)
            XCTAssertEqual(sent, detector.checked.last)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(sent as CFData, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 1536)
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 2048)
            XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int ?? 1, 1)
            XCTAssertFalse(String(describing: properties).contains("private fixture marker"))
            let safe = try XCTUnwrap(CIImage(data: sent))
            var pixel = [UInt8](repeating: 0, count: 4)
            CIContext().render(safe, toBitmap: &pixel, rowBytes: 4,
                               bounds: CGRect(x: 460, y: 615, width: 1, height: 1), format: .RGBA8,
                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            for value in pixel.prefix(3) { XCTAssertEqual(Int(value), 122, accuracy: 4) }
            let choices = (1...3).map { ["previewId": "phone-\($0)", "imageBase64": png] }
            return .json(200, ["sessionId": "phone", "previews": choices])
        }
        let session = try await makeMaker(personDetector: detector).createReferencePreview(photoURL: file, hint: description, count: 3)
        XCTAssertEqual(session.previews.map(\.previewId), ["phone-1", "phone-2", "phone-3"])
        XCTAssertEqual(detector.checked.count, 2)
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 1)
        XCTAssertEqual(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, originalSize)
    }

    func testTwoAndThreeReferencesKeepOrderNormalizeOrientationAndRecheckEveryPhoto() async throws {
        let context = CIContext()
        let bounds = CGRect(x: 0, y: 0, width: 96, height: 64)
        let colors = [CIColor(red: 1, green: 0, blue: 0), CIColor(red: 0, green: 1, blue: 0), CIColor(red: 0, green: 0, blue: 1)]
        var inputs: [RoomPhotoInput] = []
        for (index, color) in colors.enumerated() {
            let image = try XCTUnwrap(context.createCGImage(CIImage(color: color).cropped(to: bounds), from: bounds))
            let data = NSMutableData()
            let output = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: index == 1 ? 6 : 1] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(output))
            if index == 0 {
                let file = base.appending(path: "framing.jpg")
                try (data as Data).write(to: file)
                inputs.append(.file(file))
            } else {
                inputs.append(.image(data as Data))
            }
        }

        for (count, mixed) in [(2, false), (3, false), (2, true)] {
            let detector = mixed ? ReferencePersonDetector(boxes: [CGRect(x: 0.1, y: 0.05, width: 0.85, height: 0.80)]) :
                ReferencePersonDetector(repeatsForEachPhoto: true)
            let png = tinyPngBase64
            MockRoomURLProtocol.reset { req in
                let body = try XCTUnwrap(req.jsonBody)
                XCTAssertEqual(body["kind"] as? String, "reference")
                XCTAssertEqual(body["previewCount"] as? Int, 3)
                XCTAssertEqual(body["localPersonCheckPassed"] as? Bool, true)
                XCTAssertNil(body["photoBase64"])
                XCTAssertNil(body["photoMimeType"])
                XCTAssertNil(body["referencePaletteOnly"])
                let gallery = try XCTUnwrap(body["photos"] as? [[String: Any]])
                XCTAssertEqual(gallery.count, count)
                for (index, photo) in gallery.enumerated() {
                    XCTAssertEqual(photo["photoMimeType"] as? String, "image/jpeg")
                    let encoded = try XCTUnwrap(photo["photoBase64"] as? String)
                    let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
                    let image = try XCTUnwrap(CIImage(data: bytes))
                    if mixed && index == 0 {
                        XCTAssertEqual(photo["paletteOnly"] as? Bool, true)
                        XCTAssertEqual(image.extent.size, CGSize(width: 240, height: 80))
                        XCTAssertEqual(bytes, detector.checked[1])
                        continue
                    }
                    XCTAssertNil(photo["paletteOnly"])
                    XCTAssertEqual(bytes, detector.checked[mixed ? index + 1 : index * 2 + 1])
                    if !mixed { XCTAssertNotEqual(bytes, detector.checked[index * 2]) }
                    XCTAssertEqual(image.extent.width, index == 1 ? 64 : 96)
                    XCTAssertEqual(image.extent.height, index == 1 ? 96 : 64)
                    let space = CGColorSpace(name: CGColorSpace.sRGB)
                    func pixel(_ x: CGFloat, _ y: CGFloat) -> [UInt8] {
                        var values = [UInt8](repeating: 0, count: 4)
                        context.render(image, toBitmap: &values, rowBytes: 4,
                                       bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                       format: .RGBA8, colorSpace: space)
                        return values
                    }
                    XCTAssertGreaterThan(pixel(image.extent.width - 8, image.extent.height - 8)[index], 230)
                    if !mixed {
                        for value in pixel(image.extent.width * 0.31, image.extent.height * 0.33).prefix(3) {
                            XCTAssertEqual(Int(value), 122, accuracy: 8)
                        }
                    }
                }
                let choices = (1...3).map { ["previewId": "gallery-\($0)", "imageBase64": png] }
                return .json(200, ["sessionId": "gallery", "previews": choices])
            }
            let session = try await makeMaker(personDetector: detector)
                .createReferencePreview(photos: Array(inputs.prefix(count)), hint: nil, count: 3)
            XCTAssertEqual(session.referenceUsesPalette, mixed)
            XCTAssertEqual(detector.checked.count, mixed ? count + 1 : count * 2)
            XCTAssertEqual(MockRoomURLProtocol.requests.count, 1)
        }
    }

    func testMultiReferencePhotoBudgetAndInvalidGalleryDoNotPostPartialRequests() async throws {
        let side = 2048
        var noise = Data(count: side * side * 4)
        noise.withUnsafeMutableBytes { buffer in
            if let address = buffer.baseAddress { arc4random_buf(address, buffer.count) }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: noise as CFData))
        let image = try XCTUnwrap(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let jpeg = try RoomPhotoImage.encodeJPEG(image, byteLimit: 6 * 1024 * 1024)
        XCTAssertGreaterThan(jpeg.count * 3, RemoteRoomMaker.maxPhotoBytes)
        let png = tinyPngBase64
        MockRoomURLProtocol.reset { req in
            let photos = try XCTUnwrap(req.jsonBody?["photos"] as? [[String: String]])
            XCTAssertEqual(photos.count, 3)
            let encoded = try photos.map { try XCTUnwrap($0["photoBase64"]) }
            XCTAssertLessThanOrEqual(encoded.reduce(0) { $0 + $1.utf8.count }, 4_194_304)
            XCTAssertLessThanOrEqual(req.body?.count ?? Int.max, 4_400_000)
            for photo in encoded {
                let bytes = try XCTUnwrap(Data(base64Encoded: photo))
                XCTAssertNoThrow(try RemoteRoomMaker.validatePhoto(bytes))
                XCTAssertLessThan(bytes.count, jpeg.count)
            }
            return .json(200, ["sessionId": "gallery", "previewId": "pick", "previewImageBase64": png])
        }
        let maker = makeMaker()
        let input = RoomPhotoInput.image(jpeg)
        _ = try await maker.createReferencePreview(photos: [input, input, input], hint: String(repeating: "é", count: 4_000))
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 1)

        MockRoomURLProtocol.reset { _ in
            XCTFail("A rejected gallery must not post any of its photos")
            return .json(500, [:])
        }
        let small = RoomPhotoInput.image(try XCTUnwrap(Data(base64Encoded: png)))
        for inputs in [[], [small, small, small, small], [small, .image(Data(jpeg.prefix(jpeg.count / 2)))]] {
            do {
                _ = try await maker.createReferencePreview(photos: inputs, hint: nil)
                XCTFail("Expected invalid gallery rejection")
            } catch { XCTAssertEqual(error as? RoomMakerError, .unsupportedPhoto) }
        }
        XCTAssertTrue(MockRoomURLProtocol.requests.isEmpty)
    }

    func testPhotoContainersPrepareCompleteFilesAndRejectTruncatedFilesAndBytes() async throws {
        let jpeg = try Data(contentsOf: sampleRoom.appending(path: "beauty.jpg"))
        let heic = try Data(contentsOf: sampleRoom.appending(path: "bg_window.heic"))
        let png = try XCTUnwrap(Data(base64Encoded: tinyPngBase64))
        let webp = try XCTUnwrap(Data(base64Encoded: "UklGRjQAAABXRUJQVlA4ICgAAACwAQCdASoDAAMAAgA0JZQCdAEPAzS4AP7KZxGUwQZtlbk/S6x6/AAA"))
        for (name, complete) in [("jpeg", jpeg), ("heic", heic), ("png", png), ("webp", webp)] {
            let goodFile = base.appending(path: "complete.\(name)")
            try complete.write(to: goodFile)
            for input in [RoomPhotoInput.file(goodFile), .image(complete)] {
                XCTAssertNoThrow(try RoomPhotoImage.thumbnail(from: input, maximumSide: 180), name)
            }
            let invalid = Data(complete.prefix(complete.count / 2))
            let failedFile = base.appending(path: "truncated.\(name)")
            try invalid.write(to: failedFile)
            for input in [RoomPhotoInput.file(failedFile), .image(invalid)] {
                do {
                    _ = try await makeMaker().createReferencePreview(photo: input, hint: nil)
                    XCTFail("Expected truncated \(name) rejection")
                } catch { XCTAssertEqual(error as? RoomMakerError, .unsupportedPhoto, name) }
            }
        }
        XCTAssertNoThrow(try RoomPhotoImage.thumbnail(from: .image(jpeg + jpeg), maximumSide: 180))
        XCTAssertTrue(MockRoomURLProtocol.requests.isEmpty)
    }

    func testReferenceRejectsCorruptAndAnimatedInputWithoutRequests() async throws {
        let pixels = try XCTUnwrap(Data(base64Encoded: tinyPngBase64))
        let png = try XCTUnwrap(CGImageSourceCreateWithData(pixels as CFData, nil))
        let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(png, 0, nil))
        let animated = NSMutableData()
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(animated, "public.png" as CFString, 2, nil))
        CGImageDestinationSetProperties(output, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary)
        for _ in 0..<2 {
            CGImageDestinationAddImage(output, frame, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.1]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let animatedSource = try XCTUnwrap(CGImageSourceCreateWithData(animated, nil))
        XCTAssertEqual(CGImageSourceGetCount(animatedSource), 2)
        let maker = makeMaker()
        MockRoomURLProtocol.reset { _ in
            XCTFail("Invalid input must not be sent")
            return .json(500, [:])
        }
        for bytes in [Data(pixels.prefix(30)), animated as Data] {
            do {
                _ = try await maker.createReferencePreview(photo: .image(bytes), hint: nil)
                XCTFail("Expected single readable still image")
            } catch { XCTAssertEqual(error as? RoomMakerError, .unsupportedPhoto) }
        }
        XCTAssertTrue(MockRoomURLProtocol.requests.isEmpty)
    }

    func testClutteredReferenceCoversDetectedPersonAndRechecksOnlySanitizedJPEG() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 96, height: 96)
        let context = CIContext()
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let room = CIImage(color: CIColor(red: 0.18, green: 0.34, blue: 0.60)).cropped(to: bounds)
        let clutter = CIImage(color: CIColor(red: 0.78, green: 0.63, blue: 0.20))
            .cropped(to: CGRect(x: 64, y: 16, width: 18, height: 24))
        let person = CIImage(color: CIColor(red: 0.94, green: 0.12, blue: 0.08))
            .cropped(to: CGRect(x: 22, y: 16, width: 16, height: 30))
        let original = try XCTUnwrap(context.jpegRepresentation(of: person.composited(over: clutter.composited(over: room)),
                                                                 colorSpace: space))
        let path = roomsDir.appending(path: "synthetic-clutter.jpg")
        try original.write(to: path)
        let detector = ReferencePersonDetector()
        let png = tinyPngBase64
        let description = "igual a la foto, solo sacá el desorden"
        MockRoomURLProtocol.reset { req in
            let body = try XCTUnwrap(req.jsonBody)
            XCTAssertEqual(body["kind"] as? String, "reference")
            XCTAssertEqual(body["prompt"] as? String, description)
            XCTAssertEqual(body["localPersonCheckPassed"] as? Bool, true)
            let encoded = try XCTUnwrap(body["photoBase64"] as? String)
            XCTAssertNotEqual(encoded, original.base64EncodedString())
            XCTAssertEqual(Data(base64Encoded: encoded), detector.checked.last)
            return .json(200, ["sessionId": "redacted", "previewId": "safe", "previewImageBase64": png])
        }
        _ = try await makeMaker(personDetector: detector).createReferencePreview(photoURL: path, hint: description)
        XCTAssertEqual(detector.checked.count, 2)
        let proof = try XCTUnwrap(detector.checked.last)
        XCTAssertNotEqual(detector.checked.first, proof)
        let image = try XCTUnwrap(CIImage(data: proof))
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &bytes, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: space)
            return bytes
        }
        let covered = pixel(30, 27)
        XCTAssertLessThan(abs(Int(covered[0]) - Int(covered[1])), 8)
        XCTAssertLessThan(abs(Int(covered[1]) - Int(covered[2])), 8)
        XCTAssertGreaterThan(Int(pixel(73, 27)[0]) - Int(pixel(73, 27)[2]), 50)

        let overlapping = [
            CGRect(x: 0.05, y: 0.05, width: 0.55, height: 0.90),
            CGRect(x: 0.10, y: 0.10, width: 0.35, height: 0.65),
        ]
        XCTAssertEqual(RemoteRoomMaker.coveredArea(overlapping), 0.495, accuracy: 0.0001)
        MockRoomURLProtocol.reset { req in
            XCTAssertEqual(req.jsonBody?["kind"] as? String, "reference")
            XCTAssertEqual(req.jsonBody?["referencePaletteOnly"] as? Bool, true)
            return .json(200, ["sessionId": "palette", "previewId": "p", "previewImageBase64": png])
        }
        let crowded = ReferencePersonDetector(boxes: [CGRect(x: 0, y: 0, width: 0.68, height: 0.90)])
        let palette = try await makeMaker(personDetector: crowded).createReferencePreview(photoURL: path, hint: nil)
        XCTAssertTrue(palette.referenceUsesPalette)
        let paletteBytes = try XCTUnwrap(crowded.checked.last)
        let paletteImage = try XCTUnwrap(CIImage(data: paletteBytes))
        XCTAssertEqual(paletteImage.extent.size, CGSize(width: 240, height: 80))
        XCTAssertEqual(crowded.checked.count, 2)

        MockRoomURLProtocol.reset { _ in
            XCTFail("A failed recheck must never trigger an upload")
            return .json(500, [:])
        }
        let failed = ReferencePersonDetector(remainingPerson: true)
        do {
            _ = try await makeMaker(personDetector: failed).createReferencePreview(photoURL: path, hint: nil)
            XCTFail("Expected the photo privacy check to reject this reference")
        } catch { XCTAssertEqual(error as? RoomMakerError, .referencePrivacy) }
        XCTAssertEqual(failed.checked.count, 2)
        XCTAssertTrue(MockRoomURLProtocol.requests.isEmpty)
    }

    func testExteriorScreenErrorsKeepPhotoWordingAndProviderFailuresDistinct() async throws {
        let photo = sampleRoom.appending(path: "beauty.jpg")
        for (status, code, expected) in [
            (422, "photo_rejected", RoomMakerError.photoUnusable("")),
            (422, "policy_refused", .policyRefused("")),
            (502, "network_error", .serviceUnavailable),
        ] {
            MockRoomURLProtocol.reset { _ in
                .json(status, ["error": code, "roomsRemaining": 3, "refunded": true])
            }
            let maker = makeMaker()
            do {
                _ = try await maker.createPreview(photoURL: photo, hint: "casa de campo de lujo estilo colonial con este fondo")
                XCTFail("Expected the server to reject the request")
            } catch {
                XCTAssertEqual((error as? RoomRequestFailure)?.reason, expected)
                XCTAssertEqual((error as? RoomRequestFailure)?.refunded, true)
                XCTAssertEqual(maker.lastKnownRoomsRemaining, 3)
            }
        }
    }

    func testLocalRefineScreensBeforePostingAndKeepsOriginal() async throws {
        let png = tinyPngBase64
        let room = roomsDir.appending(path: "old")
        try fm.copyItem(at: sampleRoom, to: room)
        let original = try Data(contentsOf: room.appending(path: "beauty.jpg"))
        MockRoomURLProtocol.reset { req in
            if req.method == "GET" { return .json(200, ["roomIds": []]) }
            XCTAssertEqual(req.url.path, "/api/rooms/refine")
            let body = try XCTUnwrap(req.jsonBody)
            XCTAssertEqual(body["sourceRoomId"] as? String, "old")
            let prepared = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(body["sourceDayBase64"] as? String)))
            XCTAssertLessThanOrEqual(prepared.count, RemoteRoomMaker.maxPhotoBytes)
            XCTAssertNotNil(CIImage(data: prepared))
            XCTAssertEqual(body["sourceDayMimeType"] as? String, "image/jpeg")
            XCTAssertEqual(body["localPersonCheckPassed"] as? Bool, true)
            return .json(200, ["sessionId": "s", "previewId": "p", "previewImageBase64": png])
        }
        do {
            let blocked = makeMaker(personDetector: StubPersonDetector(result: true))
            _ = try await blocked.createEditPreview(sourceRoomURL: room, prompt: "Daylight")
            XCTFail("Person in local Refine source")
        } catch { XCTAssertEqual(error as? RoomMakerError, .personInPhoto("")) }
        XCTAssertTrue(MockRoomURLProtocol.requests.allSatisfy { $0.method == "GET" && $0.body == nil })
        let maker = makeMaker()
        XCTAssertEqual(maker.configuration.sessionConfiguration.timeoutIntervalForRequest, 120)
        _ = try await maker.createEditPreview(sourceRoomURL: room, prompt: "Daylight")
        XCTAssertEqual(try Data(contentsOf: room.appending(path: "beauty.jpg")), original)
    }

    private func stubLibrary(zip: Data, url: String = "https://api.littleset.test/api/rooms/cloud/download?expires=9999999999999&sig=fixture",
                             expiredFirst: Bool = false) {
        let token = testToken
        MockRoomURLProtocol.reset { req in
            XCTAssertEqual(req.headers["Authorization"], "Bearer \(token)")
            XCTAssertEqual(req.method, "GET")
            if req.url.path == "/api/rooms" { return .json(200, ["roomIds": ["cloud"]]) }
            XCTAssertEqual(req.url.path, "/api/rooms/cloud/download")
            if req.url.query == nil {
                return .json(200, ["roomId": "cloud", "bundleUrl": url, "expiresAt": 9_999_999_999_999])
            }
            XCTAssertEqual(req.url.absoluteString, url)
            if expiredFirst && MockRoomURLProtocol.requests.count == 3 { return .json(403, ["error": "invalid_download"]) }
            return .binary(200, zip)
        }
    }

    func testLibraryReconcilesMissingRoomsAndRefreshesExpiredTicket() async throws {
        let local = roomsDir.appending(path: "local")
        try fm.copyItem(at: sampleRoom, to: local)
        stubLibrary(zip: try makeSampleRoomZip(), expiredFirst: true)
        let maker = makeMaker()
        let added = try await maker.syncLibrary()
        XCTAssertEqual(added.map(\.lastPathComponent), ["cloud"])
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 5)
        let repeated = try await maker.syncLibrary()
        XCTAssertTrue(repeated.isEmpty)
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 6)
        let rooms = RoomCatalog.discover(bundled: nil, user: roomsDir, development: nil, packaged: true)
        XCTAssertEqual(rooms.map(\.id), ["cloud", "local"])
        let cloud = try XCTUnwrap(rooms.first)
        XCTAssertTrue(cloud.isUserOwned)
        XCTAssertEqual(cloud.name, "Desk")
        XCTAssertEqual(cloud.detail, "Daylight")
        XCTAssertEqual(RoomCatalog.beautyURL(in: added[0])?.lastPathComponent, "beauty.png")
        XCTAssertNotNil(RoomCatalog.picture(for: cloud))
    }

    func testBundleOriginMismatchAndRelativeTicketsNeverReceiveRequests() async throws {
        for url in ["https://cdn.example.test/room", "https://api.littleset.test:8443/room",
                    "http://api.littleset.test/room", "/room", "https://user@api.littleset.test/room"] {
            stubLibrary(zip: Data(), url: url)
            do {
                _ = try await makeMaker().syncLibrary()
                XCTFail("Untrusted ticket")
            } catch { XCTAssertEqual(error as? RoomMakerError, .generationFailed("")) }
            XCTAssertEqual(MockRoomURLProtocol.requests.count, 2)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: roomsDir.path).isEmpty)
        }
    }

    func testRejectsTraversalAbsolutePathsAndSymlinksBeforeInstall() async throws {
        for bad in ["../escape", "/absolute", "link"] {
            let zip = try makeSampleRoomZip(wrappedFolder: "wrapped", malicious: bad)
            stubLibrary(zip: zip)
            do {
                _ = try await makeMaker().syncLibrary()
                XCTFail("Unsafe archive installed")
            } catch { XCTAssertEqual(error as? RoomMakerError, .generationFailed("")) }
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: roomsDir.path).isEmpty)
        }
    }

    func testDualDeletePreservesLocalRoomUntilCloudDeletionConfirmed() async throws {
        let maker = makeMaker()
        for code in [503, 404, 200] {
            let local = roomsDir.appending(path: "room-\(code)")
            try fm.copyItem(at: sampleRoom, to: local)
            let room = try XCTUnwrap(RoomCatalog.discover(bundled: nil, user: roomsDir, development: nil,
                                                          packaged: true).first { $0.id == "room-\(code)" })
            MockRoomURLProtocol.reset { req in
                XCTAssertEqual(req.method, "DELETE")
                XCTAssertEqual(req.url.path, "/api/rooms/room-\(code)")
                XCTAssertNil(req.body)
                XCTAssertTrue(FileManager.default.fileExists(atPath: local.path))
                return .json(code, ["deleted": code == 200])
            }
            do {
                try await maker.deleteRoom(room)
                XCTAssertNotEqual(code, 503)
            } catch { XCTAssertEqual(code, 503) }
            XCTAssertEqual(fm.fileExists(atPath: local.path), code == 503)
        }
    }

    func testJobExpiryUsesLibraryAndDoesNotRepeatBuild() async throws {
        let zip = try makeSampleRoomZip()
        MockRoomURLProtocol.reset { req in
            switch req.url.path {
            case "/api/rooms/build":
                XCTAssertEqual(req.jsonBody?["displayName"] as? String, String(repeating: "x", count: 80))
                return .json(202, ["jobId": "opaque", "pollUrl": "/api/rooms/jobs/recovered?poll=1",
                                   "cancelUrl": "/api/rooms/jobs/recovered/cancel"])
            case "/api/rooms/jobs/recovered":
                XCTAssertEqual(req.url.query, "poll=1")
                return .json(404, ["error": "job_not_found"])
            case "/api/rooms": return .json(200, ["roomIds": ["saved"]])
            case "/api/rooms/saved/download":
                if req.url.query != nil { return .binary(200, zip) }
                return .json(200, ["roomId": "saved", "expiresAt": 9_999_999_999_999,
                                   "bundleUrl": "https://api.littleset.test/api/rooms/saved/download?expires=9999999999999&sig=fixture"])
            default: XCTFail("Unexpected request"); return .json(500, [:])
            }
        }
        do {
            _ = try await makeMaker().buildRoom(sessionId: "s", previewId: "p",
                                                displayName: String(repeating: "x", count: 80)) { _ in }
            XCTFail("Cannot attribute recovered IDs to an expired job")
        } catch { XCTAssertEqual(error as? RoomMakerError, .jobExpired) }
        XCTAssertNotNil(RoomCatalog.room(at: roomsDir.appending(path: "saved")))
        XCTAssertEqual(MockRoomURLProtocol.requests.filter { $0.method == "POST" }.count, 1)
    }

    func testContractErrorsAndRetryAfter() async throws {
        let cases: [(Int, String, RoomMakerError)] = [
            (400, "missing_fields", .generationFailed("")), (401, "token_invalid", .signInRequired),
            (402, "no_rooms_remaining", .upgradeRequired), (403, "preview_access_denied", .accessDenied),
            (404, "session_not_found", .notFound), (409, "session_not_open", .conflict), (410, "session_expired", .expired),
            (413, "room_too_large", .roomTooLarge), (422, "person_detected", .personInPhoto("")),
            (429, "rate_limited", .retryAfter(42)), (499, "cancelled", .cancelled),
            (500, "internal_error", .serviceUnavailable), (502, "network_error", .serviceUnavailable),
            (503, "daily_spend_cap_reached", .serviceUnavailable)
        ]
        for (code, reason, expected) in cases {
            MockRoomURLProtocol.reset { _ in
                var response = MockRoomURLProtocol.StubResponse.json(code, ["error": reason])
                response.headers = ["Retry-After": "42"]
                return response
            }
            do {
                _ = try await makeMaker().fetchBalance()
                XCTFail("Expected HTTP failure")
            } catch { XCTAssertEqual(error as? RoomMakerError, expected) }
        }
    }

    func testSignedDownloadRetriesOnceOn401WithoutChangingTicket() async throws {
        let zip = try makeSampleRoomZip()
        let ticket = "https://api.littleset.test/api/rooms/saved/download?expires=9999999999999&sig=a%2Fb"
        let maker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase, roomsDirectory: roomsDir,
            accountState: { .init(plan: .pro(email: nil, confidence: .purchased), signedPlanToken: "initial") },
            roomToken: { rejected in rejected == nil ? "initial" : "renewed" },
            sessionConfiguration: makeSessionConfig()
        ))
        MockRoomURLProtocol.reset { request in
            if request.url.path == "/api/rooms" { return .json(200, ["roomIds": ["saved"]]) }
            if request.url.query == nil {
                return .json(200, ["roomId": "saved", "expiresAt": 9_999_999_999_999, "bundleUrl": ticket])
            }
            XCTAssertEqual(request.url.absoluteString, ticket)
            if request.headers["Authorization"] == "Bearer initial" { return .json(401, ["error": "token_invalid"]) }
            XCTAssertEqual(request.headers["Authorization"], "Bearer renewed")
            return .binary(200, zip)
        }
        let rooms = try await maker.syncLibrary()
        XCTAssertEqual(rooms.map(\.lastPathComponent), ["saved"])
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 4)
    }

    func testExplicitCancelUsesServerRefundAndConflict() async throws {
        let maker = makeMaker()
        MockRoomURLProtocol.reset { request in
            XCTAssertEqual(request.url.path, "/api/rooms/jobs/pending/cancel")
            XCTAssertEqual(request.method, "POST")
            XCTAssertNil(request.body)
            return .json(200, ["jobId": "pending", "status": "cancelled", "refunded": true, "roomsRemaining": 4])
        }
        let reply = try await maker.cancelBuild(jobId: "pending")
        XCTAssertTrue(reply.refunded)
        XCTAssertEqual(reply.roomsRemaining, 4)
        MockRoomURLProtocol.reset { _ in .json(409, ["error": "already_completed"]) }
        do {
            _ = try await maker.cancelBuild(jobId: "complete")
            XCTFail("Completed rooms cannot be refunded by cancelling")
        } catch { XCTAssertEqual(error as? RoomMakerError, .conflict) }
        XCTAssertEqual(maker.lastKnownRoomsRemaining, 4)
    }

    func testRejectsForeignJobURLsBeforePollingOrCancelling() async throws {
        for key in ["pollUrl", "cancelUrl"] {
            MockRoomURLProtocol.reset { req in
                XCTAssertEqual(req.url.path, "/api/rooms/build")
                return .json(202, ["jobId": "opaque", key: "https://other.example.test/job"])
            }
            do {
                _ = try await makeMaker().buildRoom(sessionId: "session", previewId: "id") { _ in }
                XCTFail("Invalid job URL")
            } catch { XCTAssertEqual(error as? RoomMakerError, .generationFailed("")) }
            XCTAssertEqual(MockRoomURLProtocol.requests.count, 1)
        }
    }

    func testSignedOutAccountGetsSignInBeforeNetwork() async throws {
        let maker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase, roomsDirectory: roomsDir,
            accountState: { .init(plan: .anonymousFree, signedPlanToken: nil) },
            sessionConfiguration: makeSessionConfig()
        ))
        do {
            _ = try await maker.createPreview(prompt: "Garden")
            XCTFail("Sign in is required")
        } catch { XCTAssertEqual(error as? RoomMakerError, .signInRequired) }
        XCTAssertTrue(MockRoomURLProtocol.requests.isEmpty)
    }
}
