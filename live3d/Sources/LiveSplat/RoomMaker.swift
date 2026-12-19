import CoreImage
import Darwin
import Foundation
import Observation

/// The four stages the owner sees while a room is made. roomgen reports finer stages (README.md of tools/roomgen: validate, day,
/// extend, night, glass, balls, pack, check); they fold into these, so the wait pill changes a few times, calmly.
enum RoomCreationStage: String, Sendable, Equatable, CaseIterable, Comparable {
    case checking, designing, lighting, finishing

    static func < (a: Self, b: Self) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }

    init?(roomgen stage: String) {
        switch stage {
        case "validate", "person_check", "queued": self = .checking
        case "day", "extend", "beauty": self = .designing
        case "night", "glass", "balls", "lighting", "depth", "seg", "depth_normals": self = .lighting
        case "pack", "check", "check_room", "package": self = .finishing
        default: return nil
        }
    }

    func label(editing: Bool) -> String {
        L10n.t(editing && self == .designing ? "maker.stage.changing" : "maker.stage.\(rawValue)")
    }
}

struct RoomCreationProgress: Sendable, Equatable {
    var stage: RoomCreationStage? = nil
    let fraction: Double?
}

struct CreatedRoomResult: Sendable {
    let directory: URL
    let chargesCredit: Bool
}

enum RoomMakerError: Error, LocalizedError, Equatable {
    case personInPhoto(String), policyRefused(String), promptTooLong(maxCharacters: Int), emptyPrompt
    case networkUnavailable(String), cancelled, generationFailed(String), noCreditsRemaining, comingSoon
    case photoUnusable(String), unsupportedPhoto, referencePrivacy
    case upgradeRequired, signInRequired, rateLimited
    case previewLimitReached(used: Int, max: Int)
    case payloadTooLarge, roomTooLarge, accessDenied, expiredTicket, notFound, conflict, expired, jobExpired
    case retryAfter(Int), serviceUnavailable, incompleteVariants, previewRejected, previewInProgress

    var chargesCredit: Bool { false }
    var errorDescription: String? {
        switch self {
        case .personInPhoto: return L10n.t("maker.person")
        case .policyRefused: return L10n.t("maker.policy")
        case .promptTooLong(let limit): return L10n.f("maker.long", limit)
        case .emptyPrompt: return L10n.t("maker.empty")
        case .networkUnavailable: return L10n.t("maker.network")
        case .cancelled: return L10n.t("maker.cancelled")
        case .generationFailed: return L10n.t("maker.failed")
        case .noCreditsRemaining: return L10n.t("maker.exhausted")
        case .comingSoon: return L10n.t("maker.soon")
        case .incompleteVariants: return L10n.t("maker.preview.incomplete")
        case .previewRejected: return L10n.t("maker.preview.rejected")
        case .photoUnusable: return L10n.t("maker.photoBad")
        case .unsupportedPhoto: return L10n.t("maker.photoTypes")
        case .referencePrivacy: return L10n.t("maker.reference.privacy")
        case .upgradeRequired: return L10n.t("maker.upgrade")
        case .signInRequired: return L10n.t("maker.signIn")
        case .rateLimited: return L10n.t("maker.rateLimit")
        case .serviceUnavailable: return L10n.t("maker.serviceUnavailable")
        case .previewInProgress: return L10n.t("maker.preview.processing")
        case .retryAfter(let seconds): return L10n.f("maker.retryAfter", seconds)
        case .payloadTooLarge: return L10n.t("maker.photoLimit")
        case .roomTooLarge: return L10n.t("maker.roomLimit")
        case .accessDenied: return L10n.t("maker.accessDenied")
        case .expiredTicket, .notFound, .expired: return L10n.t("maker.expired")
        case .conflict: return L10n.t("maker.conflict")
        case .jobExpired: return L10n.t("maker.jobExpired")
        case .previewLimitReached(let used, let max): return L10n.f("maker.previewLimit", used, max)
        }
    }

    /// roomgen's error codes (tools/roomgen README.md). gate_failed also covers a photo that cannot be used; its message says so.
    static func roomgen(code: String?, message: String?) -> RoomMakerError {
        switch code {
        case "person_detected": return .personInPhoto("")
        case "policy_refused": return .policyRefused("")
        case "network_error": return .networkUnavailable("")
        case "prompt_too_long": return .promptTooLong(maxCharacters: 500)
        case "cancelled": return .cancelled
        case "gate_failed":
            let text = (message ?? "").lowercased()
            return text.contains("photo") || text.contains("camera") ? .photoUnusable("") : .generationFailed("")
        default: return .generationFailed("")
        }
    }
}

typealias RoomProgressHandler = @Sendable (RoomCreationProgress) -> Void
typealias VariantHandler = @Sendable (RoomVariant) -> Void

protocol RoomMaker: Sendable {
    /// True when "Use a photo" uses the two-step variant picker before building; false for single-job remote photo creation.
    var supportsPhotoVariants: Bool { get }
    func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult
    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult
    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult
    /// "Use a photo": step 1 makes the improved versions to pick from, step 2 builds the picked one (or the photo as it is).
    func generateVariants(photoURL: URL, hint: String?, onVariant: @escaping VariantHandler, progress: @escaping RoomProgressHandler) async throws -> VariantManifest
    func buildVariant(id: String, sessionDir: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult
    /// Delete a versions session that the owner closed without choosing (it holds a cleaned copy of the photo).
    func discardVariants(sessionDir: String)
    func cancelCurrentJob()
}

extension RoomMaker {
    var supportsPhotoVariants: Bool { true }
}

struct ComingSoonRoomMaker: RoomMaker {
    func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult { throw RoomMakerError.comingSoon }
    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult { throw RoomMakerError.comingSoon }
    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult { throw RoomMakerError.comingSoon }
    func generateVariants(photoURL: URL, hint: String?, onVariant: @escaping VariantHandler, progress: @escaping RoomProgressHandler) async throws -> VariantManifest { throw RoomMakerError.comingSoon }
    func buildVariant(id: String, sessionDir: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult { throw RoomMakerError.comingSoon }
    func discardVariants(sessionDir: String) {}
    func cancelCurrentJob() {}
}

// MARK: Diagnostics

/// Where room making writes its diagnostics: live.log, unless a test listens instead. Every failure writes its cause (L019).
enum RoomMakerLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sink: (@Sendable (String) -> Void)?

    static func write(_ line: String) {
        let listener = lock.withLock { sink }
        if let listener { listener(line) } else { logLine(line) }
    }

    /// Tests only: send lines here instead of live.log. nil goes back to live.log.
    static func redirect(_ listener: (@Sendable (String) -> Void)?) { lock.withLock { sink = listener } }
}

/// Takes secrets out of text before it is written to a log: bearer headers, key=value secrets, known token shapes, long opaque
/// strings, and the exact values given (the token file's contents, secret-looking environment values). The home folder becomes ~.
enum SecretScrubber {
    static let redacted = "[redacted]"
    private static let rules: [(NSRegularExpression, String)] = [
        (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=\-]+"#, "Bearer " + redacted),
        (#"(?i)\b([A-Za-z0-9_\-]*(?:authorization|api[_\-]?key|apikey|access[_\-]?token|refresh[_\-]?token|token|secret|password|passwd|credential)s?)(["']?\s*[:=]\s*["']?)[^\s"',;}\]]+"#, "$1$2" + redacted),
        (#"\beyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+"#, redacted),
        (#"\b(?:sk|pk|rk)[-_](?:live[-_]|test[-_]|proj[-_]|ant[-_])?[A-Za-z0-9_\-]{12,}"#, redacted),
        (#"\b(?:gh[pousr]_|github_pat_|xox[abprs]-|AKIA|AIza)[A-Za-z0-9_\-]{10,}"#, redacted),
        (#"\b[A-Za-z0-9+_\-]{40,}={0,2}"#, redacted),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    static func scrub(_ text: String, secrets: [String] = [], home: String = NSHomeDirectory()) -> String {
        var out = text
        for secret in secrets.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where secret.count >= 6 {
            out = out.replacingOccurrences(of: secret, with: redacted)
        }
        for (rule, template) in rules {
            out = rule.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        if home.count > 1 { out = out.replacingOccurrences(of: home, with: "~") }
        return out
    }

    /// Values of the process environment whose names look secret, so a script that prints its environment leaks nothing.
    static func secretValues(in environment: [String: String]) -> [String] {
        environment.compactMap { key, value in
            key.range(of: "TOKEN|SECRET|PASSWORD|API_?KEY|_KEY$|CREDENTIAL|AUTH", options: [.regularExpression, .caseInsensitive]) != nil ? value : nil
        }
    }
}

/// The last lines a child process wrote to stderr, bounded by lines and bytes. Drained on its own queue so a chatty child can never
/// block on a full pipe while stdout is read.
final class StderrTail: @unchecked Sendable {
    let maxLines: Int, maxBytes: Int
    private let lock = NSLock()
    private var data = Data()
    private let finished = DispatchSemaphore(value: 0)

    init(maxLines: Int = 20, maxBytes: Int = 4096) { self.maxLines = maxLines; self.maxBytes = maxBytes }

    func drain(_ handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async {
            while true {
                let bytes = handle.availableData
                if bytes.isEmpty { break }
                self.append(bytes)
            }
            self.finished.signal()
        }
    }

    func append(_ bytes: Data) {
        lock.withLock {
            data.append(bytes)
            if data.count > maxBytes * 2 { data = Data(data.suffix(maxBytes)) }
        }
    }

    /// Wait for the end of the stream (the child exited), at most `timeout`.
    func wait(timeout: TimeInterval = 2) { _ = finished.wait(timeout: .now() + timeout) }

    var lines: [String] {
        let text = lock.withLock { String(decoding: data.suffix(maxBytes), as: UTF8.self) }
        return Array(text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(maxLines))
    }
}

// MARK: Variant picker types

/// One version of the owner's room from `roomgen new --photo P --variants` (a `variant` line, or `original` in the done line).
/// A version that failed the architectural identity gate has no picture and is never shown.
struct RoomVariant: Equatable, Sendable, Identifiable {
    let id: String
    let kind: String
    let title: String
    let subtitle: String
    let imagePath: String?
    let thumbPath: String?
    let identityScore: Double?
    let retried: Bool
    let passedGate: Bool

    /// The ids `roomgen new --variant` accepts, in the order the picker shows them ("Keep it as it is" last).
    static let buildableIDs = ["best_day", "makeover", "study", "original"]
    static let originalID = "original"

    /// Shown only when it passed the gate and roomgen wrote its picture.
    var pickable: Bool { passedGate && !(thumbPath ?? imagePath ?? "").isEmpty && Self.buildableIDs.contains(id) }

    static func parse(_ json: [String: Any]) -> RoomVariant? {
        guard let id = json["id"] as? String, !id.isEmpty else { return nil }
        let kind = json["kind"] as? String ?? id
        return RoomVariant(id: id, kind: kind, title: json["title"] as? String ?? id, subtitle: json["subtitle"] as? String ?? "",
                           imagePath: json["image_path"] as? String, thumbPath: json["thumb_path"] as? String,
                           identityScore: (json["identity_score"] as? NSNumber)?.doubleValue,
                           retried: json["retried"] as? Bool ?? false,
                           passedGate: json["passed_gate"] as? Bool ?? false)
    }

    /// Picker order: best day, makeover, study, then the photo as it is.
    static func ordered(_ variants: [RoomVariant]) -> [RoomVariant] {
        variants.sorted { (buildableIDs.firstIndex(of: $0.id) ?? .max) < (buildableIDs.firstIndex(of: $1.id) ?? .max) }
    }
}

/// The `done` line of a `--variants` run (`"mode": "variants"`).
struct VariantManifest: Equatable, Sendable {
    let sessionDir: String
    let aspect: String
    let original: RoomVariant
    let variants: [RoomVariant]
    let chargeCredit: Bool
    let calls: Int
    let costUSD: Double
    let seconds: Double

    /// What the picker shows: every version that passed the gate, then "Keep it as it is" (always offered).
    var tiles: [RoomVariant] { RoomVariant.ordered(variants.filter(\.pickable)) + [original] }
}

/// One JSON line of `roomgen --json-progress` (tools/roomgen README.md).
enum RoomgenEvent: Equatable {
    case progress(stage: String?, fraction: Double?, message: String?)
    case done(roomDir: String, chargeCredit: Bool, calls: Int?, seconds: Double?)
    case error(code: String?, message: String?)
    case variant(RoomVariant)
    case variantsDone(VariantManifest)

    static func parse(_ line: Data) -> RoomgenEvent? {
        guard let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        switch json["event"] as? String {
        case "progress":
            return .progress(stage: json["stage"] as? String, fraction: (json["fraction"] as? Double).map { min(1, max(0, $0)) },
                             message: json["message"] as? String)
        case "done":
            if json["mode"] as? String == "variants" { return parseVariantsDone(json) }
            guard let path = json["room_dir"] as? String, let charge = json["charge_credit"] as? Bool else { return nil }
            return .done(roomDir: path, chargeCredit: charge, calls: json["calls"] as? Int, seconds: json["seconds"] as? Double)
        case "error":
            return .error(code: json["code"] as? String, message: json["message"] as? String)
        case "variant":
            guard let v = RoomVariant.parse(json) else { return nil }
            return .variant(v)
        default: return nil
        }
    }

    private static func parseVariantsDone(_ json: [String: Any]) -> RoomgenEvent? {
        guard let sessionDir = json["session_dir"] as? String,
              let originalJSON = json["original"] as? [String: Any],
              let original = RoomVariant.parse(originalJSON),
              let variantsJSON = json["variants"] as? [[String: Any]]
        else { return nil }
        guard original.id == RoomVariant.originalID, !sessionDir.isEmpty else { return nil }
        let variants = variantsJSON.compactMap(RoomVariant.parse)
        return .variantsDone(VariantManifest(
            sessionDir: sessionDir, aspect: json["aspect"] as? String ?? "4:5",
            original: original, variants: variants,
            chargeCredit: json["charge_credit"] as? Bool ?? false,
            calls: json["calls"] as? Int ?? 0, costUSD: (json["cost_usd"] as? NSNumber)?.doubleValue ?? 0,
            seconds: (json["seconds"] as? NSNumber)?.doubleValue ?? 0))
    }
}

// MARK: Local generator

struct RoomGeneratorConfiguration: Decodable, Sendable {
    let executable: String
    var python: String?
    var token_file: String?
    var rooms_dir: String?

    var output: URL { rooms_dir.map(Self.url) ?? RoomCatalog.userRoomsURL }
    static func url(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
}

enum RoomMakerFactory {
    static var configFile: URL {
        RoomCatalog.userRoomsURL.deletingLastPathComponent().appendingPathComponent("roomgen-dev.json")
    }

    static func makeDefault(environment: [String: String] = ProcessInfo.processInfo.environment,
                            configURL: URL = configFile,
                            remote: RemoteRoomMaker.Configuration? = nil,
                            infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> any RoomMaker {
        if let path = environment["LITTLESET_ROOMGEN"], !path.isEmpty {
            return LocalScriptRoomMaker(configuration: .init(executable: path, python: environment["LITTLESET_ROOMGEN_PYTHON"],
                                                              rooms_dir: environment["LITTLESET_ROOMGEN_ROOMS_DIR"]))
        }
        let explicitRemote = !(environment["LITTLESET_ROOMS_API"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !((infoDictionary?["LittleSetRoomsAPIBaseURL"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if explicitRemote, let remote {
            return RemoteRoomMaker(configuration: remote)
        }
        if let data = try? Data(contentsOf: configURL),
           let configuration = try? JSONDecoder().decode(RoomGeneratorConfiguration.self, from: data),
           !configuration.executable.isEmpty {
            return LocalScriptRoomMaker(configuration: configuration)
        }
        if let remote {
            return RemoteRoomMaker(configuration: remote)
        }
        return ComingSoonRoomMaker()
    }
}

final class LocalScriptRoomMaker: RoomMaker, @unchecked Sendable {
    let configuration: RoomGeneratorConfiguration
    private let lock = NSLock()
    private var active: Process?
    private var activeStart = Date()

    init(configuration: RoomGeneratorConfiguration) { self.configuration = configuration }

    private func checked(_ prompt: String) throws -> String {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw RoomMakerError.emptyPrompt }
        guard prompt.count <= 500 else { throw RoomMakerError.promptTooLong(maxCharacters: 500) }
        if text.range(of: #"\b(?:pornographic|pornography|sexually explicit|nike logo|logo de nike)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            throw RoomMakerError.policyRefused("")
        }
        return text
    }

    func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let text = try checked(prompt)
        return try await run(["new", "--prompt", text, "--out", configuration.output.path], kind: "new from words (\(text.count) chars)", progress: progress)
    }

    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        var args = ["new", "--photo", photoURL.path, "--out", configuration.output.path]
        if let hint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args += ["--prompt", try checked(hint)] }
        return try await run(args, kind: "new from a photo", progress: progress)
    }

    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let text = try checked(prompt)
        return try await run(["edit", sourceRoomURL.path, "--prompt", text, "--out", configuration.output.path],
                             kind: "edit \(sourceRoomURL.lastPathComponent) (\(text.count) chars)", progress: progress)
    }

    func cancelCurrentJob() {
        lock.withLock {
            if let active, active.isRunning {
                RoomMakerLog.write(String(format: "room maker: cancel requested after %.1f s, stopping roomgen (pid %d)", Date().timeIntervalSince(activeStart), active.processIdentifier))
                active.terminate()
            }
            active = nil
        }
    }

    /// The token file's contents and secret-looking environment values, so none of them can reach live.log.
    private func secrets(_ environment: [String: String]) -> [String] {
        var values = SecretScrubber.secretValues(in: environment)
        if let file = configuration.token_file, let token = try? String(contentsOf: RoomGeneratorConfiguration.url(file), encoding: .utf8) {
            values.append(token)
        }
        return values
    }

    private func run(_ args: [String], kind: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let output = configuration.output
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? [])
        let created: Created = try await launch(args, kind: kind, progress: progress, finish: { created, elapsed in
            "done \(created.room.directory.lastPathComponent) in \(elapsed)" + (created.calls.map { ", \($0) gateway calls" } ?? "")
        }) { event in
            guard case .done(let path, let charge, let calls, _) = event else { return nil }
            let url = URL(fileURLWithPath: path, relativeTo: output.appendingPathComponent("", isDirectory: true)).standardizedFileURL
            guard RoomCatalog.owns(url, under: output), !existing.contains(url.lastPathComponent), RoomCatalog.room(at: url) != nil else {
                return .failure(.init(error: .generationFailed(""), code: "bad_room",
                                      message: "roomgen reported \(url.lastPathComponent) but it is not a new, complete room in the rooms folder"))
            }
            return .success(Created(room: CreatedRoomResult(directory: url, chargesCredit: charge), calls: calls))
        }
        return created.room
    }

    struct Failure: Error { let error: RoomMakerError, code: String, message: String? }
    struct Created: Sendable { let room: CreatedRoomResult, calls: Int? }

    /// Runs roomgen with `--json-progress` and turns its JSON lines into a result. `progress` and `error` lines are handled here;
    /// `decide` reads every other line and returns a result for the line that ends the run (nil: keep reading).
    private func launch<T: Sendable>(_ args: [String], kind: String, progress: @escaping RoomProgressHandler,
                                     finish: @escaping @Sendable (T, String) -> String,
                                     decide: @escaping (RoomgenEvent) -> Result<T, Failure>?) async throws -> T {
        let process = Process()
        let pipe = Pipe(), errors = Pipe()
        let tail = StderrTail()
        process.executableURL = RoomGeneratorConfiguration.url(configuration.python ?? configuration.executable)
        process.arguments = (configuration.python == nil ? [] : [RoomGeneratorConfiguration.url(configuration.executable).path]) + args + ["--json-progress"]
        var env = ProcessInfo.processInfo.environment
        env["NB3_TOKEN_FILE"] = configuration.token_file.map { RoomGeneratorConfiguration.url($0).path }
        process.environment = env
        process.standardOutput = pipe
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let secrets = secrets(env)
        let log: @Sendable (String) -> Void = { RoomMakerLog.write(SecretScrubber.scrub($0, secrets: secrets)) }
        try lock.withLock {
            guard !Task.isCancelled else { throw RoomMakerError.cancelled }
            guard active == nil else {
                log("room maker: refused \(kind): another room is still being made")
                throw RoomMakerError.generationFailed("")
            }
            active = process
            activeStart = Date()
        }
        defer { lock.withLock { if active === process { active = nil } } }
        let started = Date()
        log("room maker: start \(kind) with \(process.executableURL?.path ?? "?") \(configuration.python == nil ? "" : configuration.executable)")
        nonisolated(unsafe) let decide = decide
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let elapsed = { String(format: "%.1f s", Date().timeIntervalSince(started)) }
                    func fail(_ error: RoomMakerError, code: String, message: String?) -> RoomMakerError {
                        let status = process.isRunning ? "still running" :
                            (process.terminationReason == .uncaughtSignal ? "signal \(process.terminationStatus)" : "exit \(process.terminationStatus)")
                        log("room maker: failed code=\(code) error=\(error) status=\(status) after \(elapsed())" + (message.map { ": \($0)" } ?? ""))
                        tail.wait()
                        let lines = tail.lines
                        if lines.isEmpty { log("room maker: stderr was empty") }
                        else {
                            log("room maker: last \(lines.count) stderr lines:")
                            for line in lines { log("room maker: | \(line)") }
                        }
                        return error
                    }
                    do {
                        do {
                            try self.lock.withLock {
                                guard self.active === process else { throw RoomMakerError.cancelled }
                                try process.run()
                            }
                        } catch let error as RoomMakerError {
                            throw error
                        } catch {
                            log("room maker: failed code=launch_failed: roomgen could not start: \(error.localizedDescription)")
                            throw RoomMakerError.generationFailed("")
                        }
                        tail.drain(errors.fileHandleForReading)
                        defer { try? pipe.fileHandleForReading.close() }
                        let outcome = Self.readEvents(pipe.fileHandleForReading, progress: progress, log: { log($0 + " at " + elapsed()) }, decide: decide)
                        process.waitUntilExit()
                        guard self.lock.withLock({ self.active === process }) else {
                            log("room maker: cancelled after \(elapsed()); roomgen stopped. Gateway calls already in flight may still be billed to us")
                            throw RoomMakerError.cancelled
                        }
                        switch outcome {
                        case .failure(let failure):
                            if failure.error == .cancelled { log("room maker: roomgen reported cancelled after \(elapsed())"); throw RoomMakerError.cancelled }
                            throw fail(failure.error, code: failure.code, message: failure.message)
                        case .success(let value):
                            guard process.terminationStatus == 0, process.terminationReason == .exit else {
                                throw fail(.generationFailed(""), code: "bad_exit", message: "roomgen reported done but did not exit cleanly")
                            }
                            log("room maker: " + finish(value, elapsed()))
                            continuation.resume(returning: value)
                        }
                    } catch { continuation.resume(throwing: error as? RoomMakerError ?? .generationFailed("")) }
                }
            }
        } onCancel: {
            self.lock.withLock {
                guard self.active === process else { return }
                if process.isRunning { process.terminate() }
                self.active = nil
            }
        }
    }

    /// Reads JSON lines until roomgen closes stdout. The first `error` line or the first line `decide` settles is the result; a
    /// rejected `done` is kept only as the reason when nothing better arrives.
    static func readEvents<T>(_ file: FileHandle, progress: RoomProgressHandler, log: (String) -> Void,
                              decide: (RoomgenEvent) -> Result<T, Failure>?) -> Result<T, Failure> {
        var buffer = Data()
        var result: Result<T, Failure>?
        var rejected: Failure?
        var lastStage: String?
        func consume(_ line: Data) {
            guard result == nil, let event = RoomgenEvent.parse(line) else { return }
            switch event {
            case .progress(let stage, let fraction, _):
                if let stage, stage != lastStage {
                    lastStage = stage
                    log("room maker: stage \(stage)" + (fraction.map { String(format: " %.0f%%", $0 * 100) } ?? ""))
                }
                progress(.init(stage: stage.flatMap(RoomCreationStage.init(roomgen:)), fraction: fraction))
            case .error(let code, let message):
                result = .failure(.init(error: .roomgen(code: code, message: message), code: code ?? "unknown", message: message))
            default:
                switch decide(event) {
                case .success(let value)?: result = .success(value)
                case .failure(let failure)?: rejected = failure
                case nil: break
                }
            }
        }
        while true {
            let bytes = file.availableData
            if bytes.isEmpty { break }
            buffer.append(bytes)
            while let newline = buffer.firstIndex(of: 10) {
                consume(Data(buffer[..<newline]))
                buffer.removeSubrange(...newline)
            }
        }
        if !buffer.isEmpty { consume(buffer) }
        return result ?? .failure(rejected ?? .init(error: .generationFailed(""), code: "no_result",
                                                    message: "roomgen ended without a done or error event"))
    }

    // MARK: Variant picker flow

    /// Step 1: `roomgen new --photo P --variants`. Each finished version arrives through `onVariant`; the run ends with the
    /// session manifest. The session folder lives (hidden) in the rooms folder and holds a cleaned copy of the photo.
    func generateVariants(photoURL: URL, hint: String?, onVariant: @escaping VariantHandler,
                          progress: @escaping RoomProgressHandler) async throws -> VariantManifest {
        var args = ["new", "--photo", photoURL.path, "--variants", "--out", configuration.output.path]
        if let hint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args += ["--prompt", try checked(hint)] }
        let output = configuration.output
        return try await launch(args, kind: "photo variants", progress: progress, finish: { manifest, elapsed in
            "variants done session=\(URL(fileURLWithPath: manifest.sessionDir).lastPathComponent) tiles=\(manifest.tiles.map(\.id).joined(separator: ",")) in \(elapsed)"
        }) { event in
            switch event {
            case .variant(let variant):
                RoomMakerLog.write("room maker: variant \(variant.id) passed_gate=\(variant.passedGate)"
                                   + (variant.identityScore.map { String(format: " identity=%.3f", $0) } ?? "") + (variant.retried ? " retried" : ""))
                onVariant(variant)
                return nil
            case .variantsDone(let manifest):
                guard Self.isVariantSession(URL(fileURLWithPath: manifest.sessionDir), under: output) else {
                    return .failure(.init(error: .generationFailed(""), code: "bad_session",
                                          message: "roomgen reported a variants session outside the rooms folder"))
                }
                return .success(manifest)
            default: return nil
            }
        }
    }

    /// Step 2: `roomgen new --variant ID --variants-dir S`. roomgen deletes the session once the room exists.
    func buildVariant(id: String, sessionDir: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        guard RoomVariant.buildableIDs.contains(id), Self.isVariantSession(URL(fileURLWithPath: sessionDir), under: configuration.output) else {
            RoomMakerLog.write("room maker: refused build variant \(id): not a known version or session")
            throw RoomMakerError.generationFailed("")
        }
        return try await run(["new", "--variant", id, "--variants-dir", sessionDir, "--out", configuration.output.path],
                             kind: "build variant \(id)", progress: progress)
    }

    /// Removes a session folder the owner closed without choosing. Only a `.roomgen-variants-*` folder directly in this maker's
    /// rooms folder is ever removed.
    func discardVariants(sessionDir: String) {
        let url = URL(fileURLWithPath: sessionDir)
        guard Self.isVariantSession(url, under: configuration.output) else {
            RoomMakerLog.write("room maker: kept \(url.lastPathComponent): not a variants session in the rooms folder")
            return
        }
        do {
            try FileManager.default.removeItem(at: url)
            RoomMakerLog.write("room maker: deleted variants session \(url.lastPathComponent)")
        } catch CocoaError.fileNoSuchFile {
            RoomMakerLog.write("room maker: variants session \(url.lastPathComponent) was already gone")
        } catch {
            RoomMakerLog.write("room maker: could not delete variants session \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    static let variantSessionPrefix = ".roomgen-variants-"

    static func isVariantSession(_ url: URL, under rooms: URL) -> Bool {
        let session = url.standardizedFileURL.resolvingSymlinksInPath()
        let parent = rooms.standardizedFileURL.resolvingSymlinksInPath()
        return session.lastPathComponent.hasPrefix(variantSessionPrefix)
            && session.lastPathComponent.count > variantSessionPrefix.count
            && session.deletingLastPathComponent().path == parent.path
    }
}

enum RoomPhotoInput: Equatable, Sendable {
    case file(URL), image(Data), camera

    var needsTemporaryFile: Bool {
        switch self {
        case .file: return false
        case .image, .camera: return true
        }
    }

    static func jpeg(from data: Data) async throws -> Data {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = CIContext().jpegRepresentation(of: image.settingProperties([:]), colorSpace: space)
        else { throw RoomMakerError.generationFailed("") }
        return jpeg
    }

    /// Open before yielding the main actor. Cancellation can then unlink the file even while a write is in flight.
    @MainActor static func save(_ bytes: Data, to url: URL) async throws {
        try Task.checkCancellation()
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw RoomMakerError.generationFailed("") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try await Task.detached(priority: .utility) {
            defer { try? handle.close() }
            try handle.write(contentsOf: bytes)
        }.value
    }
}

struct PendingRoomCreation: Codable {
    let id: UUID
    let startedAt: Date
    let reservedCredit: Int
    let tempPhoto: URL?
}

/// Persist the balance and pending reservation in the same defaults value, including on refund.
@Observable final class RoomCreationStore {
    let previewRoomCreditsTotal = 5
    private struct Ledger: Codable {
        var remaining = 5
        var pending: PendingRoomCreation?
    }
    private let defaults: UserDefaults
    private let key = "previewRoomCreationLedger"
    private let temp: URL
    private var ledger: Ledger
    var previewRoomCreditsRemaining: Int { ledger.remaining }
    var pending: PendingRoomCreation? { ledger.pending }

    init(defaults: UserDefaults, temp: URL = FileManager.default.temporaryDirectory) {
        self.defaults = defaults
        self.temp = temp
        defaults.register(defaults: ["previewRoomCreditsRemaining": 5, "previewRoomCreditsTotal": 5])
        ledger = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Ledger.self, from: $0) } ?? Ledger()
        if let pending { finish(pending.id, charge: false) }
    }

    func reserve(capture: Bool = false, remote: Bool = false) throws -> PendingRoomCreation {
        guard pending == nil else { throw RoomMakerError.generationFailed("") }
        // Remote jobs reserve against the account on the server, including purchased packs.
        let amount = remote ? 0 : 1
        guard ledger.remaining >= amount else { throw RoomMakerError.noCreditsRemaining }
        let id = UUID()
        let record = PendingRoomCreation(id: id, startedAt: Date(), reservedCredit: amount, tempPhoto: capture ? photo(for: id) : nil)
        ledger.remaining -= amount
        ledger.pending = record
        persist()
        return record
    }

    func finish(_ id: UUID, charge: Bool) {
        guard let job = pending, job.id == id else { return }
        if let url = job.tempPhoto, url == photo(for: id) { try? FileManager.default.removeItem(at: url) }
        if !charge { ledger.remaining = min(previewRoomCreditsTotal, ledger.remaining + job.reservedCredit) }
        ledger.pending = nil
        persist()
    }

    private func photo(for id: UUID) -> URL { temp.appendingPathComponent("little-set-room-\(id).jpg") }

    private func persist() {
        defaults.set(try! JSONEncoder().encode(ledger), forKey: key)
        defaults.set(ledger.remaining, forKey: "previewRoomCreditsRemaining")
        defaults.set(previewRoomCreditsTotal, forKey: "previewRoomCreditsTotal")
        defaults.synchronize()
    }
}

/// One request consumes the next raw camera frame. All request state belongs to the camera queue.
final class RoomCameraPhoto: @unchecked Sendable {
    let queue: DispatchQueue
    init(queue: DispatchQueue) { self.queue = queue }
    private var pending: (id: UUID, continuation: CheckedContinuation<CVPixelBuffer, Error>)?

    func offer(_ pixel: @autoclosure () -> CVPixelBuffer?) {
        guard let pending else { return }
        self.pending = nil
        if let buffer = pixel() { pending.continuation.resume(returning: buffer) }
        else { pending.continuation.resume(throwing: RoomMakerError.generationFailed("")) }
    }

    func take() async throws -> Data {
        let buffer: CVPixelBuffer = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.offer(nil)
                let id = UUID()
                self.pending = (id, continuation)
                self.queue.asyncAfter(deadline: .now() + 2) {
                    if self.pending?.id == id { self.offer(nil) }
                }
            }
        }
        try Task.checkCancellation()
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bytes = CIContext().jpegRepresentation(of: CIImage(cvPixelBuffer: buffer), colorSpace: space)
        else { throw RoomMakerError.generationFailed("") }
        return bytes
    }
}

struct RoomRequestFailure: Error {
    let reason: RoomMakerError
    let refunded: Bool
    var buildNotRunning = false
    var retrySamePreview = false
}

// MARK: Notices

/// What the window says after room making stops, or after a rename or delete fails: a short title, one line that says what to do,
/// and the buttons that do it.
struct CreationNotice: Equatable {
    enum Action: String, Equatable { case retry, editDescription, choosePhoto, openLog, upgrade, signIn, dismiss }
    enum Cause: String, Equatable { case connection, person, photo, wording, tooLong, empty, generator, noCredits, upgrade, signIn, rateLimit, previewLimit, comingSoon, other }

    let cause: Cause
    let title: String
    let detail: String?
    let actions: [Action]

    /// A plain one-line notice (rename or delete failed, wrong photo type).
    init(text: String) {
        cause = .other; title = text; detail = nil; actions = [.dismiss]
    }

    init(cause: Cause, title: String, detail: String?, actions: [Action]) {
        self.cause = cause; self.title = title; self.detail = detail; self.actions = actions
    }

    /// nil for a cancel: the owner asked for it, so there is nothing to report.
    static func failure(_ error: Error, remote: Bool = false) -> CreationNotice? {
        let outcome = error as? RoomRequestFailure
        let reason = outcome?.reason ?? (error as? RoomMakerError) ?? .generationFailed("")
        let reservation = remote
            ? (outcome?.refunded == true ? L10n.t("maker.reservationReturned") : nil)
            : L10n.t("maker.refund")
        func details(_ instruction: String?) -> String? {
            let lines = [instruction, reservation].compactMap { $0 }
            return lines.isEmpty ? nil : lines.joined(separator: " ")
        }
        func make(_ cause: Cause, _ key: String, _ detail: String, _ actions: [Action]) -> CreationNotice {
            CreationNotice(cause: cause, title: L10n.t("maker.fail.\(key)"), detail: details(detail), actions: actions + [.dismiss])
        }
        switch reason {
        case .cancelled: return nil
        case .incompleteVariants, .previewRejected:
            return CreationNotice(cause: .generator, title: reason.localizedDescription,
                                  detail: details(nil), actions: [.retry, .dismiss])
        case .serviceUnavailable, .previewInProgress:
            return CreationNotice(cause: .connection, title: reason.localizedDescription,
                                  detail: details(nil), actions: remote ? [.retry, .dismiss] : [.dismiss])
        case .retryAfter, .payloadTooLarge, .roomTooLarge, .accessDenied, .expiredTicket, .notFound,
             .conflict, .expired, .jobExpired:
            return CreationNotice(text: reason.localizedDescription)
        case .networkUnavailable:
            if remote {
                return CreationNotice(cause: .connection, title: L10n.t("maker.fail.connection"),
                                      detail: details(L10n.t("maker.connection.try")), actions: [.retry, .dismiss])
            }
            return make(.connection, "connection", L10n.t("maker.network"), [.retry])
        case .personInPhoto: return make(.person, "person", L10n.t("maker.person"), [.choosePhoto])
        case .photoUnusable: return make(.photo, "photo", L10n.t("maker.photoBad"), [.choosePhoto])
        case .unsupportedPhoto: return CreationNotice(cause: .photo, title: reason.localizedDescription, detail: nil, actions: [.choosePhoto])
        case .referencePrivacy: return make(.photo, "photo", L10n.t("maker.reference.privacy"), [.choosePhoto])
        case .policyRefused: return make(.wording, "wording", L10n.t("maker.policy"), [.editDescription])
        case .promptTooLong(let limit): return make(.tooLong, "long", L10n.f("maker.long", limit), [.editDescription])
        case .emptyPrompt: return make(.empty, "empty", L10n.t("maker.empty"), [.editDescription])
        case .generationFailed: return make(.generator, "generator", L10n.t("maker.failed"), [.retry, .openLog])
        case .noCreditsRemaining: return make(.noCredits, "credits", L10n.t("maker.exhausted"), [])
        case .upgradeRequired: return make(.upgrade, "upgrade", L10n.t("maker.upgrade"), [.upgrade])
        case .signInRequired: return make(.signIn, "signIn", L10n.t("maker.signIn"), [.signIn])
        case .rateLimited: return make(.rateLimit, "rateLimit", L10n.t("maker.rateLimit"), [.retry])
        case .previewLimitReached(let used, let max):
            return CreationNotice(cause: .previewLimit, title: L10n.t("maker.fail.previewLimit"), detail: L10n.f("maker.previewLimit", used, max), actions: [.dismiss])
        case .comingSoon: return CreationNotice(cause: .comingSoon, title: L10n.t("maker.soon"), detail: nil, actions: [.dismiss])
        }
    }

    static func label(_ action: Action) -> String { L10n.t("maker.action.\(action.rawValue)") }
}
