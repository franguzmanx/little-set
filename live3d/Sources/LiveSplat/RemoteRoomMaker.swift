// Remote room creation for shipping builds: talks to the Little Set server using the user's signed plan token.
// Zero API keys live in the app. Both the free-tier paywall guard and the person-in-photo refusal run locally
// before any network request is made.
import CoreImage
import Foundation
import ImageIO
import LittleSetAccount
import Vision

/// Snapshot of the local account state used to guard remote room creation before any network call.
struct RemoteRoomAccountState: Sendable, Equatable {
    let plan: EffectivePlan
    let signedPlanToken: String?
    /// Known remaining custom room credits, or nil when server-authoritative for an active paid account.
    /// Zero blocks locally with zero network calls and shows the credit-pack paywall.
    let creditsRemaining: Int?

    init(plan: EffectivePlan, signedPlanToken: String?, creditsRemaining: Int? = nil) {
        self.plan = plan
        self.signedPlanToken = signedPlanToken
        self.creditsRemaining = creditsRemaining
    }
}

/// Local on-device check that refuses photos containing a person before anything leaves the Mac.
protocol LocalPhotoPersonDetector: Sendable {
    func containsPerson(in imageData: Data) throws -> Bool
}

/// Uses Apple Vision (human body and face detection) on-device to block photos with a person in frame.
struct VisionPhotoPersonDetector: LocalPhotoPersonDetector {
    let minConfidence: Float
    let minHumanArea: CGFloat
    let minFaceArea: CGFloat

    init(minConfidence: Float = 0.45, minHumanArea: CGFloat = 0.01, minFaceArea: CGFloat = 0.004) {
        self.minConfidence = minConfidence
        self.minHumanArea = minHumanArea
        self.minFaceArea = minFaceArea
    }

    func containsPerson(in imageData: Data) throws -> Bool {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
            throw RoomMakerError.photoUnusable("")
        }
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let faces = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(data: imageData, options: [:])
        do {
            try handler.perform([humans, faces])
        } catch {
            throw RoomMakerError.photoUnusable("")
        }
        let hasHuman = (humans.results ?? []).contains { obs in
            obs.confidence >= minConfidence && (obs.boundingBox.width * obs.boundingBox.height) >= minHumanArea
        }
        if hasHuman { return true }
        let hasFace = (faces.results ?? []).contains { obs in
            obs.confidence >= minConfidence && (obs.boundingBox.width * obs.boundingBox.height) >= minFaceArea
        }
        return hasFace
    }
}

final class RemoteRoomMaker: RoomMaker, @unchecked Sendable {
    struct Configuration: Sendable {
        let apiBase: URL
        let roomsDirectory: URL
        let accountState: @Sendable () async -> RemoteRoomAccountState
        let sessionConfiguration: URLSessionConfiguration
        let personDetector: any LocalPhotoPersonDetector
        let pollInterval: Duration
        let maxPollAttempts: Int
        let onCreditsUpdated: (@Sendable (Int) -> Void)?

        init(
            apiBase: URL = AccountConfig.littleSet.baseURL,
            roomsDirectory: URL = RoomCatalog.userRoomsURL,
            accountState: @escaping @Sendable () async -> RemoteRoomAccountState,
            sessionConfiguration: URLSessionConfiguration = .ephemeral,
            personDetector: any LocalPhotoPersonDetector = VisionPhotoPersonDetector(),
            pollInterval: Duration = .seconds(2),
            maxPollAttempts: Int = 180,
            onCreditsUpdated: (@Sendable (Int) -> Void)? = nil
        ) {
            self.apiBase = apiBase
            self.roomsDirectory = roomsDirectory
            self.accountState = accountState
            self.sessionConfiguration = sessionConfiguration
            self.personDetector = personDetector
            self.pollInterval = pollInterval
            self.maxPollAttempts = maxPollAttempts
            self.onCreditsUpdated = onCreditsUpdated
        }
    }

    private struct ActiveJob {
        let id: UUID
        var serverJobId: String?
        var token: String
        var cancelled: Bool = false
        var cancelSent: Bool = false
    }

    private struct GeneratePayload: Encodable {
        let mode: String
        let prompt: String?
        let photoBase64: String?
        let baseRoomId: String?
    }

    private struct GenerateResponse: Decodable {
        let jobId: String
        let status: String?
        let creditsRemaining: Int?
    }

    private struct JobStatusResponse: Decodable {
        let jobId: String?
        let status: String
        let stage: String?
        let fraction: Double?
        let progress: Double?
        let roomId: String?
        let bundleUrl: String?
        let files: [String: String]?
        let chargesCredit: Bool?
        let creditsRemaining: Int?
        let errorCode: String?
        let errorMessage: String?
        let error: String?
    }

    private struct APIErrorPayload: Decodable {
        let error: String?
        let code: String?
        let message: String?
    }

    let configuration: Configuration
    let supportsPhotoVariants = false

    private let session: URLSession
    private let lock = NSLock()
    private var active: ActiveJob?
    private var cachedCredits: (token: String, remaining: Int)?

    init(configuration: Configuration) {
        self.configuration = configuration
        let cfg = configuration.sessionConfiguration
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    /// Last server-reported remaining credit count for the current token, if any.
    var lastKnownCreditsRemaining: Int? {
        lock.withLock { cachedCredits?.remaining }
    }

    // MARK: RoomMaker

    func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let text = try Self.checkedPrompt(prompt)
        let token = try await requirePaidToken()
        return try await runJob(
            payload: GeneratePayload(mode: "words", prompt: text, photoBase64: nil, baseRoomId: nil),
            token: token,
            kind: "remote new from words (\(text.count) chars)",
            progress: progress
        )
    }

    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let cleanedHint: String?
        if let hint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cleanedHint = try Self.checkedPrompt(hint)
        } else {
            cleanedHint = nil
        }
        let token = try await requirePaidToken()
        let encodedPhoto = try await prepareCheckedPhotoBase64(from: photoURL)
        return try await runJob(
            payload: GeneratePayload(mode: "photo", prompt: cleanedHint, photoBase64: encodedPhoto, baseRoomId: nil),
            token: token,
            kind: "remote new from photo",
            progress: progress
        )
    }

    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let text = try Self.checkedPrompt(prompt)
        let token = try await requirePaidToken()
        let baseRoomId = RoomCatalog.id(for: sourceRoomURL)
        return try await runJob(
            payload: GeneratePayload(mode: "edit", prompt: text, photoBase64: nil, baseRoomId: baseRoomId),
            token: token,
            kind: "remote edit \(baseRoomId) (\(text.count) chars)",
            progress: progress
        )
    }

    func generateVariants(photoURL: URL, hint: String?, onVariant: @escaping VariantHandler,
                          progress: @escaping RoomProgressHandler) async throws -> VariantManifest {
        _ = try await requirePaidToken()
        _ = try await prepareCheckedPhotoBase64(from: photoURL)
        throw RoomMakerError.comingSoon
    }

    func buildVariant(id: String, sessionDir: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        throw RoomMakerError.comingSoon
    }

    func discardVariants(sessionDir: String) {}

    func cancelCurrentJob() {
        let target: (jobId: String, token: String)? = lock.withLock {
            guard var current = active else { return nil }
            current.cancelled = true
            let toCancel: (String, String)?
            if let serverId = current.serverJobId, !current.cancelSent {
                current.cancelSent = true
                toCancel = (serverId, current.token)
            } else {
                toCancel = nil
            }
            active = current
            return toCancel
        }
        if let target {
            RoomMakerLog.write("room maker: cancel requested for remote job \(target.jobId)")
            Task.detached(priority: .userInitiated) { [self] in
                await self.sendCancel(jobId: target.jobId, token: target.token)
            }
        }
    }

    // MARK: Local guards (zero network calls)

    static func checkedPrompt(_ prompt: String) throws -> String {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw RoomMakerError.emptyPrompt }
        guard prompt.count <= 500 else { throw RoomMakerError.promptTooLong(maxCharacters: 500) }
        if text.range(of: #"\b(?:pornographic|pornography|sexually explicit|nike logo|logo de nike)\b"#,
                      options: [.regularExpression, .caseInsensitive]) != nil {
            throw RoomMakerError.policyRefused("")
        }
        return text
    }

    /// Free-tier paywall guard: refuses free, lapsed, or 0-credit accounts locally before any HTTP call.
    private func requirePaidToken() async throws -> String {
        let state = await configuration.accountState()
        guard state.plan.isUnlimited else {
            RoomMakerLog.write("room maker: blocked locally (free plan paywall, 0 network calls)")
            throw RoomMakerError.upgradeRequired
        }
        if let remaining = state.creditsRemaining, remaining <= 0 {
            RoomMakerLog.write("room maker: blocked locally (0 room credits remaining, 0 network calls)")
            throw RoomMakerError.upgradeRequired
        }
        guard let token = state.signedPlanToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            RoomMakerLog.write("room maker: blocked locally (missing signed plan token, 0 network calls)")
            throw RoomMakerError.signInRequired
        }
        let cachedZero: Bool = lock.withLock {
            if let cached = cachedCredits, cached.token == token {
                return cached.remaining <= 0
            }
            cachedCredits = nil
            return false
        }
        if cachedZero && state.creditsRemaining == nil {
            RoomMakerLog.write("room maker: blocked locally (cached 0 room credits remaining, 0 network calls)")
            throw RoomMakerError.upgradeRequired
        }
        return token
    }

    /// Reads, validates, and checks the selected photo locally for people BEFORE upload (0 network calls on refusal).
    private func prepareCheckedPhotoBase64(from photoURL: URL) async throws -> String {
        let rawData: Data
        do {
            rawData = try Data(contentsOf: photoURL)
        } catch {
            RoomMakerLog.write("room maker: blocked locally (could not read selected photo, 0 network calls)")
            throw RoomMakerError.photoUnusable("")
        }
        guard !rawData.isEmpty else {
            throw RoomMakerError.photoUnusable("")
        }
        let hasPerson: Bool
        do {
            hasPerson = try configuration.personDetector.containsPerson(in: rawData)
        } catch let error as RoomMakerError {
            RoomMakerLog.write("room maker: blocked locally (photo unreadable, 0 network calls)")
            throw error
        } catch {
            RoomMakerLog.write("room maker: blocked locally (person check failed, 0 network calls)")
            throw RoomMakerError.photoUnusable("")
        }
        if hasPerson {
            RoomMakerLog.write("room maker: blocked locally (person detected in photo before upload, 0 network calls)")
            throw RoomMakerError.personInPhoto("")
        }
        let jpegBytes: Data
        if rawData.count >= 2 && rawData[0] == 0xFF && rawData[1] == 0xD8 {
            jpegBytes = rawData
        } else {
            jpegBytes = try await RoomPhotoInput.jpeg(from: rawData)
        }
        return jpegBytes.base64EncodedString()
    }

    // MARK: Job lifecycle

    private func runJob(
        payload: GeneratePayload,
        token: String,
        kind: String,
        progress: @escaping RoomProgressHandler
    ) async throws -> CreatedRoomResult {
        let localID = UUID()
        try lock.withLock {
            guard !Task.isCancelled else { throw RoomMakerError.cancelled }
            guard active == nil else {
                log("room maker: refused \(kind): another room is still being made", secrets: [token])
                throw RoomMakerError.generationFailed("")
            }
            active = ActiveJob(id: localID, serverJobId: nil, token: token)
        }
        defer {
            lock.withLock {
                if active?.id == localID { active = nil }
            }
        }

        let started = Date()
        log("room maker: start \(kind)", secrets: [token])
        progress(RoomCreationProgress(stage: .checking, fraction: 0.02))

        return try await withTaskCancellationHandler {
            try checkNotCancelled(localID: localID)

            // 1. POST <apiBase>/api/rooms/generate
            let generated: GenerateResponse = try await postGenerate(payload: payload, token: token)
            if let remaining = generated.creditsRemaining {
                recordCredits(remaining, for: token)
            }
            let jobId = generated.jobId
            let cancelledWhileStarting: Bool = lock.withLock {
                guard var current = active, current.id == localID else { return true }
                current.serverJobId = jobId
                if current.cancelled {
                    current.cancelSent = true
                    active = current
                    return true
                }
                active = current
                return false
            }
            if cancelledWhileStarting || Task.isCancelled {
                await sendCancel(jobId: jobId, token: token)
                throw RoomMakerError.cancelled
            }
            log("room maker: remote job \(jobId) created (status=\(generated.status ?? "queued"))", secrets: [token])

            // 2. Poll GET <apiBase>/api/rooms/jobs/<jobId>
            var lastStage: String?
            for _ in 0..<configuration.maxPollAttempts {
                try checkNotCancelled(localID: localID)
                let status = try await fetchJobStatus(jobId: jobId, token: token)
                if let remaining = status.creditsRemaining {
                    recordCredits(remaining, for: token)
                }
                let rawFraction = status.fraction ?? status.progress
                let clamped = rawFraction.map { min(1.0, max(0.0, $0)) }
                if let stage = status.stage, stage != lastStage {
                    lastStage = stage
                    log("room maker: remote job \(jobId) stage \(stage)", secrets: [token])
                }
                let mappedStage = status.stage.flatMap(RoomCreationStage.init(roomgen:))
                if mappedStage != nil || clamped != nil {
                    progress(RoomCreationProgress(stage: mappedStage, fraction: clamped))
                }

                switch status.status.lowercased() {
                case "completed", "done", "succeeded":
                    try checkNotCancelled(localID: localID)
                    progress(RoomCreationProgress(stage: .finishing, fraction: 0.95))
                    let dir = try await downloadAndInstallRoom(status: status, fallbackId: jobId, token: token)
                    let elapsed = String(format: "%.1f s", Date().timeIntervalSince(started))
                    log("room maker: remote job \(jobId) installed \(dir.lastPathComponent) in \(elapsed)", secrets: [token])
                    return CreatedRoomResult(directory: dir, chargesCredit: status.chargesCredit ?? true)

                case "cancelled", "canceled":
                    throw RoomMakerError.cancelled

                case "failed", "error":
                    let code = status.errorCode ?? status.error
                    let mapped = Self.mapErrorCode(code: code, message: status.errorMessage)
                    log("room maker: remote job \(jobId) failed code=\(code ?? "unknown")", secrets: [token])
                    throw mapped

                default:
                    // queued / running / processing
                    do {
                        try await Task.sleep(for: configuration.pollInterval)
                    } catch {
                        await cancelIfActive(localID: localID)
                        throw RoomMakerError.cancelled
                    }
                }
            }
            log("room maker: remote job \(jobId) timed out waiting for completion", secrets: [token])
            throw RoomMakerError.generationFailed("")
        } onCancel: {
            self.cancelCurrentJob()
        }
    }

    private func checkNotCancelled(localID: UUID) throws {
        let isCancelled: Bool = lock.withLock {
            active?.id != localID || active?.cancelled == true
        }
        if isCancelled || Task.isCancelled {
            throw RoomMakerError.cancelled
        }
    }

    private func cancelIfActive(localID: UUID) async {
        let target: (jobId: String, token: String)? = lock.withLock {
            guard var current = active, current.id == localID else { return nil }
            current.cancelled = true
            guard let serverId = current.serverJobId, !current.cancelSent else {
                active = current
                return nil
            }
            current.cancelSent = true
            active = current
            return (serverId, current.token)
        }
        if let target {
            await sendCancel(jobId: target.jobId, token: target.token)
        }
    }

    private func recordCredits(_ remaining: Int, for token: String) {
        lock.withLock { cachedCredits = (token, remaining) }
        configuration.onCreditsUpdated?(remaining)
    }

    // MARK: HTTP helpers

    private func makeRequest(path: String, method: String, token: String) -> URLRequest {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var req = URLRequest(url: configuration.apiBase.appendingPathComponent(clean))
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("mac-app", forHTTPHeaderField: "User-Agent")
        return req
    }

    private func postGenerate(payload: GeneratePayload, token: String) async throws -> GenerateResponse {
        var req = makeRequest(path: "api/rooms/generate", method: "POST", token: token)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        guard let decoded = try? JSONDecoder().decode(GenerateResponse.self, from: data), !decoded.jobId.isEmpty else {
            log("room maker: malformed generate response (HTTP \(http.statusCode))", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }
        return decoded
    }

    private func fetchJobStatus(jobId: String, token: String) async throws -> JobStatusResponse {
        let safeJobId = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let req = makeRequest(path: "api/rooms/jobs/\(safeJobId)", method: "GET", token: token)
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        guard let decoded = try? JSONDecoder().decode(JobStatusResponse.self, from: data) else {
            log("room maker: malformed job status response for \(jobId)", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }
        return decoded
    }

    private func sendCancel(jobId: String, token: String) async {
        let safeJobId = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let req = makeRequest(path: "api/rooms/jobs/\(safeJobId)/cancel", method: "POST", token: token)
        do {
            let (_, response) = try await session.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            log("room maker: remote cancel for \(jobId) returned HTTP \(code)", secrets: [token])
        } catch {
            log("room maker: remote cancel for \(jobId) failed: \(error.localizedDescription)", secrets: [token])
        }
    }

    private func send(_ req: URLRequest, token: String) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let error as URLError where error.code == .cancelled {
            throw RoomMakerError.cancelled
        } catch is CancellationError {
            throw RoomMakerError.cancelled
        } catch {
            log("room maker: network error: \(error.localizedDescription)", secrets: [token])
            throw RoomMakerError.networkUnavailable("")
        }
        guard let http = response as? HTTPURLResponse else {
            throw RoomMakerError.generationFailed("")
        }
        return (data, http)
    }

    private func mapHTTPFailure(statusCode: Int, data: Data, token: String) -> RoomMakerError {
        let payload = try? JSONDecoder().decode(APIErrorPayload.self, from: data)
        let code = payload?.code ?? payload?.error
        log("room maker: remote HTTP \(statusCode) code=\(code ?? "none")", secrets: [token])
        switch statusCode {
        case 401:
            return .signInRequired
        case 402:
            recordCredits(0, for: token)
            return .upgradeRequired
        case 429:
            return .rateLimited
        case 400, 422:
            return Self.mapErrorCode(code: code, message: payload?.message)
        default:
            return .generationFailed("")
        }
    }

    private static func mapErrorCode(code: String?, message: String?) -> RoomMakerError {
        switch code {
        case "upgrade_required", "insufficient_credits", "no_credits", "payment_required":
            return .upgradeRequired
        case "unauthorized", "invalid_token", "sign_in_required":
            return .signInRequired
        case "rate_limited", "too_many_requests":
            return .rateLimited
        default:
            return RoomMakerError.roomgen(code: code, message: message)
        }
    }

    // MARK: Bundle download & unpack

    private func downloadAndInstallRoom(status: JobStatusResponse, fallbackId: String, token: String) async throws -> URL {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("littleset-room-unpack-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let unpackedDir: URL
        if let bundleString = status.bundleUrl, let bundleURL = URL(string: bundleString), isAllowedDownloadURL(bundleURL) {
            let bytes = try await downloadBytes(from: bundleURL, token: token)
            unpackedDir = try unpackArchive(bytes: bytes, into: staging)
        } else if let files = status.files, !files.isEmpty {
            unpackedDir = try await downloadFiles(files, into: staging, token: token)
        } else {
            log("room maker: completed job missing bundleUrl and files", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }

        guard Self.containsNoSymlinks(in: unpackedDir), RoomCatalog.room(at: unpackedDir) != nil else {
            log("room maker: downloaded room failed safety or completeness check", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }

        try fm.createDirectory(at: configuration.roomsDirectory, withIntermediateDirectories: true)
        let baseName = Self.sanitizedRoomFolderName(status.roomId ?? fallbackId)
        let dest = Self.uniqueDestination(baseName: baseName, in: configuration.roomsDirectory)
        try fm.moveItem(at: unpackedDir, to: dest)
        guard RoomCatalog.owns(dest, under: configuration.roomsDirectory), RoomCatalog.room(at: dest) != nil else {
            try? fm.removeItem(at: dest)
            throw RoomMakerError.generationFailed("")
        }
        return dest
    }

    private func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "https" { return true }
        return scheme == "http" && configuration.apiBase.scheme?.lowercased() == "http"
    }

    private func downloadBytes(from url: URL, token: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("mac-app", forHTTPHeaderField: "User-Agent")
        // Never send the user's signed plan token to third-party storage hosts (for example signed blob URLs).
        if url.host == configuration.apiBase.host && url.scheme == configuration.apiBase.scheme {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode), !data.isEmpty else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        return data
    }

    private func downloadFiles(_ files: [String: String], into staging: URL, token: String) async throws -> URL {
        let dir = staging.appendingPathComponent("room", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, urlString) in files.sorted(by: { $0.key < $1.key }) {
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
                  let url = URL(string: urlString), isAllowedDownloadURL(url) else {
                throw RoomMakerError.generationFailed("")
            }
            let bytes = try await downloadBytes(from: url, token: token)
            try bytes.write(to: dir.appendingPathComponent(name), options: .atomic)
        }
        return dir
    }

    private func unpackArchive(bytes: Data, into staging: URL) throws -> URL {
        let fm = FileManager.default
        let extractDir = staging.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let process = Process()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        if bytes.count >= 4 && bytes[0] == 0x50 && bytes[1] == 0x4B && bytes[2] == 0x03 && bytes[3] == 0x04 {
            let archive = staging.appendingPathComponent("bundle.zip")
            try bytes.write(to: archive, options: .atomic)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-xk", archive.path, extractDir.path]
        } else if bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B {
            let archive = staging.appendingPathComponent("bundle.tar.gz")
            try bytes.write(to: archive, options: .atomic)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["-xzf", archive.path, "-C", extractDir.path]
        } else {
            throw RoomMakerError.generationFailed("")
        }

        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw RoomMakerError.generationFailed("")
        }

        if fm.fileExists(atPath: extractDir.appendingPathComponent("set.json").path) {
            return extractDir
        }
        let children = (try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        let dirs = children.filter {
            $0.lastPathComponent != "__MACOSX" && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard dirs.count == 1 else {
            throw RoomMakerError.generationFailed("")
        }
        return dirs[0]
    }

    private static func containsNoSymlinks(in root: URL) -> Bool {
        let fm = FileManager.default
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: []) else {
            return false
        }
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: [.isSymbolicLinkKey]),
                  values.isSymbolicLink != true else {
                return false
            }
            let resolvedItem = item.standardizedFileURL.resolvingSymlinksInPath().path
            guard resolvedItem == resolvedRoot || resolvedItem.hasPrefix(resolvedRoot + "/") else {
                return false
            }
        }
        return true
    }

    static func sanitizedRoomFolderName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        if collapsed.isEmpty || collapsed == "." || collapsed == ".." {
            return "room-\(UUID().uuidString.prefix(8).lowercased())"
        }
        return String(collapsed.prefix(64))
    }

    private static func uniqueDestination(baseName: String, in directory: URL) -> URL {
        let fm = FileManager.default
        let first = directory.appendingPathComponent(baseName, isDirectory: true)
        if !fm.fileExists(atPath: first.path) { return first }
        for index in 2...999 {
            let candidate = directory.appendingPathComponent("\(baseName)-\(index)", isDirectory: true)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
    }

    private func log(_ line: String, secrets: [String]) {
        RoomMakerLog.write(SecretScrubber.scrub(line, secrets: secrets))
    }
}
