// The account state the UI reads, and the one answer the app gates on: `mayUseCallCamera`.
// Rules it enforces:
//  1. Nothing waits for the network. `plan` is a plain property, read from the verified token on disk.
//  2. Scheduled renewal never runs while a call is reading the virtual camera, and at most once a day.
//     `refreshNow` (Check Again, and the app becoming active while not yet bought) asks at once.
//  3. Only the two 401 answers of the renewal route (credential_revoked, credential_invalid) sign the Mac out.
//     Offline, timeouts, 429, 5xx and bad answers keep the cached plan, so they never remove a purchase.
//  4. The plan token is re-verified (signature) every time it is loaded. A copied or edited cache fails the check.
//  5. Signed out, not bought or offline, the room works in the app window. Only the call camera needs a purchase.
import Foundation
import Observation

@MainActor
@Observable
public final class AccountService {
    enum Key {
        static let credential = "device_credential"
        static let entitlement = "entitlement"
    }

    public private(set) var plan: EffectivePlan = .anonymousFree
    public private(set) var claims: EntitlementClaims?
    /// The verified signed plan token (JWT) on disk, or nil when signed out or unverified. Never write this to logs.
    public private(set) var signedPlanToken: String?
    public private(set) var isWorking = false
    public private(set) var message: String?
    public private(set) var isSignedIn = false

    public var isConfigured: Bool { config != nil && verifier != nil }
    /// The website's account page, where the person buys Little Set.
    public var accountPageURL: URL? { config?.baseURL.appendingPathComponent("account") }

    public func checkoutURL(language: AppLanguage) -> URL? {
        guard isSignedIn, !mayUseCallCamera, var url = config?.baseURL else { return nil }
        if language == .es { url.appendPathComponent("es") }
        url.appendPathComponent("account")
        return url.appending(queryItems: [URLQueryItem(name: "checkout", value: "1")])
    }

    /// The only question the app asks: may this Mac send the room to the camera that calls read? True only when bought
    /// (or a subscription is confirmed or in its grace).
    public var mayUseCallCamera: Bool { plan.isUnlimited }

    /// One line per event, for the app's log. Never receives a token, a code or a credential.
    @ObservationIgnored public var log: (String) -> Void = { _ in }
    /// Called on the main actor each time `mayUseCallCamera` changes (sign-in, renewal, sign-out). Not called by `init`.
    @ObservationIgnored public var onCallCameraChange: (Bool) -> Void = { _ in }

    private let config: AccountConfig?
    private let verifier: EntitlementVerifier?
    private let api: (any AccountAPI)?
    private let store: any SecretStore
    private let browser: any AuthorizationBrowser
    private let clock: @Sendable () -> Date
    @ObservationIgnored private var pendingRenewal: Task<Bool, Never>?
    @ObservationIgnored private var renewalTask: Task<Void, Never>?
    @ObservationIgnored private var lastActiveRefresh: Date?
    /// The app becoming active asks the website at most this often.
    public static let activeRefreshInterval: TimeInterval = 60

    public init(
        config: AccountConfig?,
        api: (any AccountAPI)? = nil,
        store: any SecretStore,
        browser: any AuthorizationBrowser,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.verifier = try? config?.verifier()
        self.api = api ?? config.map { WebAccountAPI(baseURL: $0.baseURL) }
        self.store = store
        self.browser = browser
        self.clock = clock
        load()
    }

    // MARK: Reading state (no network)

    public func load() {
        let couldUseCallCamera = mayUseCallCamera
        isSignedIn = ((try? store.read(Key.credential)) ?? nil) != nil
        claims = nil
        signedPlanToken = nil
        if let data = (try? store.read(Key.entitlement)) ?? nil,
           let jwt = String(data: data, encoding: .utf8),
           let verified = try? verifier?.verify(jwt) {
            claims = verified
            if isSignedIn { signedPlanToken = jwt }
        }
        plan = isSignedIn ? PlanResolver.resolve(claims: claims, now: clock()) : .anonymousFree
        if mayUseCallCamera != couldUseCallCamera { onCallCameraChange(mayUseCallCamera) }
    }

    // MARK: Sign in, renew, sign out

    public func signIn() async {
        guard !isWorking else { return }
        guard let config, let verifier, let api else { message = AccountL10n.text("not_configured"); return }
        isWorking = true
        message = nil
        defer { isWorking = false }
        do {
            let pkce = PKCE.generate()
            let state = PKCE.makeState()
            guard let url = config.connectURL(state: state, challenge: pkce.challenge) else { throw SignInError.notConfigured }
            let returned = try await browser.authorize(url: url, callbackScheme: config.callbackScheme)
            let code = try CallbackParser.code(from: returned, expectedState: state)
            let grant = try await api.exchange(code: code, verifier: pkce.verifier, redirectURI: config.redirectURI)
            _ = try verifier.verify(grant.entitlement)      // never store a token that does not verify
            try save(grant)
            load()
            log("account: signed in, plan \(claims?.plan.rawValue ?? "unknown") \(claims?.interval ?? "-")")
        } catch SignInError.cancelled {
            log("account: sign-in cancelled")             // the person closed the browser sheet; not an error
        } catch {
            log("account: sign-in failed: \(Self.describe(error))")
            message = Self.text(for: error)
        }
    }

    /// Call when the app is idle. Renews only when the token is a day old (or missing), and never while a call reads the camera.
    public func renewIfNeeded(isStreaming: Bool) async {
        guard !isStreaming, claims == nil || PlanResolver.shouldRenew(claims: claims, now: clock()) else { return }
        await renew(reportErrors: false)
    }

    /// Asks the website for a new token now, whatever the age of the one on disk: "Check Again" after buying in the browser.
    /// A failure says why in `message` and keeps what this Mac has.
    public func refreshNow() async {
        await renew(reportErrors: true)
    }

    /// The app became active. Signed in and not bought yet: maybe the person just bought in the browser, so ask, at most once a minute.
    public func refreshIfWaitingForPurchase() async {
        guard isSignedIn, !mayUseCallCamera else { return }
        let now = clock()
        if let last = lastActiveRefresh, abs(now.timeIntervalSince(last)) < Self.activeRefreshInterval { return }
        lastActiveRefresh = now
        await renew(reportErrors: false)
    }

    /// Room requests need a fresh server entitlement even for a permanent camera purchase.
    public func roomToken(replacing rejected: String? = nil) async throws -> String {
        guard isSignedIn else { throw AccountAPIError.credentialRevoked }
        let now = clock()
        let age = claims.map { now.timeIntervalSince($0.issuedAt) } ?? .infinity
        let lifetime = claims?.expiresAt.timeIntervalSince(now) ?? 0
        if signedPlanToken == rejected || age >= 840 || lifetime <= 60 {
            guard await renew(reportErrors: false) else {
                throw isSignedIn ? AccountAPIError.unavailable : AccountAPIError.credentialRevoked
            }
        }
        guard let jwt = signedPlanToken, let checked = try verifier?.verify(jwt, requireKnownKey: true),
              checked.plan == .pro, checked.expiresAt > clock(),
              (0..<900).contains(clock().timeIntervalSince(checked.issuedAt)) else {
            throw AccountAPIError.unavailable
        }
        return jwt
    }

    @discardableResult
    private func renew(reportErrors: Bool) async -> Bool {
        if let pendingRenewal { return await pendingRenewal.value }
        guard !isWorking else { return false }
        let task = Task { await self.performRenewal(reportErrors: reportErrors) }
        pendingRenewal = task
        defer { pendingRenewal = nil }
        return await task.value
    }

    private func performRenewal(reportErrors: Bool) async -> Bool {
        guard !isWorking, let api, let verifier else { return false }
        guard let credData = (try? store.read(Key.credential)) ?? nil, let credential = String(data: credData, encoding: .utf8) else { return false }
        isWorking = true
        if reportErrors { message = nil }
        defer { isWorking = false }
        do {
            let grant = try await api.renew(credential: credential)
            guard try store.read(Key.credential) == credData else { return false }
            _ = try verifier.verify(grant.entitlement)
            try save(grant)
            load()
            log("account: renewed, plan \(claims?.plan.rawValue ?? "unknown") \(claims?.interval ?? "-")")
            return true
        } catch AccountAPIError.credentialRevoked {
            guard (try? store.read(Key.credential)) == credData else { return false }
            log("account: the website ended this Mac's sign-in")
            clear()
            message = AccountL10n.text("signed_out")
        } catch {
            // Offline, timeout, 429, 5xx, bad answer: keep what we have. A purchase stays; a subscription keeps its grace period.
            log("account: renewal skipped: \(Self.describe(error))")
            if reportErrors { message = Self.text(for: error) }
        }
        return false
    }

    /// Checks about once an hour; `renewIfNeeded` decides if a renewal is due. The first check waits a little after launch.
    public func startRenewal(firstAfter: Duration = .seconds(20), every: Duration = .seconds(3600),
                             isStreaming: @escaping @MainActor @Sendable () -> Bool = { false }) {
        renewalTask?.cancel()
        renewalTask = Task { [weak self] in
            try? await Task.sleep(for: firstAfter)
            while !Task.isCancelled {
                guard let self else { return }
                await self.renewIfNeeded(isStreaming: isStreaming())
                try? await Task.sleep(for: every)
            }
        }
    }

    public func signOut() {
        clear()
        message = nil
        log("account: signed out")
    }

    private func clear() {
        try? store.delete(Key.credential)
        try? store.delete(Key.entitlement)
        load()
    }

    private func save(_ grant: TokenGrant) throws {
        try store.write(Data(grant.deviceCredential.utf8), for: Key.credential)
        try store.write(Data(grant.entitlement.utf8), for: Key.entitlement)
    }

    // MARK: Text

    static func text(for error: Error) -> String {
        switch error {
        case SignInError.notConfigured: AccountL10n.text("not_configured")
        case SignInError.stateMismatch, SignInError.missingCode: AccountL10n.text("state_mismatch")
        case SignInError.siteRefused: AccountL10n.text("site_refused")
        case SignInError.browserFailed: AccountL10n.text("browser_failed")
        case AccountAPIError.offline: AccountL10n.text("offline")
        case AccountAPIError.unavailable: AccountL10n.text("unavailable")
        default: AccountL10n.text("unknown")
        }
    }

    /// A short name for the log. Error cases only; no token, code or credential.
    static func describe(_ error: Error) -> String {
        switch error {
        case let e as TokenError: "token \(e)"
        case let e as AccountAPIError: "website \(e)"
        case let e as SignInError: "browser \(e)"
        case let e as KeychainError: "keychain \(e.status)"
        default: "\(type(of: error))"
        }
    }
}
