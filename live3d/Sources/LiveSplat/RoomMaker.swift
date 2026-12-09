import CoreImage
import Darwin
import Foundation
import Observation

struct RoomCreationProgress: Sendable {
    let fraction: Double?
}

struct CreatedRoomResult: Sendable {
    let directory: URL
    let chargesCredit: Bool
}

enum RoomMakerError: Error, LocalizedError, Equatable {
    case personInPhoto(String), policyRefused(String), promptTooLong(maxCharacters: Int), emptyPrompt
    case networkUnavailable(String), cancelled, generationFailed(String), noCreditsRemaining, comingSoon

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
        }
    }
}

typealias RoomProgressHandler = @Sendable (RoomCreationProgress) -> Void

protocol RoomMaker: Sendable {
    func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult
    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult
    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult
    func cancelCurrentJob()
}

struct ComingSoonRoomMaker: RoomMaker {
    func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult { throw RoomMakerError.comingSoon }
    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult { throw RoomMakerError.comingSoon }
    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult { throw RoomMakerError.comingSoon }
    func cancelCurrentJob() {}
}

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
                            configURL: URL = configFile) -> any RoomMaker {
        if let path = environment["LITTLESET_ROOMGEN"], !path.isEmpty {
            return LocalScriptRoomMaker(configuration: .init(executable: path, python: environment["LITTLESET_ROOMGEN_PYTHON"],
                                                              rooms_dir: environment["LITTLESET_ROOMGEN_ROOMS_DIR"]))
        }
        guard let data = try? Data(contentsOf: configURL),
              let configuration = try? JSONDecoder().decode(RoomGeneratorConfiguration.self, from: data),
              !configuration.executable.isEmpty else { return ComingSoonRoomMaker() }
        return LocalScriptRoomMaker(configuration: configuration)
    }
}

final class LocalScriptRoomMaker: RoomMaker, @unchecked Sendable {
    let configuration: RoomGeneratorConfiguration
    private let lock = NSLock()
    private var active: Process?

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
        try await run(["new", "--prompt", checked(prompt), "--out", configuration.output.path], progress: progress)
    }

    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        var args = ["new", "--photo", photoURL.path, "--out", configuration.output.path]
        if let hint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args += ["--prompt", try checked(hint)] }
        return try await run(args, progress: progress)
    }

    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        try await run(["edit", sourceRoomURL.path, "--prompt", checked(prompt), "--out", configuration.output.path], progress: progress)
    }

    func cancelCurrentJob() {
        lock.withLock {
            if let active, active.isRunning { active.terminate() }
            active = nil
        }
    }

    private func run(_ args: [String], progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = RoomGeneratorConfiguration.url(configuration.python ?? configuration.executable)
        process.arguments = (configuration.python == nil ? [] : [RoomGeneratorConfiguration.url(configuration.executable).path]) + args + ["--json-progress"]
        var env = ProcessInfo.processInfo.environment
        env["NB3_TOKEN_FILE"] = configuration.token_file.map { RoomGeneratorConfiguration.url($0).path }
        process.environment = env
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try lock.withLock {
            guard !Task.isCancelled else { throw RoomMakerError.cancelled }
            guard active == nil else { throw RoomMakerError.generationFailed("") }
            active = process
        }
        defer { lock.withLock { if active === process { active = nil } } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: self.configuration.output.path)) ?? [])
                        try self.lock.withLock {
                            guard self.active === process else { throw RoomMakerError.cancelled }
                            try process.run()
                        }
                        defer { try? pipe.fileHandleForReading.close() }
                        let result = self.readEvents(pipe.fileHandleForReading, existing: existing, progress: progress)
                        process.waitUntilExit()
                        guard self.lock.withLock({ self.active === process }) else { throw RoomMakerError.cancelled }
                        if case .failure(let error) = result { throw error }
                        guard process.terminationStatus == 0 else { throw RoomMakerError.generationFailed("") }
                        continuation.resume(returning: try result.get())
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

    private func readEvents(_ file: FileHandle, existing: Set<String>, progress: RoomProgressHandler) -> Result<CreatedRoomResult, RoomMakerError> {
        var buffer = Data()
        var result: Result<CreatedRoomResult, RoomMakerError>?
        func consume(_ line: Data) {
            guard result == nil, let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
            switch json["event"] as? String {
            case "progress":
                progress(.init(fraction: (json["fraction"] as? Double).map { min(1, max(0, $0)) }))
            case "error":
                let error: RoomMakerError
                switch json["code"] as? String {
                case "person_detected": error = .personInPhoto("")
                case "policy_refused": error = .policyRefused("")
                case "network_error": error = .networkUnavailable("")
                case "prompt_too_long": error = .promptTooLong(maxCharacters: 500)
                case "cancelled": error = .cancelled
                default: error = .generationFailed("")
                }
                result = .failure(error)
            case "done":
                guard let path = json["room_dir"] as? String,
                      let charge = json["charge_credit"] as? Bool else { return }
                let url = URL(fileURLWithPath: path, relativeTo: configuration.output.appendingPathComponent("", isDirectory: true)).standardizedFileURL
                guard RoomCatalog.owns(url, under: configuration.output), !existing.contains(url.lastPathComponent),
                      RoomCatalog.room(at: url) != nil else { return }
                result = .success(.init(directory: url, chargesCredit: charge))
            default: break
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
        return result ?? .failure(.generationFailed(""))
    }
}

enum RoomPhotoInput {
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

    func reserve(capture: Bool = false) throws -> PendingRoomCreation {
        guard pending == nil else { throw RoomMakerError.generationFailed("") }
        guard ledger.remaining > 0 else { throw RoomMakerError.noCreditsRemaining }
        let id = UUID()
        let record = PendingRoomCreation(id: id, startedAt: Date(), reservedCredit: 1, tempPhoto: capture ? photo(for: id) : nil)
        ledger.remaining -= 1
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
