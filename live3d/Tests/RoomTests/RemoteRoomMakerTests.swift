import Foundation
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
                headerFields: ["Content-Type": reply.contentType, "Cache-Control": "no-store"]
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
        creditsRemaining: Int? = 3,
        personDetector: any LocalPhotoPersonDetector = StubPersonDetector(result: false),
        pollInterval: Duration = .milliseconds(10),
        onCreditsUpdated: (@Sendable (Int) -> Void)? = nil
    ) -> RemoteRoomMaker {
        let resolvedToken = token ?? testToken
        let state = RemoteRoomAccountState(plan: plan, signedPlanToken: resolvedToken, creditsRemaining: creditsRemaining)
        return RemoteRoomMaker(configuration: .init(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: { state },
            sessionConfiguration: makeSessionConfig(),
            personDetector: personDetector,
            pollInterval: pollInterval,
            maxPollAttempts: 40,
            onCreditsUpdated: onCreditsUpdated
        ))
    }

    private func makeSampleRoomZip(wrappedFolder: String = "rg-remote-room") throws -> Data {
        let stage = base.appendingPathComponent("zip-stage-\(UUID().uuidString)", isDirectory: true)
        let folder = stage.appendingPathComponent(wrappedFolder, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try fm.copyItem(at: sampleRoom, to: folder)
        let zipURL = base.appendingPathComponent("room-\(UUID().uuidString).zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--keepParent", folder.path, zipURL.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        return try Data(contentsOf: zipURL)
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
            let maker = makeMaker(plan: freePlan, token: "free-token", creditsRemaining: 0)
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

    func testPaidAccountWithZeroCreditsIsBlockedLocallyWithZeroHTTPCalls() async throws {
        let maker = makeMaker(plan: .pro(email: "paid@example.com", confidence: .purchased), creditsRemaining: 0)
        do {
            _ = try await maker.createRoom(prompt: "bright studio", progress: { _ in })
            XCTFail("Expected upgradeRequired when creditsRemaining == 0")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .upgradeRequired)
        }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 0, "0 credits must be blocked locally with 0 HTTP calls")
    }

    func testMissingSignedPlanTokenIsBlockedLocallyWithZeroHTTPCalls() async throws {
        let state = RemoteRoomAccountState(plan: .pro(email: "paid@example.com", confidence: .purchased), signedPlanToken: nil, creditsRemaining: 3)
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

    // MARK: 2. Bearer token, generate, polling, bundle unpack

    func testWordsGenerationSendsBearerTokenPollsProgressAndUnpacksBundle() async throws {
        let zipData = try makeSampleRoomZip(wrappedFolder: "oak-custom")
        let pollLock = NSLock()
        nonisolated(unsafe) var pollCount = 0
        let bundleURL = "https://cdn.storage.test/bundles/job-101.zip"

        MockRoomURLProtocol.reset { req in
            if req.method == "POST" && req.url.path == "/api/rooms/generate" {
                return .json(202, [
                    "jobId": "job-101",
                    "status": "queued",
                    "creditsRemaining": 2,
                ])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-101" {
                let n = pollLock.withLock { () -> Int in pollCount += 1; return pollCount }
                if n == 1 {
                    return .json(200, ["jobId": "job-101", "status": "running", "stage": "day", "fraction": 0.35])
                }
                if n == 2 {
                    return .json(200, ["jobId": "job-101", "status": "running", "stage": "lighting", "fraction": 0.72])
                }
                return .json(200, [
                    "jobId": "job-101",
                    "status": "completed",
                    "stage": "pack",
                    "fraction": 1.0,
                    "roomId": "oak-custom-101",
                    "bundleUrl": bundleURL,
                    "chargesCredit": true,
                    "creditsRemaining": 2,
                ])
            }
            if req.method == "GET" && req.url.absoluteString == bundleURL {
                return .binary(200, zipData)
            }
            return .json(404, ["error": "not_found"])
        }

        let stageLock = NSLock()
        nonisolated(unsafe) var stages: [RoomCreationStage] = []
        nonisolated(unsafe) var updatedCredits: Int?
        let maker = makeMaker(onCreditsUpdated: { c in stageLock.withLock { updatedCredits = c } })

        let result = try await maker.createRoom(prompt: "warm oak studio with plants") { update in
            if let stage = update.stage {
                stageLock.withLock { stages.append(stage) }
            }
        }

        XCTAssertTrue(result.chargesCredit)
        XCTAssertEqual(result.directory.lastPathComponent, "oak-custom-101")
        XCTAssertTrue(RoomCatalog.owns(result.directory, under: roomsDir))
        XCTAssertNotNil(RoomCatalog.room(at: result.directory))
        XCTAssertEqual(stageLock.withLock { updatedCredits }, 2)
        XCTAssertEqual(maker.lastKnownCreditsRemaining, 2)

        let seenStages = stageLock.withLock { stages }
        XCTAssertTrue(seenStages.contains(.checking))
        XCTAssertTrue(seenStages.contains(.designing))
        XCTAssertTrue(seenStages.contains(.lighting))
        XCTAssertTrue(seenStages.contains(.finishing))

        let requests = MockRoomURLProtocol.requests
        let genReq = try XCTUnwrap(requests.first { $0.url.path == "/api/rooms/generate" })
        XCTAssertEqual(genReq.method, "POST")
        XCTAssertEqual(genReq.headers["Authorization"], "Bearer \(testToken)")
        let genJSON = try XCTUnwrap(genReq.jsonBody)
        XCTAssertEqual(genJSON["mode"] as? String, "words")
        XCTAssertEqual(genJSON["prompt"] as? String, "warm oak studio with plants")
        XCTAssertNil(genJSON["photoBase64"])
        XCTAssertNil(genJSON["baseRoomId"])

        let pollReqs = requests.filter { $0.url.path == "/api/rooms/jobs/job-101" }
        XCTAssertEqual(pollReqs.count, 3)
        for p in pollReqs {
            XCTAssertEqual(p.method, "GET")
            XCTAssertEqual(p.headers["Authorization"], "Bearer \(testToken)")
        }

        let dlReq = try XCTUnwrap(requests.first { $0.url.absoluteString == bundleURL })
        XCTAssertNil(dlReq.headers["Authorization"], "Bearer token must never be forwarded to third-party storage hosts")
    }

    func testPhotoAndEditModesSendExpectedPayloads() async throws {
        let zipData = try makeSampleRoomZip(wrappedFolder: "photo-room")
        MockRoomURLProtocol.reset { req in
            if req.method == "POST" && req.url.path == "/api/rooms/generate" {
                return .json(200, ["jobId": "job-mode", "status": "queued", "creditsRemaining": 1])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-mode" {
                return .json(200, [
                    "jobId": "job-mode",
                    "status": "completed",
                    "roomId": "mode-room",
                    "bundleUrl": "https://api.littleset.test/bundles/job-mode.zip",
                    "chargesCredit": true,
                ])
            }
            if req.method == "GET" && req.url.path == "/bundles/job-mode.zip" {
                return .binary(200, zipData)
            }
            return .json(404, [:])
        }

        let maker = makeMaker(personDetector: StubPersonDetector(result: false))
        let photoURL = sampleRoom.appendingPathComponent("beauty.jpg")
        let created = try await maker.createRoom(photoURL: photoURL, hint: "warmer lamp", progress: { _ in })
        XCTAssertNotNil(RoomCatalog.room(at: created.directory))

        let photoGen = try XCTUnwrap(MockRoomURLProtocol.requests.first { $0.url.path == "/api/rooms/generate" })
        let photoJSON = try XCTUnwrap(photoGen.jsonBody)
        XCTAssertEqual(photoJSON["mode"] as? String, "photo")
        XCTAssertEqual(photoJSON["prompt"] as? String, "warmer lamp")
        let b64 = try XCTUnwrap(photoJSON["photoBase64"] as? String)
        XCTAssertFalse(b64.isEmpty)
        XCTAssertNotNil(Data(base64Encoded: b64))

        let edited = try await maker.editRoom(sourceRoomURL: created.directory, prompt: "add a plant", progress: { _ in })
        XCTAssertNotNil(RoomCatalog.room(at: edited.directory))
        XCTAssertNotEqual(edited.directory.lastPathComponent, created.directory.lastPathComponent, "Edit saves a separate copy")

        let editGen = try XCTUnwrap(MockRoomURLProtocol.requests.last { $0.url.path == "/api/rooms/generate" })
        let editJSON = try XCTUnwrap(editGen.jsonBody)
        XCTAssertEqual(editJSON["mode"] as? String, "edit")
        XCTAssertEqual(editJSON["prompt"] as? String, "add a plant")
        XCTAssertEqual(editJSON["baseRoomId"] as? String, created.directory.lastPathComponent)
    }

    // MARK: 3. Cancel triggers POST /api/rooms/jobs/<jobId>/cancel

    func testCancelSendsCancelEndpointWithBearerToken() async throws {
        let cancelCalled = expectation(description: "POST /api/rooms/jobs/job-cancel-9/cancel called")
        let pollReached = expectation(description: "first poll reached")
        let onceLock = NSLock()
        nonisolated(unsafe) var fulfilledPoll = false
        nonisolated(unsafe) var fulfilledCancel = false

        MockRoomURLProtocol.reset { req in
            if req.method == "POST" && req.url.path == "/api/rooms/generate" {
                return .json(202, ["jobId": "job-cancel-9", "status": "queued", "creditsRemaining": 2])
            }
            if req.method == "GET" && req.url.path == "/api/rooms/jobs/job-cancel-9" {
                let shouldFulfill = onceLock.withLock { () -> Bool in
                    if !fulfilledPoll { fulfilledPoll = true; return true }
                    return false
                }
                if shouldFulfill { pollReached.fulfill() }
                return .json(200, ["jobId": "job-cancel-9", "status": "running", "stage": "day", "fraction": 0.2])
            }
            if req.method == "POST" && req.url.path == "/api/rooms/jobs/job-cancel-9/cancel" {
                let shouldFulfill = onceLock.withLock { () -> Bool in
                    if !fulfilledCancel { fulfilledCancel = true; return true }
                    return false
                }
                if shouldFulfill { cancelCalled.fulfill() }
                return .json(200, ["status": "cancelled", "refunded": true])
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

        let cancelReqs = MockRoomURLProtocol.requests.filter { $0.url.path == "/api/rooms/jobs/job-cancel-9/cancel" }
        XCTAssertEqual(cancelReqs.count, 1)
        XCTAssertEqual(cancelReqs.first?.method, "POST")
        XCTAssertEqual(cancelReqs.first?.headers["Authorization"], "Bearer \(testToken)")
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

    func testHTTP402MapsToUpgradeRequiredAndCachesZeroCredits() async throws {
        MockRoomURLProtocol.reset { _ in .json(402, ["error": "insufficient_credits"]) }
        let maker = makeMaker(creditsRemaining: nil)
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

        // Follow-up call with same token is now guarded locally with 0 additional HTTP calls.
        do {
            _ = try await maker.createRoom(prompt: "second try", progress: { _ in })
            XCTFail("Expected local upgradeRequired after 402")
        } catch let error as RoomMakerError {
            XCTAssertEqual(error, .upgradeRequired)
        }
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 1, "Second call after 402 should hit local 0-credit guard")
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
            accountState: { .init(plan: .anonymousFree, signedPlanToken: nil, creditsRemaining: 0) },
            sessionConfiguration: makeSessionConfig()
        )
        let shipping = RoomMakerFactory.makeDefault(environment: [:], configURL: missingConfig, remote: remoteConfig)
        XCTAssertTrue(shipping is RemoteRoomMaker)

        let devConfig = base.appendingPathComponent("roomgen-dev.json")
        try JSONEncoder().encode(["executable": "/usr/bin/true", "rooms_dir": roomsDir.path]).write(to: devConfig)
        let localDev = RoomMakerFactory.makeDefault(environment: [:], configURL: devConfig, remote: remoteConfig)
        XCTAssertTrue(localDev is LocalScriptRoomMaker)
    }

    @MainActor func testAppUIModelWithRemoteRoomMakerBlocksPersonPhotoWithoutVariantPickerOrNetwork() async throws {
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
            readCatalog: { RoomCatalog.discover(bundled: self.bundledDir, user: self.roomsDir, development: nil, packaged: true) }
        )
        ui.openComposer(.create)
        ui.submitRoom(prompt: "", photo: .file(sampleRoom.appendingPathComponent("beauty.jpg")))
        let deadline = ContinuousClock.now + .seconds(4)
        while ui.creationNotice == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ui.creationNotice?.cause, .person)
        XCTAssertNil(ui.variantPicker)
        XCTAssertNil(ui.credits.pending)
        XCTAssertEqual(MockRoomURLProtocol.requests.count, 0)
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
        for filename in ["RemoteRoomMaker.swift", "RoomMaker.swift"] {
            let content = try String(contentsOf: sourcesDir.appendingPathComponent(filename), encoding: .utf8)
            XCTAssertFalse(content.contains("/Users/"), "\(filename) must not contain hardcoded /Users/ paths")
            XCTAssertFalse(content.contains("\u{2014}"), "\(filename) must not contain em-dashes")
            for (pattern, label) in secretPatterns {
                XCTAssertNil(content.range(of: pattern, options: .regularExpression), "\(filename) must not contain \(label)")
            }
        }
    }
}
