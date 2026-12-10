// Remote room creation for shipping builds: talks to the Little Set server using the user's signed plan token.
// Zero API keys live in the app. Both the free-tier paywall guard and the person-in-photo refusal run locally
// before any network request is made.
//
// Two-stage server contract ("preview first, then build"):
//   GET  /api/rooms/balance          -> remaining rooms & add-on packs
//   POST /api/rooms/preview          -> cheap still preview, re-roll, still-edit, or improved photo previews
//   POST /api/rooms/build            -> confirm a chosen preview and launch Stage B build (202 Accepted)
//   GET  /api/rooms/jobs/<jobId>     -> poll live stage/progress and download finished room pack
//   POST /api/rooms/jobs/<jobId>/cancel -> cancel an in-flight build and confirm room refund
import CoreImage
import Foundation
import ImageIO
import LittleSetAccount
import Vision

/// Snapshot of the local account state used to guard remote room creation before any network call.
struct RemoteRoomAccountState: Sendable, Equatable {
    let plan: EffectivePlan
    let signedPlanToken: String?
    /// Known remaining custom rooms, or nil when server-authoritative for an active paid account.
    /// Zero blocks locally with zero network calls and shows the buy-more-rooms screen.
    let roomsRemaining: Int?

    /// Backwards-compatible alias for callers using the previous property name.
    var creditsRemaining: Int? { roomsRemaining }

    init(plan: EffectivePlan, signedPlanToken: String?, roomsRemaining: Int? = nil) {
        self.plan = plan
        self.signedPlanToken = signedPlanToken
        self.roomsRemaining = roomsRemaining
    }

    init(plan: EffectivePlan, signedPlanToken: String?, creditsRemaining: Int?) {
        self.init(plan: plan, signedPlanToken: signedPlanToken, roomsRemaining: creditsRemaining)
    }
}

/// Server-advertised room pack option (e.g. "5 more rooms" US$9.99, "15 more rooms" US$24.99).
struct RemoteRoomPackOption: Sendable, Equatable, Decodable {
    let id: String
    let label: String
    let rooms: Int
    let priceUsd: Double

    private enum CodingKeys: String, CodingKey {
        case id, label, rooms, credits, priceUsd
    }

    init(id: String, label: String, rooms: Int, priceUsd: Double) {
        self.id = id
        self.label = label
        self.rooms = rooms
        self.priceUsd = priceUsd
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedRooms = try c.decodeIfPresent(Int.self, forKey: .rooms)
            ?? c.decodeIfPresent(Int.self, forKey: .credits)
            ?? 0
        rooms = decodedRooms
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? "\(decodedRooms) more rooms"
        priceUsd = try c.decodeIfPresent(Double.self, forKey: .priceUsd) ?? 0
    }
}

/// One generated preview still returned by POST /api/rooms/preview.
struct RemoteRoomPreviewItem: Sendable, Equatable {
    let previewId: String
    let variantId: String?
    let title: String?
    let subtitle: String?
    let mimeType: String
    let imageData: Data
    let aspectRatio: String
}

/// Response snapshot of an open preview session (supports re-roll, still-edit, and confirm build).
struct RemoteRoomPreviewSession: Sendable, Equatable {
    let sessionId: String
    let kind: String
    let previews: [RemoteRoomPreviewItem]
    let latestPreview: RemoteRoomPreviewItem
    let previewsUsed: Int
    let previewsRemaining: Int
    let maxPreviews: Int
    let needsExtend: Bool
    let roomsRemaining: Int?
    let packs: [RemoteRoomPackOption]
}

/// Response snapshot from GET /api/rooms/balance.
struct RemoteRoomBalance: Sendable, Equatable {
    let roomsRemaining: Int
    let roomsReserved: Int
    let totalPurchased: Int
    let totalSpent: Int
    let packs: [RemoteRoomPackOption]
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
        let extraHeaders: [String: String]
        let roomsDirectory: URL
        let accountState: @Sendable () async -> RemoteRoomAccountState
        let sessionConfiguration: URLSessionConfiguration
        let personDetector: any LocalPhotoPersonDetector
        let pollInterval: Duration
        let maxPollAttempts: Int
        let onRoomsUpdated: (@Sendable (Int) -> Void)?

        init(
            apiBase: URL = AccountConfig.littleSet.baseURL,
            extraHeaders: [String: String] = [:],
            roomsDirectory: URL = RoomCatalog.userRoomsURL,
            accountState: @escaping @Sendable () async -> RemoteRoomAccountState,
            sessionConfiguration: URLSessionConfiguration = .ephemeral,
            personDetector: any LocalPhotoPersonDetector = VisionPhotoPersonDetector(),
            pollInterval: Duration = .seconds(2),
            maxPollAttempts: Int = 180,
            onRoomsUpdated: (@Sendable (Int) -> Void)? = nil
        ) {
            self.apiBase = apiBase
            self.extraHeaders = Self.sanitizedHeaders(extraHeaders)
            self.roomsDirectory = roomsDirectory
            self.accountState = accountState
            self.sessionConfiguration = sessionConfiguration
            self.personDetector = personDetector
            self.pollInterval = pollInterval
            self.maxPollAttempts = maxPollAttempts
            self.onRoomsUpdated = onRoomsUpdated
        }

        /// Backwards-compatible initializer accepting onCreditsUpdated.
        init(
            apiBase: URL = AccountConfig.littleSet.baseURL,
            extraHeaders: [String: String] = [:],
            roomsDirectory: URL = RoomCatalog.userRoomsURL,
            accountState: @escaping @Sendable () async -> RemoteRoomAccountState,
            sessionConfiguration: URLSessionConfiguration = .ephemeral,
            personDetector: any LocalPhotoPersonDetector = VisionPhotoPersonDetector(),
            pollInterval: Duration = .seconds(2),
            maxPollAttempts: Int = 180,
            onCreditsUpdated: (@Sendable (Int) -> Void)?
        ) {
            self.init(
                apiBase: apiBase,
                extraHeaders: extraHeaders,
                roomsDirectory: roomsDirectory,
                accountState: accountState,
                sessionConfiguration: sessionConfiguration,
                personDetector: personDetector,
                pollInterval: pollInterval,
                maxPollAttempts: maxPollAttempts,
                onRoomsUpdated: onCreditsUpdated
            )
        }

        /// Resolves the rooms server base URL: LITTLESET_ROOMS_API env override, then Info.plist
        /// LittleSetRoomsAPIBaseURL (used only by internal test bundles), defaulting to https://littleset.com.
        static func resolvedAPIBase(
            environment: [String: String] = ProcessInfo.processInfo.environment,
            infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
            fallback: URL = AccountConfig.littleSet.baseURL
        ) -> URL {
            let candidates = [
                environment["LITTLESET_ROOMS_API"],
                infoDictionary?["LittleSetRoomsAPIBaseURL"] as? String,
            ]
            for raw in candidates {
                guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty,
                      let url = URL(string: trimmed),
                      let scheme = url.scheme?.lowercased(),
                      let host = url.host?.lowercased(),
                      !host.isEmpty else {
                    continue
                }
                if scheme == "https" { return url }
                if scheme == "http" && (host == "127.0.0.1" || host == "localhost") { return url }
            }
            return fallback
        }

        /// Optional custom headers from Info.plist LittleSetRoomsExtraHeaders (sent only to apiBase).
        /// Always empty in shipped builds.
        static func resolvedExtraHeaders(
            infoDictionary: [String: Any]? = Bundle.main.infoDictionary
        ) -> [String: String] {
            guard let raw = infoDictionary?["LittleSetRoomsExtraHeaders"] as? [String: Any] else {
                return [:]
            }
            var parsed: [String: String] = [:]
            for (k, v) in raw {
                if let s = v as? String {
                    parsed[k] = s
                }
            }
            return sanitizedHeaders(parsed)
        }

        private static func sanitizedHeaders(_ raw: [String: String]) -> [String: String] {
            let reserved: Set<String> = ["authorization", "host", "content-length", "content-type", "accept", "user-agent"]
            var cleaned: [String: String] = [:]
            for (k, v) in raw {
                let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
                let val = v.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !val.isEmpty, !reserved.contains(key.lowercased()) else { continue }
                cleaned[key] = val
            }
            return cleaned
        }
    }

    private struct ActiveJob {
        let id: UUID
        var serverJobId: String?
        var token: String
        var cancelled: Bool = false
        var cancelSent: Bool = false
    }

    private struct CheckedPhotoPayload {
        let base64: String
        let mimeType: String
        let width: Int?
        let height: Int?
    }

    private struct PreviewRequestPayload: Encodable {
        let sessionId: String?
        let basePreviewId: String?
        let kind: String?
        let prompt: String?
        let editPrompt: String?
        let photoBase64: String?
        let photoMimeType: String?
        let photoWidth: Int?
        let photoHeight: Int?
        let localPersonCheckPassed: Bool?
        let sourceRoomId: String?
        let sourceDayBase64: String?
        let sourceDayMimeType: String?
        let aspectRatio: String?
    }

    private struct PreviewAssetDTO: Decodable {
        let previewId: String
        let variantId: String?
        let title: String?
        let subtitle: String?
        let mimeType: String?
        let imageBase64: String
        let aspectRatio: String?
    }

    private struct PreviewResponseDTO: Decodable {
        let sessionId: String
        let kind: String?
        let previewId: String?
        let previewImageBase64: String?
        let previewMimeType: String?
        let previews: [PreviewAssetDTO]?
        let previewsUsed: Int?
        let previewsRemaining: Int?
        let maxPreviews: Int?
        let needsExtend: Bool?
        let roomsRemaining: Int?
        let creditsRemaining: Int?
        let packs: [RemoteRoomPackOption]?
    }

    private struct BuildRequestPayload: Encodable {
        let sessionId: String
        let previewId: String
        let displayName: String?
    }

    private struct BuildResponseDTO: Decodable {
        let jobId: String
        let sessionId: String?
        let previewId: String?
        let status: String?
        let stage: String?
        let progress: Double?
        let roomsRemaining: Int?
        let creditsRemaining: Int?
    }

    private struct InlinePackFileDTO: Decodable {
        let mimeType: String?
        let base64: String
        let bytes: Int?
    }

    private struct InlineRoomPackDTO: Decodable {
        let roomId: String
        let displayName: String?
        let files: [String: InlinePackFileDTO]
        let checkRoomPassed: Bool?
    }

    private struct JobStatusResponseDTO: Decodable {
        let jobId: String?
        let sessionId: String?
        let previewId: String?
        let status: String
        let stage: String?
        let fraction: Double?
        let progress: Double?
        let roomId: String?
        let bundleUrl: String?
        let files: [String: String]?
        let roomPack: InlineRoomPackDTO?
        let result: InlineRoomPackDTO?
        let roomCharged: Bool?
        let creditCharged: Bool?
        let chargesCredit: Bool?
        let refunded: Bool?
        let creditRefunded: Bool?
        let roomsRemaining: Int?
        let creditsRemaining: Int?
        let errorCode: String?
        let errorMessage: String?
        let error: String?
        let packs: [RemoteRoomPackOption]?
    }

    private struct CancelResponseDTO: Decodable {
        let jobId: String?
        let status: String?
        let refunded: Bool?
        let creditRefunded: Bool?
        let roomsRemaining: Int?
        let creditsRemaining: Int?
    }

    private struct BalanceResponseDTO: Decodable {
        let roomsRemaining: Int?
        let creditsRemaining: Int?
        let roomsReserved: Int?
        let totalPurchased: Int?
        let totalSpent: Int?
        let packs: [RemoteRoomPackOption]?
    }

    private struct APIErrorPayload: Decodable {
        let error: String?
        let code: String?
        let message: String?
        let previewsUsed: Int?
        let maxPreviews: Int?
        let roomsRemaining: Int?
        let creditsRemaining: Int?
        let refunded: Bool?
        let creditRefunded: Bool?
        let packs: [RemoteRoomPackOption]?
    }

    let configuration: Configuration
    let supportsPhotoVariants = false

    private let session: URLSession
    private let lock = NSLock()
    private var active: ActiveJob?
    private var cachedRooms: (token: String, remaining: Int)?
    private var cachedPacks: [RemoteRoomPackOption] = []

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

    /// Last server-reported remaining rooms count for the current token, if any.
    var lastKnownRoomsRemaining: Int? {
        lock.withLock { cachedRooms?.remaining }
    }

    /// Backwards-compatible alias for lastKnownRoomsRemaining.
    var lastKnownCreditsRemaining: Int? { lastKnownRoomsRemaining }

    /// Last server-advertised add-on room packs, if any.
    var lastKnownPacks: [RemoteRoomPackOption] {
        lock.withLock { cachedPacks }
    }

    // MARK: Two-Stage Server API (Preview First, Then Build)

    /// Fetches the signed-in paid account's remaining rooms and available room packs from GET /api/rooms/balance.
    func fetchBalance() async throws -> RemoteRoomBalance {
        let token = try await requirePaidToken(allowZeroBalance: true)
        let req = makeRequest(path: "api/rooms/balance", method: "GET", token: token)
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        guard let decoded = try? JSONDecoder().decode(BalanceResponseDTO.self, from: data) else {
            log("room maker: malformed balance response (HTTP \(http.statusCode))", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }
        let remaining = decoded.roomsRemaining ?? decoded.creditsRemaining ?? 0
        recordRooms(remaining, for: token)
        if let packs = decoded.packs { recordPacks(packs) }
        return RemoteRoomBalance(
            roomsRemaining: remaining,
            roomsReserved: decoded.roomsReserved ?? 0,
            totalPurchased: decoded.totalPurchased ?? 0,
            totalSpent: decoded.totalSpent ?? 0,
            packs: decoded.packs ?? lastKnownPacks
        )
    }

    /// Stage A (words): POST /api/rooms/preview. Reserves 1 room and returns the initial still preview.
    func createPreview(prompt: String, aspectRatio: String = "16:9") async throws -> RemoteRoomPreviewSession {
        let text = try Self.checkedPrompt(prompt)
        let token = try await requirePaidToken()
        let payload = PreviewRequestPayload(
            sessionId: nil,
            basePreviewId: nil,
            kind: "words",
            prompt: text,
            editPrompt: nil,
            photoBase64: nil,
            photoMimeType: nil,
            photoWidth: nil,
            photoHeight: nil,
            localPersonCheckPassed: nil,
            sourceRoomId: nil,
            sourceDayBase64: nil,
            sourceDayMimeType: nil,
            aspectRatio: aspectRatio
        )
        return try await postPreview(payload: payload, token: token)
    }

    /// Stage A (photo): runs on-device Apple Vision person check first (0 HTTP calls if blocked), then POST /api/rooms/preview.
    func createPreview(
        photoURL: URL,
        hint: String?,
        improved: Bool = false,
        aspectRatio: String? = nil
    ) async throws -> RemoteRoomPreviewSession {
        let cleanedHint: String?
        if let hint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cleanedHint = try Self.checkedPrompt(hint)
        } else {
            cleanedHint = nil
        }
        let token = try await requirePaidToken()
        let checkedPhoto = try await prepareCheckedPhoto(from: photoURL)
        let payload = PreviewRequestPayload(
            sessionId: nil,
            basePreviewId: nil,
            kind: improved ? "photo_improved" : "photo",
            prompt: cleanedHint,
            editPrompt: nil,
            photoBase64: checkedPhoto.base64,
            photoMimeType: checkedPhoto.mimeType,
            photoWidth: checkedPhoto.width,
            photoHeight: checkedPhoto.height,
            localPersonCheckPassed: true,
            sourceRoomId: nil,
            sourceDayBase64: nil,
            sourceDayMimeType: nil,
            aspectRatio: aspectRatio
        )
        return try await postPreview(payload: payload, token: token)
    }

    /// Stage A (edit an existing built room): reads beauty image locally and sends POST /api/rooms/preview (kind: "edit").
    func createEditPreview(
        sourceRoomURL: URL,
        prompt: String,
        aspectRatio: String = "4:5"
    ) async throws -> RemoteRoomPreviewSession {
        let text = try Self.checkedPrompt(prompt)
        let token = try await requirePaidToken()
        let sourceRoomId = RoomCatalog.id(for: sourceRoomURL)
        let sourceImage = try await loadSourceRoomBeauty(from: sourceRoomURL)
        let payload = PreviewRequestPayload(
            sessionId: nil,
            basePreviewId: nil,
            kind: "edit",
            prompt: text,
            editPrompt: nil,
            photoBase64: nil,
            photoMimeType: nil,
            photoWidth: nil,
            photoHeight: nil,
            localPersonCheckPassed: nil,
            sourceRoomId: sourceRoomId,
            sourceDayBase64: sourceImage.base64,
            sourceDayMimeType: sourceImage.mimeType,
            aspectRatio: aspectRatio
        )
        return try await postPreview(payload: payload, token: token)
    }

    /// Stage A (re-roll within an existing open preview session): POST /api/rooms/preview with sessionId.
    /// Does not consume an extra room; capped at 5 previews (or 3 for wide photos) by the server.
    func rerollPreview(sessionId: String, prompt: String? = nil) async throws -> RemoteRoomPreviewSession {
        let cleanedPrompt: String?
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cleanedPrompt = try Self.checkedPrompt(prompt)
        } else {
            cleanedPrompt = nil
        }
        let token = try await requirePaidToken(allowZeroBalance: true)
        let payload = PreviewRequestPayload(
            sessionId: sessionId,
            basePreviewId: nil,
            kind: nil,
            prompt: cleanedPrompt,
            editPrompt: nil,
            photoBase64: nil,
            photoMimeType: nil,
            photoWidth: nil,
            photoHeight: nil,
            localPersonCheckPassed: nil,
            sourceRoomId: nil,
            sourceDayBase64: nil,
            sourceDayMimeType: nil,
            aspectRatio: nil
        )
        return try await postPreview(payload: payload, token: token)
    }

    /// Stage A (typed still-edit on a generated preview within an open session): POST /api/rooms/preview with editPrompt.
    func editPreview(
        sessionId: String,
        basePreviewId: String? = nil,
        editPrompt: String
    ) async throws -> RemoteRoomPreviewSession {
        let text = try Self.checkedPrompt(editPrompt)
        let token = try await requirePaidToken(allowZeroBalance: true)
        let payload = PreviewRequestPayload(
            sessionId: sessionId,
            basePreviewId: basePreviewId,
            kind: nil,
            prompt: nil,
            editPrompt: text,
            photoBase64: nil,
            photoMimeType: nil,
            photoWidth: nil,
            photoHeight: nil,
            localPersonCheckPassed: nil,
            sourceRoomId: nil,
            sourceDayBase64: nil,
            sourceDayMimeType: nil,
            aspectRatio: nil
        )
        return try await postPreview(payload: payload, token: token)
    }

    /// Stage B: confirms a chosen preview via POST /api/rooms/build, polls GET /api/rooms/jobs/<id>,
    /// and downloads/unpacks/validates the finished room into configuration.roomsDirectory.
    func buildRoom(
        sessionId: String,
        previewId: String,
        displayName: String? = nil,
        progress: @escaping RoomProgressHandler
    ) async throws -> CreatedRoomResult {
        let token = try await requirePaidToken(allowZeroBalance: true)
        return try await runBuild(
            payload: BuildRequestPayload(sessionId: sessionId, previewId: previewId, displayName: displayName),
            token: token,
            kind: "remote build \(sessionId)/\(previewId)",
            progress: progress
        )
    }

    /// Explicitly cancels a known server job via POST /api/rooms/jobs/<jobId>/cancel and returns refund status.
    func cancelBuild(jobId: String) async throws -> (refunded: Bool, roomsRemaining: Int?) {
        let token = try await requirePaidToken(allowZeroBalance: true)
        let safeJobId = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let req = makeRequest(path: "api/rooms/jobs/\(safeJobId)/cancel", method: "POST", token: token)
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        let decoded = try? JSONDecoder().decode(CancelResponseDTO.self, from: data)
        let remaining = decoded?.roomsRemaining ?? decoded?.creditsRemaining
        if let remaining {
            recordRooms(remaining, for: token)
        }
        let refunded = decoded?.refunded ?? decoded?.creditRefunded ?? false
        return (refunded: refunded, roomsRemaining: remaining)
    }

    // MARK: RoomMaker (single-call protocol convenience wrapping preview -> build)

    func createRoom(prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        progress(RoomCreationProgress(stage: .checking, fraction: 0.02))
        let previewSession = try await createPreview(prompt: prompt)
        return try await buildRoom(
            sessionId: previewSession.sessionId,
            previewId: previewSession.latestPreview.previewId,
            displayName: nil,
            progress: progress
        )
    }

    func createRoom(photoURL: URL, hint: String?, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        progress(RoomCreationProgress(stage: .checking, fraction: 0.02))
        let previewSession = try await createPreview(photoURL: photoURL, hint: hint)
        return try await buildRoom(
            sessionId: previewSession.sessionId,
            previewId: previewSession.latestPreview.previewId,
            displayName: nil,
            progress: progress
        )
    }

    func editRoom(sourceRoomURL: URL, prompt: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        progress(RoomCreationProgress(stage: .checking, fraction: 0.02))
        let previewSession = try await createEditPreview(sourceRoomURL: sourceRoomURL, prompt: prompt)
        return try await buildRoom(
            sessionId: previewSession.sessionId,
            previewId: previewSession.latestPreview.previewId,
            displayName: nil,
            progress: progress
        )
    }

    func generateVariants(photoURL: URL, hint: String?, onVariant: @escaping VariantHandler,
                          progress: @escaping RoomProgressHandler) async throws -> VariantManifest {
        _ = try await requirePaidToken()
        _ = try await prepareCheckedPhoto(from: photoURL)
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

    /// Free-tier paywall guard: refuses free, lapsed, or 0-room accounts locally before any HTTP call.
    /// `allowZeroBalance` is true for in-session preview re-rolls, build of an already-reserved session,
    /// cancel, and balance checks (where the room is already reserved or no new room is being reserved).
    private func requirePaidToken(allowZeroBalance: Bool = false) async throws -> String {
        let state = await configuration.accountState()
        guard state.plan.isUnlimited else {
            RoomMakerLog.write("room maker: blocked locally (free plan paywall, 0 network calls)")
            throw RoomMakerError.upgradeRequired
        }
        if !allowZeroBalance, let remaining = state.roomsRemaining, remaining <= 0 {
            RoomMakerLog.write("room maker: blocked locally (0 rooms remaining, 0 network calls)")
            throw RoomMakerError.upgradeRequired
        }
        guard let token = state.signedPlanToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            RoomMakerLog.write("room maker: blocked locally (missing signed plan token, 0 network calls)")
            throw RoomMakerError.signInRequired
        }
        let cachedZero: Bool = lock.withLock {
            if let cached = cachedRooms, cached.token == token {
                return cached.remaining <= 0
            }
            cachedRooms = nil
            return false
        }
        if !allowZeroBalance && cachedZero && state.roomsRemaining == nil {
            RoomMakerLog.write("room maker: blocked locally (cached 0 rooms remaining, 0 network calls)")
            throw RoomMakerError.upgradeRequired
        }
        return token
    }

    /// Reads, validates, and checks the selected photo locally for people BEFORE upload (0 network calls on refusal).
    private func prepareCheckedPhoto(from photoURL: URL) async throws -> CheckedPhotoPayload {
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
        let encodedBytes: Data
        let mimeType: String
        if rawData.count >= 3 && rawData[0] == 0xFF && rawData[1] == 0xD8 && rawData[2] == 0xFF {
            encodedBytes = rawData
            mimeType = "image/jpeg"
        } else if rawData.count >= 8 && rawData[0] == 0x89 && rawData[1] == 0x50 && rawData[2] == 0x4E && rawData[3] == 0x47 {
            encodedBytes = rawData
            mimeType = "image/png"
        } else {
            encodedBytes = try await RoomPhotoInput.jpeg(from: rawData)
            mimeType = "image/jpeg"
        }
        let dims = Self.imageDimensions(from: encodedBytes)
        return CheckedPhotoPayload(
            base64: encodedBytes.base64EncodedString(),
            mimeType: mimeType,
            width: dims?.width,
            height: dims?.height
        )
    }

    private func loadSourceRoomBeauty(from roomURL: URL) async throws -> CheckedPhotoPayload {
        guard let beauty = RoomCatalog.beautyURL(in: roomURL),
              let rawData = try? Data(contentsOf: beauty),
              !rawData.isEmpty else {
            throw RoomMakerError.generationFailed("")
        }
        let encodedBytes: Data
        let mimeType: String
        if rawData.count >= 3 && rawData[0] == 0xFF && rawData[1] == 0xD8 && rawData[2] == 0xFF {
            encodedBytes = rawData
            mimeType = "image/jpeg"
        } else if rawData.count >= 8 && rawData[0] == 0x89 && rawData[1] == 0x50 && rawData[2] == 0x4E && rawData[3] == 0x47 {
            encodedBytes = rawData
            mimeType = "image/png"
        } else {
            encodedBytes = try await RoomPhotoInput.jpeg(from: rawData)
            mimeType = "image/jpeg"
        }
        let dims = Self.imageDimensions(from: encodedBytes)
        return CheckedPhotoPayload(
            base64: encodedBytes.base64EncodedString(),
            mimeType: mimeType,
            width: dims?.width,
            height: dims?.height
        )
    }

    private static func imageDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0 else {
            return nil
        }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return orientation >= 5 ? (h, w) : (w, h)
    }

    // MARK: Job lifecycle

    private func runBuild(
        payload: BuildRequestPayload,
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
        progress(RoomCreationProgress(stage: .checking, fraction: 0.05))

        return try await withTaskCancellationHandler {
            try checkNotCancelled(localID: localID)

            // 1. POST <apiBase>/api/rooms/build
            let startedJob = try await postBuild(payload: payload, token: token)
            if let remaining = startedJob.roomsRemaining ?? startedJob.creditsRemaining {
                recordRooms(remaining, for: token)
            }
            let jobId = startedJob.jobId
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
            log("room maker: remote build job \(jobId) created (status=\(startedJob.status ?? "queued"))", secrets: [token])

            // 2. Poll GET <apiBase>/api/rooms/jobs/<jobId>
            var lastStage: String?
            for _ in 0..<configuration.maxPollAttempts {
                try checkNotCancelled(localID: localID)
                let status = try await fetchJobStatus(jobId: jobId, token: token)
                if let remaining = status.roomsRemaining ?? status.creditsRemaining {
                    recordRooms(remaining, for: token)
                }
                if let packs = status.packs {
                    recordPacks(packs)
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
                    let charged = status.roomCharged ?? status.creditCharged ?? status.chargesCredit ?? true
                    return CreatedRoomResult(directory: dir, chargesCredit: charged)

                case "cancelled", "canceled":
                    throw RoomMakerError.cancelled

                case "failed", "error":
                    let code = status.errorCode ?? status.error
                    let mapped = Self.mapErrorCode(code: code, message: status.errorMessage)
                    log("room maker: remote job \(jobId) failed code=\(code ?? "unknown") refunded=\(status.refunded ?? status.creditRefunded ?? false)", secrets: [token])
                    throw mapped

                default:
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

    private func recordRooms(_ remaining: Int, for token: String) {
        lock.withLock { cachedRooms = (token, remaining) }
        configuration.onRoomsUpdated?(remaining)
    }

    private func recordPacks(_ packs: [RemoteRoomPackOption]) {
        guard !packs.isEmpty else { return }
        lock.withLock { cachedPacks = packs }
    }

    // MARK: HTTP helpers

    private func makeRequest(path: String, method: String, token: String) -> URLRequest {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var req = URLRequest(url: configuration.apiBase.appendingPathComponent(clean))
        req.httpMethod = method
        for (header, value) in configuration.extraHeaders.sorted(by: { $0.key < $1.key }) {
            req.setValue(value, forHTTPHeaderField: header)
        }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("mac-app", forHTTPHeaderField: "User-Agent")
        return req
    }

    private func postPreview(payload: PreviewRequestPayload, token: String) async throws -> RemoteRoomPreviewSession {
        var req = makeRequest(path: "api/rooms/preview", method: "POST", token: token)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        guard let decoded = try? JSONDecoder().decode(PreviewResponseDTO.self, from: data),
              !decoded.sessionId.isEmpty else {
            log("room maker: malformed preview response (HTTP \(http.statusCode))", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }
        var items: [RemoteRoomPreviewItem] = []
        if let list = decoded.previews {
            for entry in list {
                guard let bytes = Data(base64Encoded: entry.imageBase64), !bytes.isEmpty else { continue }
                items.append(RemoteRoomPreviewItem(
                    previewId: entry.previewId,
                    variantId: entry.variantId,
                    title: entry.title,
                    subtitle: entry.subtitle,
                    mimeType: entry.mimeType ?? "image/png",
                    imageData: bytes,
                    aspectRatio: entry.aspectRatio ?? "16:9"
                ))
            }
        }
        if items.isEmpty,
           let pid = decoded.previewId,
           let b64 = decoded.previewImageBase64,
           let bytes = Data(base64Encoded: b64), !bytes.isEmpty {
            items.append(RemoteRoomPreviewItem(
                previewId: pid,
                variantId: nil,
                title: nil,
                subtitle: nil,
                mimeType: decoded.previewMimeType ?? "image/png",
                imageData: bytes,
                aspectRatio: "16:9"
            ))
        }
        guard let latest = items.last else {
            log("room maker: preview response contained no decodable preview image", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }
        let remaining = decoded.roomsRemaining ?? decoded.creditsRemaining
        if let remaining {
            recordRooms(remaining, for: token)
        }
        if let packs = decoded.packs {
            recordPacks(packs)
        }
        let used = decoded.previewsUsed ?? items.count
        let maxP = decoded.maxPreviews ?? max(used, 5)
        let remP = decoded.previewsRemaining ?? max(0, maxP - used)
        return RemoteRoomPreviewSession(
            sessionId: decoded.sessionId,
            kind: decoded.kind ?? payload.kind ?? "words",
            previews: items,
            latestPreview: latest,
            previewsUsed: used,
            previewsRemaining: remP,
            maxPreviews: maxP,
            needsExtend: decoded.needsExtend ?? false,
            roomsRemaining: remaining,
            packs: decoded.packs ?? lastKnownPacks
        )
    }

    private func postBuild(payload: BuildRequestPayload, token: String) async throws -> BuildResponseDTO {
        var req = makeRequest(path: "api/rooms/build", method: "POST", token: token)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        guard let decoded = try? JSONDecoder().decode(BuildResponseDTO.self, from: data), !decoded.jobId.isEmpty else {
            log("room maker: malformed build response (HTTP \(http.statusCode))", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }
        return decoded
    }

    private func fetchJobStatus(jobId: String, token: String) async throws -> JobStatusResponseDTO {
        let safeJobId = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let req = makeRequest(path: "api/rooms/jobs/\(safeJobId)", method: "GET", token: token)
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        guard let decoded = try? JSONDecoder().decode(JobStatusResponseDTO.self, from: data) else {
            log("room maker: malformed job status response for \(jobId)", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }
        return decoded
    }

    private func sendCancel(jobId: String, token: String) async {
        let safeJobId = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let req = makeRequest(path: "api/rooms/jobs/\(safeJobId)/cancel", method: "POST", token: token)
        do {
            let (data, response) = try await session.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let decoded = try? JSONDecoder().decode(CancelResponseDTO.self, from: data),
               let remaining = decoded.roomsRemaining ?? decoded.creditsRemaining {
                recordRooms(remaining, for: token)
            }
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
        if let remaining = payload?.roomsRemaining ?? payload?.creditsRemaining {
            recordRooms(remaining, for: token)
        }
        if let packs = payload?.packs {
            recordPacks(packs)
        }
        log("room maker: remote HTTP \(statusCode) code=\(code ?? "none")", secrets: [token])
        if code == "preview_cap_reached" {
            return .previewLimitReached(used: payload?.previewsUsed ?? 5, max: payload?.maxPreviews ?? 5)
        }
        switch statusCode {
        case 401:
            return .signInRequired
        case 402:
            recordRooms(payload?.roomsRemaining ?? payload?.creditsRemaining ?? 0, for: token)
            return .upgradeRequired
        case 429:
            return .rateLimited
        case 400, 409, 422:
            return Self.mapErrorCode(code: code, message: payload?.message)
        default:
            return .generationFailed("")
        }
    }

    private static func mapErrorCode(code: String?, message: String?) -> RoomMakerError {
        switch code {
        case "upgrade_required", "paid_plan_required", "no_rooms_remaining", "no_credits_remaining",
             "insufficient_credits", "no_credits", "payment_required":
            return .upgradeRequired
        case "unauthorized", "invalid_token", "token_invalid", "token_expired_or_invalid",
             "auth_required", "sign_in_required":
            return .signInRequired
        case "preview_cap_reached":
            return .previewLimitReached(used: 5, max: 5)
        case "rate_limited", "too_many_requests", "build_already_in_progress":
            return .rateLimited
        default:
            return RoomMakerError.roomgen(code: code, message: message)
        }
    }

    // MARK: Bundle / Pack download & unpack

    private func downloadAndInstallRoom(status: JobStatusResponseDTO, fallbackId: String, token: String) async throws -> URL {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("littleset-room-unpack-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let unpackedDir: URL
        let resolvedRoomId: String
        if let pack = status.roomPack ?? status.result, !pack.files.isEmpty {
            unpackedDir = try unpackInlinePack(pack, into: staging)
            resolvedRoomId = pack.roomId
        } else if let bundleString = status.bundleUrl, let bundleURL = URL(string: bundleString), isAllowedDownloadURL(bundleURL) {
            let bytes = try await downloadBytes(from: bundleURL, token: token)
            unpackedDir = try unpackArchive(bytes: bytes, into: staging)
            resolvedRoomId = status.roomId ?? fallbackId
        } else if let files = status.files, !files.isEmpty {
            unpackedDir = try await downloadFiles(files, into: staging, token: token)
            resolvedRoomId = status.roomId ?? fallbackId
        } else {
            log("room maker: completed job missing roomPack, bundleUrl, and files", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }

        guard Self.containsNoSymlinks(in: unpackedDir), RoomCatalog.room(at: unpackedDir) != nil else {
            log("room maker: downloaded room failed safety or completeness check", secrets: [token])
            throw RoomMakerError.generationFailed("")
        }

        try fm.createDirectory(at: configuration.roomsDirectory, withIntermediateDirectories: true)
        let baseName = Self.sanitizedRoomFolderName(resolvedRoomId)
        let dest = Self.uniqueDestination(baseName: baseName, in: configuration.roomsDirectory)
        try fm.moveItem(at: unpackedDir, to: dest)
        guard RoomCatalog.owns(dest, under: configuration.roomsDirectory), RoomCatalog.room(at: dest) != nil else {
            try? fm.removeItem(at: dest)
            throw RoomMakerError.generationFailed("")
        }
        return dest
    }

    private func unpackInlinePack(_ pack: InlineRoomPackDTO, into staging: URL) throws -> URL {
        let fm = FileManager.default
        let dir = staging.appendingPathComponent("room", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let rootPath = dir.standardizedFileURL.resolvingSymlinksInPath().path

        for (relPath, entry) in pack.files.sorted(by: { $0.key < $1.key }) {
            guard let target = Self.safeRelativeDestination(relPath, under: dir, resolvedRootPath: rootPath),
                  let bytes = Data(base64Encoded: entry.base64) else {
                throw RoomMakerError.generationFailed("")
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
        }
        return dir
    }

    private static func safeRelativeDestination(_ relPath: String, under root: URL, resolvedRootPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/"), !relPath.contains("\\") else { return nil }
        let parts = relPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." { return nil }
        }
        var target = root
        for part in parts {
            target = target.appendingPathComponent(String(part))
        }
        let resolvedTarget = target.standardizedFileURL.path
        guard resolvedTarget.hasPrefix(resolvedRootPath + "/") else { return nil }
        return target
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
        // Never send the user's signed plan token or extra API headers to third-party storage hosts.
        if url.host == configuration.apiBase.host && url.scheme == configuration.apiBase.scheme {
            for (header, value) in configuration.extraHeaders.sorted(by: { $0.key < $1.key }) {
                req.setValue(value, forHTTPHeaderField: header)
            }
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, http) = try await send(req, token: token)
        guard (200...299).contains(http.statusCode), !data.isEmpty else {
            throw mapHTTPFailure(statusCode: http.statusCode, data: data, token: token)
        }
        return data
    }

    private func downloadFiles(_ files: [String: String], into staging: URL, token: String) async throws -> URL {
        let fm = FileManager.default
        let dir = staging.appendingPathComponent("room", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let rootPath = dir.standardizedFileURL.resolvingSymlinksInPath().path
        for (name, urlString) in files.sorted(by: { $0.key < $1.key }) {
            guard let target = Self.safeRelativeDestination(name, under: dir, resolvedRootPath: rootPath),
                  let url = URL(string: urlString), isAllowedDownloadURL(url) else {
                throw RoomMakerError.generationFailed("")
            }
            let bytes = try await downloadBytes(from: url, token: token)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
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
        let allSecrets = secrets + Array(configuration.extraHeaders.values)
        RoomMakerLog.write(SecretScrubber.scrub(line, secrets: allSecrets))
    }
}
