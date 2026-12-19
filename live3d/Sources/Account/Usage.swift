// Anonymous counts of how the app is used: opened, camera allowed, room picked, call camera on, buy, sign-in.
// Rules it enforces:
//  1. Only the event names in `events` leave the Mac, each with short text values. Nothing from the camera, the microphone,
//     the screen or the account goes out, and there is no call that could carry it.
//  2. The id is a random number made on this Mac. It is not the account, the Mac's serial or anything read from the system.
//  3. Off in Settings means nothing is sent, and the id is deleted.
//  4. Nothing waits for the network, and a failed send is dropped. No queue on disk, no retry.
import Foundation

public final class UsageReporter: @unchecked Sendable {
    public static let events: Set<String> = [
        "app_opened", "camera_permission", "preview_ready", "room_picked", "call_intent",
        "call_camera_on", "buy_clicked", "signed_in",
        "app_error", "app_crash"
    ]
    enum Key {
        static let on = "shareUsage"
        static let id = "usageID"
        static let opened = "usageOpenedBefore"
    }

    private let endpoint: URL
    private let defaults: UserDefaults
    private let active: Bool                     // false in development builds, tests and capture modes: nothing is ever sent
    private let context: [String: String]        // the same for every event: app version, macOS version
    private let send: @Sendable (URLRequest) -> Void
    private let lock = NSLock()
    private var sentThisLaunch: Set<String> = []
    private var sentErrors: Set<String> = []

    public init(endpoint: URL, defaults: UserDefaults = .standard, active: Bool, context: [String: String] = [:],
                send: @escaping @Sendable (URLRequest) -> Void = UsageReporter.post) {
        self.endpoint = endpoint; self.defaults = defaults; self.active = active; self.context = context; self.send = send
    }

    /// The switch in Settings. On until the person turns it off.
    public var isOn: Bool {
        get { defaults.object(forKey: Key.on) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Key.on)
            if !newValue { defaults.removeObject(forKey: Key.id) }
        }
    }

    public func record(_ event: String, _ values: [String: String] = [:]) {
        guard active, isOn, Self.events.contains(event) else { return }
        var props = context
        for (k, v) in values {
            let limit = k == "detail" ? 400 : 64
            props[k] = String(v.prefix(limit))
        }
        let body: [String: Any] = ["event": event, "id": installID(), "props": props]
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return }
        var request = URLRequest(url: endpoint, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        send(request)
    }

    /// Report a structured runtime error once per error code per launch (sanitized, never PII or video).
    public func recordError(code: String, detail: String = "", camera: String? = nil) {
        let key = String(code.prefix(64))
        let allow = lock.withLock { () -> Bool in
            guard sentErrors.count < 12 else { return false }
            return sentErrors.insert(key).inserted
        }
        guard allow else { return }
        var vals: [String: String] = ["code": key]
        let clean = Self.sanitize(detail)
        if !clean.isEmpty { vals["detail"] = clean }
        if let camera, !camera.isEmpty { vals["camera"] = camera }
        record("app_error", vals)
    }

    /// Report a native crash or hang summary from a previous session.
    public func recordCrash(code: String, detail: String) {
        let key = String(code.prefix(64))
        var vals: [String: String] = ["code": key]
        let clean = Self.sanitize(detail)
        if !clean.isEmpty { vals["detail"] = clean }
        record("app_crash", vals)
    }

    /// Strip home paths and bearer/secret tokens before any diagnostic text leaves the Mac.
    public static func sanitize(_ text: String) -> String {
        var s = text
        if let re = try? NSRegularExpression(pattern: #"\/Users\/[^\/\s]+"#) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "~")
        }
        if let re = try? NSRegularExpression(pattern: #"Bearer\s+[A-Za-z0-9._~+/-]+=*"#, options: [.caseInsensitive]) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "Bearer [redacted]")
        }
        if let re = try? NSRegularExpression(pattern: #"(token|secret|key|password)\s*[:=]\s*\S+"#, options: [.caseInsensitive]) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1=[redacted]")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Send user-initiated feedback (plus optional sanitized diagnostic log) to /api/app-feedback.
    /// Runs even if automatic usage reporting is off, because the user explicitly pressed Send.
    public func sendFeedback(message: String, contact: String? = nil, logs: String? = nil,
                             extra: [String: String] = [:]) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var body: [String: Any] = [
            "id": installID(),
            "message": String(trimmed.prefix(2000))
        ]
        for (k, v) in context { body[k] = v }
        for (k, v) in extra where !v.isEmpty { body[k] = String(v.prefix(64)) }
        if let contact {
            let c = contact.trimmingCharacters(in: .whitespacesAndNewlines)
            if !c.isEmpty { body["contact"] = String(c.prefix(120)) }
        }
        if let logs {
            let cleanLogs = Self.sanitize(logs)
            if !cleanLogs.isEmpty { body["logs"] = String(cleanLogs.suffix(8000)) }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return false }
        let feedbackURL = endpoint.deletingLastPathComponent().appendingPathComponent("app-feedback")
        var request = URLRequest(url: feedbackURL, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        do {
            let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200...299).contains(http.statusCode)
        } catch {
            return false
        }
    }

    /// For something that repeats while the app runs (the call camera connects on every call): counted once per launch.
    public func recordOncePerLaunch(_ event: String, _ values: [String: String] = [:]) {
        guard lock.withLock({ sentThisLaunch.insert(event).inserted }) else { return }
        record(event, values)
    }

    /// The app started. `first` is "yes" only the first time on this Mac.
    @discardableResult
    public func recordOpened() -> Bool? {
        guard active, isOn else { return nil }
        let before = defaults.bool(forKey: Key.opened)
        defaults.set(true, forKey: Key.opened)
        record("app_opened", ["first": before ? "no" : "yes"])
        return !before
    }

    public func recordPreviewReady(elapsed: TimeInterval, cameraElapsed: TimeInterval, first: Bool) {
        recordOncePerLaunch("preview_ready", [
            "elapsed_ms": String(Int(elapsed * 1000)),
            "camera_ms": String(Int(cameraElapsed * 1000)),
            "first": first ? "yes" : "no",
        ])
    }

    private func installID() -> String {
        lock.withLock {
            if let id = defaults.string(forKey: Key.id) { return id }
            let id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: Key.id)
            return id
        }
    }

    public static let post: @Sendable (URLRequest) -> Void = { request in
        URLSession(configuration: .ephemeral).dataTask(with: request).resume()
    }
}
