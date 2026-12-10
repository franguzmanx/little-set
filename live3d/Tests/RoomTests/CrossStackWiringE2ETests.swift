import Foundation
import XCTest
@testable import LiveSplat
import LittleSetAccount

/// Stdio bridge process wrapper: spawns the opt-in Room Server bridge with ZERO TCP ports
/// and ZERO HTTP servers, exchanging newline-delimited JSON over pipes.
private final class StdioBridgeClient: @unchecked Sendable {
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let lock = NSLock()
    private var readBuffer = Data()

    init(bridgeScriptPath: String, sampleRoomPath: String) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["bun", bridgeScriptPath]
        var env = ProcessInfo.processInfo.environment
        env["LITTLESET_SAMPLE_ROOM_DIR"] = sampleRoomPath
        process.environment = env
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        try process.run()
    }

    func send(_ payload: [String: Any]) throws -> [String: Any] {
        try lock.withLock {
            let data = try JSONSerialization.data(withJSONObject: payload)
            var line = data
            line.append(0x0A)
            stdinPipe.fileHandleForWriting.write(line)

            while true {
                if let nl = readBuffer.firstIndex(of: 0x0A) {
                    let frame = readBuffer.subdata(in: 0..<nl)
                    readBuffer.removeSubrange(0...nl)
                    guard let obj = try JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
                        throw NSError(domain: "StdioBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Non-object JSON line"])
                    }
                    return obj
                }
                let chunk = stdoutPipe.fileHandleForReading.availableData
                if chunk.isEmpty {
                    throw NSError(domain: "StdioBridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Bridge EOF"])
                }
                readBuffer.append(chunk)
            }
        }
    }

    func shutdown() {
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }
}

/// URLProtocol that forwards every HTTP URLRequest directly into the in-process Bun stdio bridge
/// (no TCP port, no HTTP server).
private final class BridgeRoomURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var bridge: StdioBridgeClient?
    nonisolated(unsafe) static var requestCount: Int = 0

    static func install(_ client: StdioBridgeClient?) {
        lock.withLock {
            bridge = client
            requestCount = 0
        }
    }

    static var totalRequests: Int {
        lock.withLock { requestCount }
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

        let currentBridge: StdioBridgeClient? = Self.lock.withLock {
            Self.requestCount += 1
            return Self.bridge
        }
        guard let currentBridge, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        let reqObj: [String: Any] = [
            "type": "http",
            "method": request.httpMethod ?? "GET",
            "path": url.path,
            "headers": request.allHTTPHeaderFields ?? [:],
            "bodyBase64": body?.base64EncodedString() ?? "",
        ]

        do {
            let reply = try currentBridge.send(reqObj)
            let status = (reply["status"] as? Int) ?? 500
            let bodyObj = reply["body"] ?? [:]
            let responseData = try JSONSerialization.data(withJSONObject: bodyObj)
            let http = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: responseData)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private struct E2EEmptyPhotoDetector: LocalPhotoPersonDetector {
    func containsPerson(in imageData: Data) throws -> Bool { false }
}

final class CrossStackWiringE2ETests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var roomsDir: URL!
    private var sampleRoom: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("examples/sample-room")
    }
    private let apiBase = URL(string: "https://littleset.e2e.local")!

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("cross-stack-e2e-\(UUID().uuidString)", isDirectory: true)
        roomsDir = base.appendingPathComponent("Rooms", isDirectory: true)
        try fm.createDirectory(at: roomsDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        BridgeRoomURLProtocol.install(nil)
        try? fm.removeItem(at: base)
    }

    private func makeSessionConfig() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [BridgeRoomURLProtocol.self]
        return cfg
    }

    func testFullCrossStackPreviewBuildRefundCancelFreeZeroAndStripePackReplay() async throws {
        guard let bridgePath = ProcessInfo.processInfo.environment["LITTLESET_E2E_BRIDGE"],
              !bridgePath.isEmpty,
              fm.fileExists(atPath: bridgePath) else {
            throw XCTSkip("Set LITTLESET_E2E_BRIDGE to run cross-stack Swift <-> TypeScript Room Server E2E verification.")
        }

        let bridge = try StdioBridgeClient(bridgeScriptPath: bridgePath, sampleRoomPath: sampleRoom.path)
        defer { bridge.shutdown() }
        BridgeRoomURLProtocol.install(bridge)

        let initResp = try bridge.send(["type": "init"])
        XCTAssertEqual(initResp["ok"] as? Bool, true)
        let paidToken = try XCTUnwrap(initResp["paidToken"] as? String)
        let freeToken = try XCTUnwrap(initResp["freeToken"] as? String)
        XCTAssertEqual(initResp["pipelineProfile"] as? String, "reduced")
        XCTAssertEqual(initResp["includeGreyBalls"] as? Bool, false)
        XCTAssertEqual(initResp["extendSize"] as? String, "2K")
        XCTAssertEqual(initResp["nightSize"] as? String, "2K")
        XCTAssertEqual(initResp["segSize"] as? String, "1K")
        XCTAssertEqual(initResp["depthSize"] as? String, "1K")
        XCTAssertEqual(initResp["normalsSize"] as? String, "1K")
        print("[E2E] CONFIG PASS: profile=reduced includeGreyBalls=false day/night=2K aux=1K spend=US$0.00")

        let paidMaker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: {
                RemoteRoomAccountState(
                    plan: .pro(email: "paid@example.com", confidence: .purchased),
                    signedPlanToken: paidToken,
                    roomsRemaining: nil
                )
            },
            sessionConfiguration: makeSessionConfig(),
            personDetector: E2EEmptyPhotoDetector(),
            pollInterval: .milliseconds(15),
            maxPollAttempts: 80
        ))

        // Initial balance check: paid user starts with 3 included rooms.
        let initialBalance = try await paidMaker.fetchBalance()
        XCTAssertEqual(initialBalance.roomsRemaining, 3)
        XCTAssertEqual(initialBalance.packs.count, 2)
        print("[E2E] BALANCE PASS: initial roomsRemaining=\(initialBalance.roomsRemaining) packs=\(initialBalance.packs.map { "\($0.label) (US$\($0.priceUsd))" }.joined(separator: ", "))")

        // PATH 1: Preview (words) reserves 1 room (3 -> 2) and returns preview image.
        let p1 = try await paidMaker.createPreview(prompt: "warm walnut study with bookshelf and soft desk lamp")
        XCTAssertEqual(p1.previewsUsed, 1)
        XCTAssertEqual(p1.maxPreviews, 5)
        XCTAssertEqual(p1.roomsRemaining, 2)
        XCTAssertFalse(p1.latestPreview.imageData.isEmpty)
        print("[E2E] PATH 1 (preview) PASS: session=\(p1.sessionId) preview=\(p1.latestPreview.previewId) previewsUsed=\(p1.previewsUsed)/\(p1.maxPreviews) roomsRemaining=\(p1.roomsRemaining ?? -1)")

        // PATH 2: Re-roll previews 2, 3, 4; then PATH 3a typed still-edit (preview 5); then 6th blocked by preview_cap_reached.
        let p2 = try await paidMaker.rerollPreview(sessionId: p1.sessionId)
        XCTAssertEqual(p2.previewsUsed, 2)
        let p3 = try await paidMaker.rerollPreview(sessionId: p1.sessionId)
        XCTAssertEqual(p3.previewsUsed, 3)
        let p4 = try await paidMaker.rerollPreview(sessionId: p1.sessionId)
        XCTAssertEqual(p4.previewsUsed, 4)

        // PATH 3a: Typed still-edit on preview 4 (uses preview slot 5 of 5).
        let p5 = try await paidMaker.editPreview(
            sessionId: p1.sessionId,
            basePreviewId: p4.latestPreview.previewId,
            editPrompt: "warmer brass lamp and framed art on the left wall"
        )
        XCTAssertEqual(p5.previewsUsed, 5)
        XCTAssertEqual(p5.previewsRemaining, 0)
        print("[E2E] PATH 3a (preview still-edit) PASS: preview=\(p5.latestPreview.previewId) previewsUsed=\(p5.previewsUsed)/\(p5.maxPreviews)")

        // 6th preview must be blocked with previewLimitReached and 0 extra Gateway calls.
        let callsBeforeCap = (try bridge.send(["type": "control", "action": "stats"])["gatewayCalls"] as? Int) ?? -1
        do {
            _ = try await paidMaker.rerollPreview(sessionId: p1.sessionId)
            XCTFail("Expected previewLimitReached on 6th preview")
        } catch let err as RoomMakerError {
            XCTAssertEqual(err, .previewLimitReached(used: 5, max: 5))
        }
        let callsAfterCap = (try bridge.send(["type": "control", "action": "stats"])["gatewayCalls"] as? Int) ?? -1
        XCTAssertEqual(callsBeforeCap, callsAfterCap, "Blocked 6th preview must trigger 0 Gateway calls")
        print("[E2E] PATH 2 (re-roll + cap at 5) PASS: 6th attempt blocked with preview_cap_reached (0 extra Gateway calls)")

        // PATH 4: Build confirmed preview (Room #1) -> polls progress -> unpacks valid room pack -> RoomCatalog loads it.
        let built1 = try await paidMaker.buildRoom(
            sessionId: p1.sessionId,
            previewId: p5.latestPreview.previewId,
            displayName: "Walnut Study"
        ) { _ in }
        XCTAssertTrue(built1.chargesCredit)
        XCTAssertNotNil(RoomCatalog.room(at: built1.directory), "Unpacked room must pass RoomCatalog validation")
        XCTAssertTrue(fm.fileExists(atPath: built1.directory.appendingPathComponent("roomgen/normals_fused.png").path))
        XCTAssertTrue(fm.fileExists(atPath: built1.directory.appendingPathComponent("roomgen/seg_classes.png").path))
        let balAfterBuild1 = try await paidMaker.fetchBalance()
        XCTAssertEqual(balAfterBuild1.roomsRemaining, 2)
        print("[E2E] PATH 4 (build ok) PASS: room=\(built1.directory.lastPathComponent) RoomCatalog=valid roomsRemaining=\(balAfterBuild1.roomsRemaining)")

        // PATH 5: Build fail refunds atomically (balance 2 -> reserve 1 -> fail -> refunded back to 2).
        _ = try bridge.send(["type": "control", "action": "failNextBuild", "count": 1])
        let failPrev = try await paidMaker.createPreview(prompt: "nordic oak loft with tall window")
        XCTAssertEqual(failPrev.roomsRemaining, 1)
        do {
            _ = try await paidMaker.buildRoom(sessionId: failPrev.sessionId, previewId: failPrev.latestPreview.previewId) { _ in }
            XCTFail("Expected simulated Gateway failure")
        } catch let err as RoomMakerError {
            XCTAssertFalse(err.chargesCredit)
        }
        let balAfterFail = try await paidMaker.fetchBalance()
        XCTAssertEqual(balAfterFail.roomsRemaining, 2, "Failed build must atomically refund the reserved room")
        print("[E2E] PATH 5 (build fail refunds) PASS: roomsRemaining restored to \(balAfterFail.roomsRemaining)")

        // PATH 6: Cancel in-flight build refunds atomically (balance 2 -> reserve 1 -> cancel -> refunded back to 2).
        _ = try bridge.send(["type": "control", "action": "delayNextBuild", "ms": 250])
        let cancelPrev = try await paidMaker.createPreview(prompt: "minimal concrete gallery studio")
        XCTAssertEqual(cancelPrev.roomsRemaining, 1)
        let cancelTask = Task {
            try await paidMaker.buildRoom(sessionId: cancelPrev.sessionId, previewId: cancelPrev.latestPreview.previewId) { _ in }
        }
        try await Task.sleep(for: .milliseconds(60))
        paidMaker.cancelCurrentJob()
        paidMaker.cancelCurrentJob() // idempotent double cancel
        do {
            _ = try await cancelTask.value
            XCTFail("Expected RoomMakerError.cancelled")
        } catch let err as RoomMakerError {
            XCTAssertEqual(err, .cancelled)
        }
        try await Task.sleep(for: .milliseconds(80))
        _ = try bridge.send(["type": "control", "action": "clearFaults"])
        let balAfterCancel = try await paidMaker.fetchBalance()
        XCTAssertEqual(balAfterCancel.roomsRemaining, 2, "Cancelled build must atomically refund the reserved room")
        print("[E2E] PATH 6 (cancel + refund) PASS: idempotent cancel restored roomsRemaining to \(balAfterCancel.roomsRemaining)")

        // PATH 3b: Edit an existing built room (Room #2) -> costs 1 room (2 -> 1), produces separate valid room.
        let editedRoom = try await paidMaker.editRoom(sourceRoomURL: built1.directory, prompt: "add indoor olive tree by the window") { _ in }
        XCTAssertNotEqual(editedRoom.directory.lastPathComponent, built1.directory.lastPathComponent)
        XCTAssertNotNil(RoomCatalog.room(at: editedRoom.directory))
        let balAfterEdit = try await paidMaker.fetchBalance()
        XCTAssertEqual(balAfterEdit.roomsRemaining, 1)
        print("[E2E] PATH 3b (edit built room) PASS: source=\(built1.directory.lastPathComponent) new=\(editedRoom.directory.lastPathComponent) roomsRemaining=\(balAfterEdit.roomsRemaining)")

        // PATH 7: Free account blocked locally AND on server with 0 Gateway calls.
        let callsBeforeFree = (try bridge.send(["type": "control", "action": "stats"])["gatewayCalls"] as? Int) ?? -1
        let httpBeforeFree = BridgeRoomURLProtocol.totalRequests
        let freeMaker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: {
                RemoteRoomAccountState(plan: .free(email: "free@example.com"), signedPlanToken: freeToken, roomsRemaining: 0)
            },
            sessionConfiguration: makeSessionConfig(),
            personDetector: E2EEmptyPhotoDetector(),
            pollInterval: .milliseconds(15)
        ))
        do {
            _ = try await freeMaker.createPreview(prompt: "free account attempt")
            XCTFail("Expected local upgradeRequired for free plan")
        } catch let err as RoomMakerError {
            XCTAssertEqual(err, .upgradeRequired)
        }
        XCTAssertEqual(BridgeRoomURLProtocol.totalRequests, httpBeforeFree, "Local free guard must make 0 HTTP calls")

        // Also test server-side enforcement directly with a real signed free Ed25519 token.
        let freeServerReply = try bridge.send([
            "type": "http",
            "method": "POST",
            "path": "/api/rooms/preview",
            "headers": ["Authorization": "Bearer \(freeToken)"],
            "bodyBase64": try JSONSerialization.data(withJSONObject: ["kind": "words", "prompt": "direct free probe"]).base64EncodedString(),
        ])
        XCTAssertEqual(freeServerReply["status"] as? Int, 402)
        let freeBody = freeServerReply["body"] as? [String: Any]
        XCTAssertEqual(freeBody?["error"] as? String, "paid_plan_required")
        let callsAfterFree = (try bridge.send(["type": "control", "action": "stats"])["gatewayCalls"] as? Int) ?? -1
        XCTAssertEqual(callsBeforeFree, callsAfterFree, "Free account must trigger 0 Gateway calls")
        print("[E2E] PATH 7 (free blocked with 0 calls) PASS: local=0 HTTP calls, server=402 paid_plan_required, gatewayCallsDelta=0")

        // PATH 8: Build Room #3 so counter hits 0, then 4th attempt is refused with 0 Gateway calls and pack options.
        let built3 = try await paidMaker.createRoom(prompt: "bright architectural studio with travertine shelf") { _ in }
        XCTAssertNotNil(RoomCatalog.room(at: built3.directory))
        let balZero = try await paidMaker.fetchBalance()
        XCTAssertEqual(balZero.roomsRemaining, 0)

        // Probe server directly with a fresh maker (no local zero cache) to verify server 402 no_rooms_remaining + packs + 0 Gateway calls.
        let freshZeroMaker = RemoteRoomMaker(configuration: .init(
            apiBase: apiBase,
            roomsDirectory: roomsDir,
            accountState: {
                RemoteRoomAccountState(
                    plan: .pro(email: "paid@example.com", confidence: .purchased),
                    signedPlanToken: paidToken,
                    roomsRemaining: nil
                )
            },
            sessionConfiguration: makeSessionConfig(),
            personDetector: E2EEmptyPhotoDetector(),
            pollInterval: .milliseconds(15)
        ))
        let callsBeforeZero = (try bridge.send(["type": "control", "action": "stats"])["gatewayCalls"] as? Int) ?? -1
        do {
            _ = try await freshZeroMaker.createPreview(prompt: "fourth room when counter is zero")
            XCTFail("Expected upgradeRequired when counter hits 0")
        } catch let err as RoomMakerError {
            XCTAssertEqual(err, .upgradeRequired)
        }
        let callsAfterZero = (try bridge.send(["type": "control", "action": "stats"])["gatewayCalls"] as? Int) ?? -1
        XCTAssertEqual(callsBeforeZero, callsAfterZero, "0-room rejection must trigger 0 Gateway calls")
        XCTAssertEqual(freshZeroMaker.lastKnownRoomsRemaining, 0)
        XCTAssertEqual(freshZeroMaker.lastKnownPacks.count, 2)
        XCTAssertEqual(freshZeroMaker.lastKnownPacks[0].label, "5 more rooms")
        XCTAssertEqual(freshZeroMaker.lastKnownPacks[1].label, "15 more rooms")
        print("[E2E] PATH 8 (counter hits 0) PASS: server=402 no_rooms_remaining gatewayCallsDelta=0 packs=[\(freshZeroMaker.lastKnownPacks.map { "\($0.label) US$\($0.priceUsd)" }.joined(separator: ", "))]")

        // PATH 9 (Stripe pack_5 purchase + idempotent webhook replay): 0 -> 5 on first delivery, replay stays 5 (NOT 10).
        let pack5PriceId = try XCTUnwrap(initResp["pack5PriceId"] as? String)
        let pack5ProductId = try XCTUnwrap(initResp["pack5ProductId"] as? String)
        let mainPriceId = try XCTUnwrap(initResp["mainPriceId"] as? String)
        let mainProductId = try XCTUnwrap(initResp["mainProductId"] as? String)

        let checkoutCheck = try bridge.send(["type": "control", "action": "stripeCheckoutParams", "packId": "pack_5"])
        let checkoutParams = try XCTUnwrap(checkoutCheck["params"] as? [String: Any])
        let lineItems = try XCTUnwrap(checkoutParams["line_items"] as? [[String: Any]])
        XCTAssertEqual(lineItems.first?["price"] as? String, pack5PriceId)

        let pack5WebhookEvent: [String: Any] = [
            "id": "evt_e2e_pack5_001",
            "type": "checkout.session.completed",
            "data": [
                "object": [
                    "id": "cs_e2e_pack5_001",
                    "client_reference_id": "user_e2e_paid",
                    "payment_status": "paid",
                    "status": "complete",
                    "metadata": [
                        "kind": "rooms_pack",
                        "rooms": "5",
                        "userId": "user_e2e_paid",
                    ],
                    "line_items": [
                        "data": [[
                            "price": [
                                "id": pack5PriceId,
                                "metadata": ["kind": "rooms_pack", "rooms": "5"],
                                "product": [
                                    "id": pack5ProductId,
                                    "metadata": ["kind": "rooms_pack", "rooms": "5"],
                                ],
                            ],
                        ]],
                    ],
                ],
            ],
        ]

        // First webhook delivery: 0 -> 5 rooms
        let wh1 = try bridge.send(["type": "control", "action": "stripeWebhook", "event": pack5WebhookEvent])
        let res1 = try XCTUnwrap(wh1["result"] as? [String: Any])
        XCTAssertEqual(res1["handled"] as? Bool, true)
        XCTAssertEqual(res1["granted"] as? Bool, true)
        XCTAssertEqual(res1["roomsAdded"] as? Int, 5)
        XCTAssertEqual(res1["roomsRemaining"] as? Int, 5)

        // Exact webhook replay (same event.id AND same checkout session id): MUST stay 5, NOT 10!
        let whReplay = try bridge.send(["type": "control", "action": "stripeWebhook", "event": pack5WebhookEvent])
        let resReplay = try XCTUnwrap(whReplay["result"] as? [String: Any])
        XCTAssertEqual(resReplay["handled"] as? Bool, true)
        XCTAssertEqual(resReplay["granted"] as? Bool, false)
        XCTAssertEqual(resReplay["roomsAdded"] as? Int, 0)
        XCTAssertEqual(resReplay["roomsRemaining"] as? Int, 5)

        // Existing US$29.95 main app checkout event must be ignored cleanly.
        let mainAppEvent: [String: Any] = [
            "id": "evt_e2e_main_app_2995",
            "type": "checkout.session.completed",
            "data": [
                "object": [
                    "id": "cs_e2e_main_app_2995",
                    "client_reference_id": "user_e2e_paid",
                    "payment_status": "paid",
                    "status": "complete",
                    "metadata": ["userId": "user_e2e_paid"],
                    "line_items": [
                        "data": [[
                            "price": [
                                "id": mainPriceId,
                                "product": ["id": mainProductId],
                            ],
                        ]],
                    ],
                ],
            ],
        ]
        let whMain = try bridge.send(["type": "control", "action": "stripeWebhook", "event": mainAppEvent])
        let resMain = try XCTUnwrap(whMain["result"] as? [String: Any])
        XCTAssertEqual(resMain["handled"] as? Bool, false)

        // Confirm from Swift RemoteRoomMaker via GET /api/rooms/balance that balance is exactly 5 (NOT 10)!
        let balAfterPack = try await paidMaker.fetchBalance()
        XCTAssertEqual(balAfterPack.roomsRemaining, 5)
        print("[E2E] PATH 9 (Stripe pack_5 + idempotent webhook replay) PASS: 0 -> 5 on first delivery, replay stayed 5 (not 10), Swift GET /api/rooms/balance confirmed roomsRemaining=5")
        print("[E2E] ALL 9 CROSS-STACK PATHS PASSED (ZERO TCP ports, ZERO HTTP servers, Spend: US$0.00)")
    }
}
