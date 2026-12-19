// Remote room creation for shipping builds: talks to the Little Set server using the user's signed plan token.
// Screen each photo locally before uploading it, including the beauty image of a local-only room.
//
// Two-stage server contract ("preview first, then build"):
//   GET  /api/rooms/balance          -> remaining rooms & add-on packs
//   POST /api/rooms/generate, refine, preview -> new sessions, re-rolls and edits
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
    let owner: String?
    /// Known remaining custom rooms, or nil when server-authoritative for an active paid account.
    /// Zero blocks locally with zero network calls and shows the buy-more-rooms screen.
    let roomsRemaining: Int?

    /// Backwards-compatible alias for callers using the previous property name.
    var creditsRemaining: Int? { roomsRemaining }

    init(plan: EffectivePlan, signedPlanToken: String?, roomsRemaining: Int? = nil, owner: String? = nil) {
        self.owner = owner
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
    var referenceUsesPalette = false
}

/// Response snapshot from GET /api/rooms/balance.
struct RemoteRoomBalance: Sendable, Equatable {
    let roomsRemaining: Int
    let roomsReserved: Int
    let totalPurchased: Int
    let totalSpent: Int
    let packs: [RemoteRoomPackOption]
}

/// Photo privacy checks run on the Mac before any image is uploaded.
protocol LocalPhotoPersonDetector: Sendable {
    func containsPerson(in imageData: Data) throws -> Bool
    func privacyRegions(in imageData: Data) throws -> [CGRect]
}

extension LocalPhotoPersonDetector {
    func privacyRegions(in imageData: Data) throws -> [CGRect] {
        try containsPerson(in: imageData) ? [CGRect(x: 0, y: 0, width: 1, height: 1)] : []
    }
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
        let (humans, faces) = try detections(in: imageData)
        return humans.contains { $0.confidence >= minConfidence && $0.boundingBox.width * $0.boundingBox.height >= minHumanArea }
            || faces.contains { $0.confidence >= minConfidence && $0.boundingBox.width * $0.boundingBox.height >= minFaceArea }
    }

    func privacyRegions(in imageData: Data) throws -> [CGRect] {
        let (humans, faces) = try detections(in: imageData)
        let bodies = humans.map(\.boundingBox)
        var regions = bodies.map { $0.insetBy(dx: -max(0.025, $0.width * 0.25), dy: -max(0.025, $0.height * 0.20)) }
        for face in faces.map(\.boundingBox) {
            let head = face.insetBy(dx: -max(0.025, face.width * 0.60), dy: -max(0.025, face.height * 0.55))
            if regions.contains(where: { $0.contains(head) }) { continue }
            // A face without a body result might belong to a person partly outside the frame.
            // Cover the figure below it too, instead of masking just the visible face.
            regions.append(CGRect(x: head.minX - face.width, y: 0,
                                  width: head.width + 2 * face.width, height: head.maxY))
        }
        return regions
    }

    private func detections(in imageData: Data) throws -> ([VNHumanObservation], [VNFaceObservation]) {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete else {
            throw RoomMakerError.photoUnusable("")
        }
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let faces = VNDetectFaceRectanglesRequest()
        // Leave the GPU available for the live camera while screening an upload.
        for request: VNRequest in [humans, faces] {
            for (stage, devices) in try request.supportedComputeStageDevices {
                let cpu = devices.first { device in
                    if case .cpu = device { return true }
                    return false
                }
                guard let cpu else {
                    throw RoomMakerError.photoUnusable("")
                }
                request.setComputeDevice(cpu, for: stage)
            }
        }
        let handler = VNImageRequestHandler(data: imageData, options: [:])
        do {
            try handler.perform([humans, faces])
        } catch {
            throw RoomMakerError.photoUnusable("")
        }
        return (humans.results ?? [], faces.results ?? [])
    }
}

final class RemoteRoomMaker: RoomMaker, @unchecked Sendable {
    struct Configuration: Sendable {
        let apiBase: URL
        let extraHeaders: [String: String]
        let roomsDirectory: URL
        let accountState: @Sendable () async -> RemoteRoomAccountState
        let roomToken: (@Sendable (String?) async throws -> String)?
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
            roomToken: (@Sendable (String?) async throws -> String)? = nil,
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
            self.roomToken = roomToken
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
        var cancelURL: URL?
        var cancelled = false
    }

    fileprivate struct PhotoUpload: Encodable, Sendable {
        let photoBase64: String
        let photoMimeType = "image/jpeg"
        let paletteOnly: Bool?
    }

    private struct PreparedPhoto: Sendable {
        let data: Data
        var usesPalette = false

        var upload: PhotoUpload {
            PhotoUpload(photoBase64: data.base64EncodedString(), paletteOnly: usesPalette ? true : nil)
        }
    }

    fileprivate struct PreviewRequestPayload: Encodable, Sendable {
        var requestId: String?
        var sessionId: String?
        var basePreviewId: String?
        var kind: String?
        var prompt: String?
        var editPrompt: String?
        var photoBase64: String?
        var photoMimeType: String?
        var photos: [PhotoUpload]?
        var localPersonCheckPassed: Bool?
        var sourceRoomId: String?
        var sourceDayBase64: String?
        var sourceDayMimeType: String?
        var aspectRatio: String?
        var previewCount: Int?
        var referencePaletteOnly: Bool?
    }

    /// Holds only the prepared request, so a retry sends the same pixels even if the original file changes.
    final class InitialPreviewAttempt: @unchecked Sendable {
        fileprivate struct Prepared: Sendable {
            var payload: PreviewRequestPayload
            let body: Data
            let usesPalette: Bool
            let owner: String?

            init(payload: PreviewRequestPayload, usesPalette: Bool, owner: String?) throws {
                body = try RemoteRoomMaker.encode(payload)
                self.payload = payload
                self.payload.photoBase64 = nil
                self.payload.photos = nil
                self.payload.sourceDayBase64 = nil
                self.usesPalette = usesPalette
                self.owner = owner
            }
        }

        fileprivate let id = UUID().uuidString.lowercased()
        private let lock = NSLock()
        private var prepared: Prepared?

        fileprivate var cached: Prepared? { lock.withLock { prepared } }

        fileprivate func prepare(_ payload: PreviewRequestPayload, usesPalette: Bool, owner: String?) throws -> Prepared {
            try lock.withLock {
                if let prepared { return prepared }
                var payload = payload
                payload.requestId = id
                let request = try Prepared(payload: payload, usesPalette: usesPalette, owner: owner)
                prepared = request
                return request
            }
        }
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
        let pollUrl: String?
        let cancelUrl: String?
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
        let expiresAt: Int64?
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
        let retryAfterSeconds: Int?
        let maxCharacters: Int?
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
    private var cancellation: Task<Void, Never>?
    private var owner: String?
    private var syncing = false
    private var deleting = Set<String>()
    private var cachedRooms: Int?
    private var cachedPacks: [RemoteRoomPackOption] = []

    init(configuration: Configuration) {
        self.configuration = configuration
        let cfg = configuration.sessionConfiguration
        cfg.timeoutIntervalForRequest = 120
        cfg.urlCredentialStorage = nil
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    /// Last server-reported remaining rooms count for the current account, if any.
    var lastKnownRoomsRemaining: Int? {
        lock.withLock { cachedRooms }
    }

    /// Backwards-compatible alias for lastKnownRoomsRemaining.
    var lastKnownCreditsRemaining: Int? { lastKnownRoomsRemaining }

    /// Last server-advertised add-on room packs, if any.
    var lastKnownPacks: [RemoteRoomPackOption] {
        lock.withLock { cachedPacks }
    }

    // MARK: Two-Stage Server API (Preview First, Then Build)

    func fetchBalance() async throws -> RemoteRoomBalance {
        let decoded: BalanceResponseDTO = try await json(endpoint("balance"))
        guard let remaining = decoded.roomsRemaining ?? decoded.creditsRemaining else { throw invalidResponse }
        recordRooms(remaining, packs: decoded.packs)
        return RemoteRoomBalance(
            roomsRemaining: remaining,
            roomsReserved: decoded.roomsReserved ?? 0,
            totalPurchased: decoded.totalPurchased ?? 0,
            totalSpent: decoded.totalSpent ?? 0,
            packs: decoded.packs ?? lastKnownPacks
        )
    }

    func checkout(packId: String) async throws -> URL {
        struct Checkout: Decodable {
            let url: URL
            let packId: String
        }
        guard ["pack_5", "pack_15"].contains(packId) else { throw invalidResponse }
        let checkout: Checkout = try await json(endpoint("packs/checkout"), method: "POST",
                                                body: Self.encode(["packId": packId]))
        guard checkout.packId == packId, checkout.url.scheme == "https", checkout.url.host != nil,
              checkout.url.user == nil, checkout.url.password == nil else { throw invalidResponse }
        return checkout.url
    }

    func createPreview(prompt: String, aspectRatio: String = "16:9", count: Int = 1,
                       attempt: InitialPreviewAttempt? = nil) async throws -> RemoteRoomPreviewSession {
        if let cached = attempt?.cached { return try await postInitialPreview(cached, retrying: true) }
        return try await submitInitialPreview(.init(kind: "words", prompt: Self.checkedPrompt(prompt), aspectRatio: aspectRatio,
                                                    previewCount: count == 1 ? nil : count), attempt: attempt)
    }

    func createPreview(photoURL: URL, hint: String?, improved: Bool = false,
                       aspectRatio: String? = nil) async throws -> RemoteRoomPreviewSession {
        let prompt = try Self.optionalPrompt(hint)
        let photo = try await prepareCheckedPhoto(from: .file(photoURL)).upload
        return try await postPreview(.init(kind: improved ? "photo_improved" : "photo", prompt: prompt,
                                           photoBase64: photo.photoBase64, photoMimeType: photo.photoMimeType,
                                           localPersonCheckPassed: true, aspectRatio: aspectRatio))
    }

    func createReferencePreview(photoURL: URL, hint: String?, count: Int = 1) async throws -> RemoteRoomPreviewSession {
        try await createReferencePreview(photo: .file(photoURL), hint: hint, count: count)
    }

    func createReferencePreview(photo: RoomPhotoInput, hint: String?, count: Int = 1) async throws -> RemoteRoomPreviewSession {
        try await createReferencePreview(photos: [photo], hint: hint, count: count)
    }

    func createReferencePreview(photos: [RoomPhotoInput], hint: String?, count: Int = 1,
                                paletteOnly: Bool = false,
                                attempt: InitialPreviewAttempt? = nil) async throws -> RemoteRoomPreviewSession {
        if let cached = attempt?.cached { return try await postInitialPreview(cached, retrying: true) }
        guard (1...3).contains(photos.count) else { throw RoomMakerError.unsupportedPhoto }
        let prompt = try Self.optionalPrompt(hint)
        let multiple = photos.count > 1
        var remaining = Self.maxPhotoBytes
        var gallery: [PhotoUpload] = []
        var usesPalette = paletteOnly
        for (index, photo) in photos.enumerated() {
            let slots = photos.count - index
            // Round to whole base64 groups. Any unused space passes to later photos.
            let limit = multiple ? (remaining / slots / 3) * 3 : Self.maxPhotoBytes
            let prepared = try await prepareCheckedPhoto(from: photo, redactingPeople: true,
                                                        byteLimit: limit, paletteOnly: paletteOnly)
            try Task.checkCancellation()
            let upload = prepared.upload
            remaining -= upload.photoBase64.utf8.count / 4 * 3
            usesPalette = usesPalette || prepared.usesPalette
            gallery.append(upload)
        }
        let single = multiple ? nil : gallery.first
        return try await submitInitialPreview(.init(
            kind: "reference", prompt: prompt, photoBase64: single?.photoBase64, photoMimeType: single?.photoMimeType,
            photos: multiple ? gallery : nil, localPersonCheckPassed: true, previewCount: count == 1 ? nil : count,
            referencePaletteOnly: paletteOnly || (!multiple && usesPalette) ? true : nil
        ), usesPalette: usesPalette, attempt: attempt)
    }

    func createEditPreview(sourceRoomURL: URL, prompt: String,
                           aspectRatio: String = "16:9",
                           attempt: InitialPreviewAttempt? = nil) async throws -> RemoteRoomPreviewSession {
        if let cached = attempt?.cached { return try await postInitialPreview(cached, retrying: true) }
        let text = try Self.checkedPrompt(prompt)
        let id = sourceRoomURL.lastPathComponent
        var payload = PreviewRequestPayload(kind: "edit", prompt: text, sourceRoomId: id, aspectRatio: aspectRatio)
        // Only a successful library lookup can establish that the source is local-only.
        if try await !libraryIDs().contains(id) {
            guard let beauty = RoomCatalog.beautyURL(in: sourceRoomURL) else { throw invalidResponse }
            let photo = try await prepareCheckedPhoto(from: .file(beauty)).upload
            payload.sourceDayBase64 = photo.photoBase64
            payload.sourceDayMimeType = photo.photoMimeType
            payload.localPersonCheckPassed = true
        }
        return try await submitInitialPreview(payload, attempt: attempt)
    }

    func rerollPreview(sessionId: String, prompt: String? = nil) async throws -> RemoteRoomPreviewSession {
        try await postPreview(.init(sessionId: sessionId, prompt: Self.optionalPrompt(prompt)))
    }

    func editPreview(sessionId: String, basePreviewId: String? = nil,
                     editPrompt: String) async throws -> RemoteRoomPreviewSession {
        try await postPreview(.init(sessionId: sessionId, basePreviewId: basePreviewId,
                                    editPrompt: Self.checkedPrompt(editPrompt)))
    }

    func buildRoom(sessionId: String, previewId: String, displayName: String? = nil,
                   progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        guard (displayName?.utf16.count ?? 0) <= 80 else { throw RoomMakerError.promptTooLong(maxCharacters: 80) }
        let payload = BuildRequestPayload(sessionId: sessionId, previewId: previewId, displayName: displayName)
        let body = try Self.encode(payload, limit: 4096)
        return try await runBuild(body: body, progress: progress)
    }

    func cancelBuild(jobId: String) async throws -> (refunded: Bool, roomsRemaining: Int?) {
        try await cancel(jobURL(jobId).appending(path: "cancel"))
    }

    func cancelPreviewSession(sessionId: String) async throws {
        let body = try Self.encode(["sessionId": sessionId], limit: 4096)
        let decoded: CancelResponseDTO = try await json(
            endpoint("preview").appending(path: "cancel"), method: "POST", body: body
        )
        guard decoded.refunded == true || decoded.creditRefunded == true,
              let remaining = decoded.roomsRemaining ?? decoded.creditsRemaining else { throw invalidResponse }
        recordRooms(remaining)
    }

    private func cancel(_ url: URL) async throws -> (refunded: Bool, roomsRemaining: Int?) {
        let decoded: CancelResponseDTO = try await json(url, method: "POST")
        let remaining = decoded.roomsRemaining ?? decoded.creditsRemaining
        recordRooms(remaining)
        return (decoded.refunded ?? decoded.creditRefunded ?? false, remaining)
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
        _ = try await prepareCheckedPhoto(from: .file(photoURL))
        throw RoomMakerError.comingSoon
    }

    func buildVariant(id: String, sessionDir: String, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        throw RoomMakerError.comingSoon
    }

    func discardVariants(sessionDir: String) {}

    func cancelCurrentJob() {
        let url = lock.withLock { () -> URL? in
            guard active?.cancelled == false else { return nil }
            active?.cancelled = true
            return active?.cancelURL
        }
        if let url { sendCancel(url) }
    }

    private func sendCancel(_ url: URL) {
        let task = Task {
            do { _ = try await cancel(url) }
            catch { _ = try? await fetchBalance() }
        }
        lock.withLock { cancellation = task }
    }

    func waitForCancellation() async {
        let task = lock.withLock { cancellation }
        await task?.value
    }

    private func runBuild(body: Data, progress: @escaping RoomProgressHandler) async throws -> CreatedRoomResult {
        let id = UUID()
        try lock.withLock {
            guard active == nil else { throw RoomMakerError.conflict }
            active = ActiveJob(id: id)
        }
        defer { lock.withLock { active = nil } }
        progress(.init(stage: .checking, fraction: 0.05))
        return try await withTaskCancellationHandler {
            try checkNotCancelled(localID: id)
            // Keep the acceptance response alive through cancellation so the server can release the hold.
            let job = try await Task<BuildResponseDTO, Error> {
                try await json(endpoint("build"), method: "POST", body: body, reportsOutcome: true)
            }.value
            guard !job.jobId.isEmpty else { throw invalidResponse }
            recordRooms(job.roomsRemaining ?? job.creditsRemaining)
            let fallback = jobURL(job.jobId)
            let pollURL = try resolved(job.pollUrl, fallback: fallback)
            let cancelURL = try resolved(job.cancelUrl, fallback: fallback.appending(path: "cancel"))
            let alreadyCancelled = lock.withLock {
                active?.cancelURL = cancelURL
                return active?.cancelled == true
            }
            if alreadyCancelled {
                sendCancel(cancelURL)
                throw RoomMakerError.cancelled
            }
            for _ in 0..<configuration.maxPollAttempts {
                try checkNotCancelled(localID: id)
                let status: JobStatusResponseDTO
                do { status = try await json(pollURL) }
                catch RoomMakerError.notFound, RoomMakerError.expired {
                    // Library IDs cannot identify which build finished. Never select an unrelated room.
                    try await syncLibrary()
                    throw RoomMakerError.jobExpired
                }
                try checkNotCancelled(localID: id)
                guard status.jobId == nil || status.jobId == job.jobId else { throw invalidResponse }
                recordRooms(status.roomsRemaining ?? status.creditsRemaining, packs: status.packs)
                let fraction = (status.fraction ?? status.progress).map { min(1, max(0, $0)) }
                progress(.init(stage: status.stage.flatMap(RoomCreationStage.init(roomgen:)), fraction: fraction))
                switch status.status.lowercased() {
                case "completed", "done", "succeeded":
                    progress(.init(stage: .finishing, fraction: 0.95))
                    let dir = try await downloadAndInstallRoom(status: status)
                    let charged = status.roomCharged ?? status.creditCharged ?? status.chargesCredit ?? true
                    return CreatedRoomResult(directory: dir, chargesCredit: charged)
                case "cancelled", "canceled": throw RoomMakerError.cancelled
                case "failed", "error":
                    throw RoomRequestFailure(reason: Self.mapErrorCode(status.errorCode ?? status.error),
                                             refunded: status.refunded == true || status.creditRefunded == true,
                                             buildNotRunning: true)
                case "queued", "running":
                    do { try await Task.sleep(for: configuration.pollInterval) }
                    catch { throw RoomMakerError.cancelled }
                default: throw invalidResponse
                }
            }
            throw RoomMakerError.networkUnavailable("")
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

    static let maxPromptCharacters = 4_000

    static func checkedPrompt(_ prompt: String) throws -> String {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw RoomMakerError.emptyPrompt }
        guard prompt.utf16.count <= maxPromptCharacters else { throw RoomMakerError.promptTooLong(maxCharacters: maxPromptCharacters) }
        if text.range(of: #"\b(?:pornographic|pornography|sexually explicit|nike logo|logo de nike)\b"#,
                      options: [.regularExpression, .caseInsensitive]) != nil {
            throw RoomMakerError.policyRefused("")
        }
        return text
    }

    private static func optionalPrompt(_ value: String?) throws -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return try checkedPrompt(value)
    }

    static func encode(_ payload: some Encodable, limit: Int = 4_400_000) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(payload)
        guard data.count <= limit else { throw RoomMakerError.payloadTooLarge }
        return data
    }

    static let maxPhotoBytes = 3 * 1024 * 1024

    static func validatePhoto(_ data: Data) throws {
        guard data.count <= maxPhotoBytes else { throw RoomMakerError.payloadTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw RoomMakerError.photoUnusable("") }
        try validatePixels(width: width, height: height)
    }

    static func validatePixels(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= 32_000_000 / height else { throw RoomMakerError.payloadTooLarge }
    }

    private func prepareCheckedPhoto(from input: RoomPhotoInput, redactingPeople: Bool = false,
                                     byteLimit: Int = RemoteRoomMaker.maxPhotoBytes,
                                     paletteOnly: Bool = false) async throws -> PreparedPhoto {
        let detector = configuration.personDetector
        let preparation = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let image = try RoomPhotoImage.thumbnail(from: input, maximumSide: RoomPhotoImage.uploadSide)
            let jpeg = try RoomPhotoImage.encodeJPEG(image, byteLimit: byteLimit)
            try Task.checkCancellation()
            let prepared: (data: Data, usesPalette: Bool)
            if redactingPeople {
                prepared = try Self.prepareReferencePixels(image, jpeg: jpeg, detector: detector,
                                                           byteLimit: byteLimit, paletteOnly: paletteOnly)
            } else {
                if try detector.containsPerson(in: jpeg) { throw RoomMakerError.personInPhoto("") }
                prepared = (jpeg, false)
            }
            try Task.checkCancellation()
            try Self.validatePhoto(prepared.data)
            return PreparedPhoto(data: prepared.data, usesPalette: prepared.usesPalette)
        }
        return try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: {
            preparation.cancel()
        }
    }

    private static func prepareReferencePixels(
        _ image: CGImage, jpeg: Data, detector: any LocalPhotoPersonDetector, byteLimit: Int, paletteOnly: Bool
    ) throws -> (data: Data, usesPalette: Bool) {
        do {
            let regions = try detector.privacyRegions(in: jpeg)
            guard paletteOnly || !regions.isEmpty else { return (jpeg, false) }
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw RoomMakerError.referencePrivacy }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let transform = CGAffineTransform(scaleX: bounds.width, y: bounds.height)
            let covers = regions.map { $0.applying(transform).integral.intersection(bounds) }
            guard covers.allSatisfy({ !$0.isNull && !$0.isEmpty }) else { throw RoomMakerError.referencePrivacy }
            let coverage = Self.coveredArea(covers) / (bounds.width * bounds.height)
            guard coverage < 0.90 else { throw RoomMakerError.referencePrivacy }
            context.draw(image, in: bounds)
            context.setFillColor(red: 0.48, green: 0.48, blue: 0.48, alpha: 1)
            context.fill(covers)
            guard let masked = context.makeImage() else { throw RoomMakerError.referencePrivacy }
            let usesPalette = paletteOnly || coverage > 0.55
            let output = usesPalette ? try Self.referencePalette(from: masked, space: space) : masked
            let safe = try RoomPhotoImage.encodeJPEG(output, byteLimit: byteLimit)
            guard try detector.privacyRegions(in: safe).isEmpty else { throw RoomMakerError.referencePrivacy }
            return (safe, usesPalette)
        } catch {
            throw RoomMakerError.referencePrivacy
        }
    }

    static func coveredArea(_ rectangles: [CGRect]) -> CGFloat {
        let edges = Set(rectangles.flatMap { [$0.minX, $0.maxX] }).sorted()
        var area: CGFloat = 0
        for (left, right) in zip(edges, edges.dropFirst()) {
            let spans = rectangles.filter { $0.minX < right && left < $0.maxX }.sorted { $0.minY < $1.minY }
            var top: CGFloat = 0
            for span in spans {
                area += max(0, span.maxY - max(top, span.minY)) * (right - left)
                top = max(top, span.maxY)
            }
        }
        return area
    }

    private static func referencePalette(from masked: CGImage, space: CGColorSpace) throws -> CGImage {
        // A low-resolution aggregate removes all recognizable detail. Quantiles
        // discard the input layout, and no original pixel is reused as an image.
        let side = 8
        let bitmap = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let sample = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side * 4, space: space, bitmapInfo: bitmap),
              let palette = CGContext(data: nil, width: 240, height: 80, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: bitmap)
        else { throw RoomMakerError.referencePrivacy }
        sample.interpolationQuality = .high
        sample.draw(masked, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let buffer = sample.data?.assumingMemoryBound(to: UInt8.self) else { throw RoomMakerError.referencePrivacy }
        let sampled = (0 ..< side * side).map { i in
            (Int(buffer[i * 4]), Int(buffer[i * 4 + 1]), Int(buffer[i * 4 + 2]))
        }
        let colours = sampled.filter { rgb in [rgb.0, rgb.1, rgb.2].contains { abs($0 - 122) > 8 } }
            .sorted { 3 * $0.0 + 6 * $0.1 + $0.2 < 3 * $1.0 + 6 * $1.1 + $1.2 }
        guard colours.count >= 6 else { throw RoomMakerError.referencePrivacy }
        for index in 0 ..< 3 {
            let stripe = colours[index * colours.count / 3 ..< (index + 1) * colours.count / 3]
            let average = stripe.reduce((0, 0, 0)) { ($0.0 + $1.0, $0.1 + $1.1, $0.2 + $1.2) }
            let divisor = CGFloat(stripe.count) * 255
            palette.setFillColor(red: CGFloat(average.0) / divisor, green: CGFloat(average.1) / divisor,
                                 blue: CGFloat(average.2) / divisor, alpha: 1)
            palette.fill(CGRect(x: index * 80, y: 0, width: 80, height: 80))
        }
        guard let image = palette.makeImage() else { throw RoomMakerError.referencePrivacy }
        return image
    }

    private func submitInitialPreview(_ payload: PreviewRequestPayload, usesPalette: Bool = false,
                                      attempt: InitialPreviewAttempt?) async throws -> RemoteRoomPreviewSession {
        guard let attempt else {
            var preview = try await postPreview(payload)
            preview.referenceUsesPalette = usesPalette
            return preview
        }
        let owner = await configuration.accountState().owner
        let request = try attempt.prepare(payload, usesPalette: usesPalette, owner: owner)
        return try await postInitialPreview(request, retrying: false)
    }

    private func postInitialPreview(_ request: InitialPreviewAttempt.Prepared,
                                    retrying: Bool) async throws -> RemoteRoomPreviewSession {
        if retrying, await configuration.accountState().owner != request.owner {
            throw RoomMakerError.conflict
        }
        do {
            var preview = try await postPreview(request.payload, body: request.body, retryingInitial: retrying)
            preview.referenceUsesPalette = request.usesPalette
            return preview
        } catch let reason as RoomMakerError where request.payload.requestId != nil {
            switch reason {
            case .networkUnavailable, .generationFailed, .incompleteVariants:
                throw RoomRequestFailure(reason: reason, refunded: false, retrySamePreview: true)
            default:
                throw reason
            }
        }
    }

    private func postPreview(_ payload: PreviewRequestPayload, body: Data? = nil,
                             retryingInitial: Bool = false) async throws -> RemoteRoomPreviewSession {
        let route = payload.sessionId != nil ? "preview" : (payload.kind == "edit" ? "refine" : "generate")
        let decoded: PreviewResponseDTO = try await json(endpoint(route), method: "POST", body: body ?? Self.encode(payload),
                                                         reserving: payload.sessionId == nil && !retryingInitial, reportsOutcome: true,
                                                         retriableInitial: payload.requestId != nil)
        guard !decoded.sessionId.isEmpty, payload.sessionId == nil || decoded.sessionId == payload.sessionId else {
            throw invalidResponse
        }
        let remaining = decoded.roomsRemaining ?? decoded.creditsRemaining
        recordRooms(remaining, packs: decoded.packs)
        let expectsVariants = payload.sessionId == nil && payload.kind == "photo_improved"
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
        if expectsVariants || payload.previewCount == 3 {
            let variants = Set(items.compactMap(\.variantId))
            guard items.count == 3, Set(items.map(\.previewId)).count == 3,
                  !expectsVariants || variants == ["best_day", "makeover", "study"],
                  items.allSatisfy({ item in
                      !item.previewId.isEmpty &&
                          CGImageSourceCreateWithData(item.imageData as CFData, nil).map {
                              CGImageSourceGetStatus($0) == .statusComplete && CGImageSourceGetCount($0) > 0
                          } == true
                  }) else { throw RoomMakerError.incompleteVariants }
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
        guard let latest = items.last else { throw invalidResponse }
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

    private var invalidResponse: RoomMakerError { .generationFailed("") }

    private func endpoint(_ path: String = "") -> URL {
        let root = configuration.apiBase.appending(path: "api/rooms", directoryHint: .notDirectory)
        return path.isEmpty ? root : root.appending(path: path, directoryHint: .notDirectory)
    }

    private func jobURL(_ id: String) -> URL {
        endpoint("jobs").appending(component: id, directoryHint: .notDirectory)
    }

    private func resolved(_ path: String?, fallback: URL) throws -> URL {
        guard let path else { return fallback }
        guard let url = URL(string: path, relativeTo: configuration.apiBase)?.absoluteURL,
              sameOrigin(url) else { throw invalidResponse }
        return url
    }

    private func sameOrigin(_ url: URL) -> Bool {
        let base = configuration.apiBase
        let scheme = base.scheme?.lowercased()
        let port = scheme == "https" ? 443 : 80
        let host = base.host?.lowercased()
        return (scheme == "https" || (scheme == "http" && (host == "localhost" || host == "127.0.0.1")))
            && url.scheme?.lowercased() == scheme && host != nil && url.host?.lowercased() == host
            && (url.port ?? port) == (base.port ?? port) && url.user == nil && url.password == nil
            && url.fragment == nil
    }

    private func authorization(reserving: Bool, replacing rejected: String? = nil) async throws -> String {
        let state = await configuration.accountState()
        let remaining = lock.withLock {
            if owner != state.owner {
                owner = state.owner
                cachedRooms = nil
                cachedPacks = []
            }
            return state.roomsRemaining ?? cachedRooms
        }
        if state.plan == .anonymousFree && state.signedPlanToken == nil { throw RoomMakerError.signInRequired }
        guard state.plan.isUnlimited else { throw RoomMakerError.upgradeRequired }
        if reserving, let remaining, remaining <= 0 { throw RoomMakerError.upgradeRequired }
        if let provider = configuration.roomToken {
            do { return try await provider(rejected) }
            catch AccountAPIError.credentialRevoked { throw RoomMakerError.signInRequired }
            catch AccountAPIError.offline { throw RoomMakerError.networkUnavailable("") }
            catch { throw RoomMakerError.serviceUnavailable }
        }
        guard let token = state.signedPlanToken, !token.isEmpty else { throw RoomMakerError.signInRequired }
        return token
    }

    private func recordRooms(_ remaining: Int?, packs: [RemoteRoomPackOption]? = nil) {
        lock.withLock {
            if let remaining { cachedRooms = remaining }
            if let packs, !packs.isEmpty { cachedPacks = packs }
        }
        if let remaining { configuration.onRoomsUpdated?(remaining) }
    }

    private func json<T: Decodable>(_ url: URL, method: String = "GET", body: Data? = nil,
                                    reserving: Bool = false, reportsOutcome: Bool = false,
                                    retriableInitial: Bool = false) async throws -> T {
        let data = try await send(url, method: method, body: body, reserving: reserving, reportsOutcome: reportsOutcome,
                                  retriableInitial: retriableInitial)
        guard let result = try? JSONDecoder().decode(T.self, from: data) else { throw invalidResponse }
        return result
    }

    /// Authorize each poll and download independently. A long build can outlive its first token.
    @discardableResult
    private func send(_ url: URL, method: String = "GET", body: Data? = nil,
                      reserving: Bool = false, archive: URL? = nil, reportsOutcome: Bool = false,
                      retriableInitial: Bool = false) async throws -> Data {
        guard sameOrigin(url) else { throw invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        for (header, value) in configuration.extraHeaders { request.setValue(value, forHTTPHeaderField: header) }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue(archive == nil ? "application/json" : "application/zip", forHTTPHeaderField: "Accept")
        request.setValue("mac-app", forHTTPHeaderField: "User-Agent")
        var token = try await authorization(reserving: reserving)
        for attempt in 0...1 {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let data: Data
            let response: URLResponse
            do {
                if let archive {
                    let (file, reply) = try await session.download(for: request, delegate: RejectRedirects())
                    defer { try? FileManager.default.removeItem(at: file) }
                    response = reply
                    if (reply as? HTTPURLResponse)?.statusCode == 200 {
                        guard reply.mimeType == "application/zip",
                              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                              (1...67_174_400).contains(size) else { throw invalidResponse }
                        try FileManager.default.moveItem(at: file, to: archive)
                        return Data()
                    }
                    data = try Data(contentsOf: file)
                } else {
                    (data, response) = try await session.data(for: request, delegate: RejectRedirects())
                }
            } catch let error as RoomMakerError { throw error }
            catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw RoomMakerError.cancelled }
                throw RoomMakerError.networkUnavailable("")
            }
            guard let http = response as? HTTPURLResponse else { throw invalidResponse }
            if http.statusCode == 401, attempt == 0, configuration.roomToken != nil {
                token = try await authorization(reserving: false, replacing: token)
                continue
            }
            guard (200...299).contains(http.statusCode), archive == nil else {
                let reason = mapHTTPFailure(http, data: data)
                let error = try? JSONDecoder().decode(APIErrorPayload.self, from: data)
                if reportsOutcome, error?.refunded == true || error?.creditRefunded == true {
                    throw RoomRequestFailure(reason: reason, refunded: true, buildNotRunning: true)
                }
                let code = error?.code ?? error?.error
                if retriableInitial && (code == "preview_in_progress" || (500...599).contains(http.statusCode)) {
                    let retryReason: RoomMakerError = code == "preview_in_progress" ? .previewInProgress : .serviceUnavailable
                    throw RoomRequestFailure(reason: retryReason, refunded: false, retrySamePreview: true)
                }
                throw reason
            }
            return data
        }
        throw RoomMakerError.signInRequired
    }

    private func mapHTTPFailure(_ response: HTTPURLResponse, data: Data) -> RoomMakerError {
        let payload = try? JSONDecoder().decode(APIErrorPayload.self, from: data)
        let code = payload?.code ?? payload?.error
        let remaining = payload?.roomsRemaining ?? payload?.creditsRemaining
        recordRooms(remaining ?? (response.statusCode == 402 ? 0 : nil), packs: payload?.packs)
        if code == "prompt_too_long" {
            return .promptTooLong(maxCharacters: payload?.maxCharacters ?? Self.maxPromptCharacters)
        }
        if code == "preview_cap_reached" {
            return .previewLimitReached(used: payload?.previewsUsed ?? 5, max: payload?.maxPreviews ?? 5)
        }
        switch response.statusCode {
        case 401: return .signInRequired
        case 402: return .upgradeRequired
        case 403: return code == "invalid_download" ? .expiredTicket : .accessDenied
        case 404: return .notFound
        case 409: return .conflict
        case 410: return .expired
        case 413: return .roomTooLarge
        case 429:
            if code == "build_already_in_progress" { return .conflict }
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? payload?.retryAfterSeconds
            if let seconds, seconds > 0 { return .retryAfter(seconds) }
            return .rateLimited
        case 499: return .cancelled
        case 500, 502, 503: return .serviceUnavailable
        default: return Self.mapErrorCode(code)
        }
    }

    private static func mapErrorCode(_ code: String?) -> RoomMakerError {
        switch code {
        case "room_too_large", "storage_full": return .roomTooLarge
        case "empty_prompt": return .emptyPrompt
        case "invalid_payload", "photo_rejected": return .photoUnusable("")
        case "preview_rejected": return .previewRejected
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
            return RoomMakerError.roomgen(code: code, message: nil)
        }
    }

    // MARK: Cloud library

    private struct Ticket: Decodable {
        let roomId: String
        let bundleUrl: String
        let expiresAt: Int64
    }

    private func libraryIDs() async throws -> [String] {
        struct Library: Decodable { let roomIds: [String] }
        let library: Library = try await json(endpoint())
        return library.roomIds
    }

    private func destination(_ id: String) throws -> URL {
        guard !id.isEmpty, !id.hasPrefix("."), !id.contains("/"), !id.contains("\\"),
              !id.contains("\0") else { throw invalidResponse }
        return configuration.roomsDirectory.appending(component: id, directoryHint: .isDirectory)
    }

    /// Local-only rooms stay available for Refine. Never infer a deletion from a missing library entry.
    @discardableResult
    func syncLibrary() async throws -> [URL] {
        let started = lock.withLock {
            guard !syncing, deleting.isEmpty else { return false }
            syncing = true
            return true
        }
        guard started else { return [] }
        defer { lock.withLock { syncing = false } }
        var added: [URL] = []
        for id in try await libraryIDs() {
            let folder = try destination(id)
            if RoomCatalog.owns(folder, under: configuration.roomsDirectory),
               RoomCatalog.room(at: folder) != nil, RoomCatalog.beautyURL(in: folder) != nil { continue }
            added.append(try await install(id: id))
        }
        return added
    }

    func deleteRoom(_ room: RoomInfo) async throws {
        struct Deleted: Decodable { let deleted: Bool }
        guard room.isUserOwned, let directory = room.directory,
              RoomCatalog.owns(directory, under: configuration.roomsDirectory) else { throw invalidResponse }
        let id = directory.lastPathComponent
        guard lock.withLock({ !syncing && deleting.insert(id).inserted }) else { throw RoomMakerError.conflict }
        defer { lock.withLock { _ = deleting.remove(id) } }
        do {
            let deleted: Deleted = try await json(endpoint().appending(component: id), method: "DELETE")
            guard deleted.deleted else { throw invalidResponse }
        } catch RoomMakerError.notFound {
            // A retry after interrupted local removal is safe.
        }
        try RoomCatalog.delete(room, under: configuration.roomsDirectory)
    }

    private func downloadAndInstallRoom(status: JobStatusResponseDTO) async throws -> URL {
        if let pack = status.roomPack ?? status.result, !pack.files.isEmpty {
            guard pack.checkRoomPassed != false else { throw invalidResponse }
            return try await install(id: pack.roomId, pack: pack)
        }
        guard let id = status.roomId else { throw invalidResponse }
        return try await install(id: id, bundle: status.bundleUrl, expires: status.expiresAt, files: status.files)
    }

    private func install(id: String, bundle: String? = nil, expires: Int64? = nil,
                         pack: InlineRoomPackDTO? = nil, files: [String: String]? = nil) async throws -> URL {
        let fm = FileManager.default
        let destination = try destination(id)
        let root = configuration.roomsDirectory
        let staging = root.appending(component: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let folder: URL
        if let pack {
            folder = try unpackInlinePack(pack, into: staging)
        } else if bundle == nil, let files, !files.isEmpty {
            folder = try await downloadFiles(files, into: staging)
        } else {
            let archive = staging.appending(path: "room.zip")
            try await download(id: id, bundle: bundle, expires: expires, to: archive)
            folder = try RoomArchive.unpack(archive, into: staging)
        }
        try Task.checkCancellation()
        guard RoomCatalog.room(at: folder) != nil, let beauty = RoomCatalog.beautyURL(in: folder),
              let source = CGImageSourceCreateWithURL(beauty as CFURL, nil),
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 480,
              ] as CFDictionary) != nil else { throw invalidResponse }
        // Staging and destination share a volume. Never overwrite an existing personal room.
        if fm.fileExists(atPath: destination.path) {
            guard RoomCatalog.owns(destination, under: root), RoomCatalog.room(at: destination) != nil,
                  RoomCatalog.beautyURL(in: destination) != nil else { throw RoomMakerError.conflict }
        } else {
            try fm.moveItem(at: folder, to: destination)
        }
        return destination
    }

    private func download(id: String, bundle: String?, expires: Int64?, to file: URL) async throws {
        var current = bundle
        var deadline = expires
        for attempt in 0...1 {
            if current == nil || Self.expired(deadline) {
                let ticket: Ticket = try await json(endpoint().appending(component: id).appending(path: "download"))
                guard ticket.roomId == id else { throw invalidResponse }
                current = ticket.bundleUrl
                deadline = ticket.expiresAt
            }
            guard let currentURL = current, let url = URL(string: currentURL), sameOrigin(url) else {
                throw invalidResponse
            }
            do {
                guard !Self.expired(deadline) else { throw RoomMakerError.expiredTicket }
                try await send(url, archive: file)
                return
            } catch RoomMakerError.expiredTicket where attempt == 0 {
                current = nil
            }
        }
        throw RoomMakerError.expiredTicket
    }

    private static func expired(_ milliseconds: Int64?) -> Bool {
        guard let milliseconds else { return false }
        return Double(milliseconds) <= Date().timeIntervalSince1970 * 1000
    }

    private func unpackInlinePack(_ pack: InlineRoomPackDTO, into staging: URL) throws -> URL {
        let fm = FileManager.default
        let dir = staging.appendingPathComponent("room", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        for (relPath, entry) in pack.files.sorted(by: { $0.key < $1.key }) {
            guard let target = RoomArchive.safeDestination(relPath, under: dir),
                  let bytes = Data(base64Encoded: entry.base64) else {
                throw RoomMakerError.generationFailed("")
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
        }
        return dir
    }

    private func downloadFiles(_ files: [String: String], into staging: URL) async throws -> URL {
        let fm = FileManager.default
        let dir = staging.appendingPathComponent("room", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, urlString) in files.sorted(by: { $0.key < $1.key }) {
            guard let target = RoomArchive.safeDestination(name, under: dir),
                  let url = URL(string: urlString), sameOrigin(url) else {
                throw RoomMakerError.generationFailed("")
            }
            let bytes = try await send(url)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
        }
        return dir
    }
}
