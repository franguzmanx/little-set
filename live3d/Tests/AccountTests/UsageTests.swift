import Foundation
import Testing
@testable import LittleSetAccount

@Suite struct UsageTests {
    let sent = Box<[URLRequest]>([])
    let defaults: UserDefaults

    init() {
        let name = "usage-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
    }

    func reporter(active: Bool = true) -> UsageReporter {
        UsageReporter(endpoint: URL(string: "https://example.com/api/app-event")!, defaults: defaults, active: active,
                      context: ["app": "0.1.0"]) { [sent] request in sent.current.append(request) }
    }

    func body(_ request: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
    }

    @Test func sendsTheEventWithARandomIDAndTheContext() {
        let r = reporter()
        r.record("room_picked", ["room": "oak"])
        r.record("buy_clicked")
        #expect(sent.current.count == 2)
        let first = body(sent.current[0]), second = body(sent.current[1])
        #expect(first["event"] as? String == "room_picked")
        #expect(first["props"] as? [String: String] == ["app": "0.1.0", "room": "oak"])
        #expect(UUID(uuidString: first["id"] as? String ?? "") != nil)
        #expect(first["id"] as? String == second["id"] as? String)
        #expect(Set(first.keys) == ["event", "id", "props"])
        #expect(sent.current[0].httpMethod == "POST")
    }

    @Test func anUnknownEventNeverLeaves() {
        reporter().record("frame", ["pixels": "…"])
        #expect(sent.current.isEmpty)
    }

    @Test func nothingLeavesADevelopmentBuild() {
        let r = reporter(active: false)
        r.recordOpened(); r.record("room_picked"); r.recordOncePerLaunch("call_camera_on")
        #expect(sent.current.isEmpty)
        #expect(defaults.string(forKey: UsageReporter.Key.id) == nil)
    }

    @Test func offSendsNothingAndForgetsTheID() {
        let r = reporter()
        r.record("buy_clicked")
        let old = body(sent.current[0])["id"] as? String
        r.isOn = false
        r.record("buy_clicked"); r.record("call_intent")
        #expect(r.recordOpened() == nil)
        r.recordPreviewReady(elapsed: 2, cameraElapsed: 1, first: true)
        #expect(sent.current.count == 1)
        #expect(defaults.string(forKey: UsageReporter.Key.id) == nil)
        r.isOn = true
        r.record("buy_clicked")
        #expect(body(sent.current[1])["id"] as? String != old)
    }

    @Test func firstOpenIsMarkedOnce() {
        reporter().recordOpened()
        reporter().recordOpened()
        let firsts = sent.current.map { (body($0)["props"] as? [String: String])?["first"] }
        #expect(firsts == ["yes", "no"])
    }

    @Test func previewUsesTheFirstOpenFlagAndCountsOncePerLaunch() throws {
        let firstLaunch = reporter()
        let first = try #require(firstLaunch.recordOpened())
        firstLaunch.recordPreviewReady(elapsed: 1.25, cameraElapsed: 0.5, first: first)
        firstLaunch.recordPreviewReady(elapsed: 2, cameraElapsed: 1.25, first: first)
        firstLaunch.record("call_intent")
        let secondLaunch = reporter()
        let returning = try #require(secondLaunch.recordOpened())
        secondLaunch.recordPreviewReady(elapsed: 0.75, cameraElapsed: 0.25, first: returning)

        let events = sent.current.map(body)
        #expect(events.compactMap { $0["event"] as? String } == [
            "app_opened", "preview_ready", "call_intent", "app_opened", "preview_ready",
        ])
        let previews = events.filter { $0["event"] as? String == "preview_ready" }
        #expect(previews.compactMap { $0["props"] as? [String: String] } == [
            ["app": "0.1.0", "elapsed_ms": "1250", "camera_ms": "500", "first": "yes"],
            ["app": "0.1.0", "elapsed_ms": "750", "camera_ms": "250", "first": "no"],
        ])
        #expect(Set(events.compactMap { $0["id"] as? String }).count == 1)
    }

    @Test func theCallCameraCountsOncePerLaunch() {
        let r = reporter()
        r.recordOncePerLaunch("call_camera_on"); r.recordOncePerLaunch("call_camera_on")
        #expect(sent.current.count == 1)
    }

    @Test func longValuesAreCut() {
        reporter().record("room_picked", ["room": String(repeating: "a", count: 500)])
        #expect((body(sent.current[0])["props"] as? [String: String])?["room"]?.count == 64)
    }
}
