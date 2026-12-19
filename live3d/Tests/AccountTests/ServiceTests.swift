// The account service with a fake browser and a fake website. The free-minutes
// tests are left out because the app does not count minutes yet.
import Testing
import Foundation
@testable import LittleSetAccount

@MainActor
@Suite("Account service")
struct ServiceTests {
    let signer = Signer()
    let clock = Box(t0)

    func make(_ api: FakeAPI = FakeAPI(), browser: FakeBrowser = FakeBrowser(.ok(code: "c1")), store: any SecretStore = InMemoryStore(), configured: Bool = true) -> AccountService {
        let box = clock
        return AccountService(config: configured ? testConfig(signer) : nil, api: api, store: store, browser: browser, clock: { box.current })
    }

    func grant(_ plan: Plan = .pro, issued: Date = t0, credential: String = "cred-1", interval: String? = nil) -> TokenGrant {
        TokenGrant(deviceCredential: credential, entitlement: signer.token(plan: plan, issuedAt: issued, interval: interval))
    }

    @Test("A purchase lets this Mac use the call camera, offline for years, and after a restart with no network")
    func purchaseUnlocksOffline() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro, interval: "once"))
        let store = InMemoryStore()
        let s = make(api, store: store)
        #expect(!s.mayUseCallCamera)
        await s.signIn()
        #expect(s.mayUseCallCamera)
        clock.current = t0.addingTimeInterval(5 * 365 * day)
        await s.renewIfNeeded(isStreaming: false)             // FakeAPI.renewResult is .offline
        let restarted = make(store: store)
        #expect(restarted.mayUseCallCamera)
        #expect(restarted.plan == .pro(email: "person@example.com", confidence: .purchased))
    }

    @Test("A 5xx or no network never removes a purchase; a revoked credential does")
    func purchaseKeptUntilRevoked() async {
        for failure in [AccountAPIError.unavailable, .offline, .malformedResponse] {
            var api = FakeAPI(); api.exchangeResult = .success(grant(.pro, interval: "once")); api.renewResult = .failure(failure)
            let s = make(api)
            await s.signIn()
            await s.refreshNow()
            #expect(s.mayUseCallCamera)
            #expect(s.message != nil)                     // Check Again says why it could not check
        }
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro, interval: "once")); api.renewResult = .failure(.credentialRevoked)
        let s = make(api)
        await s.signIn()
        await s.refreshNow()
        #expect(!s.isSignedIn)
        #expect(!s.mayUseCallCamera)
    }

    @Test("Check Again picks up a purchase made in the browser at once, and reports the change")
    func checkAgain() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.free))
        api.renewResult = .success(grant(.pro, issued: t0.addingTimeInterval(60), interval: "once"))
        let s = make(api)
        let changes = Box<[Bool]>([])
        s.onCallCameraChange = { changes.current.append($0) }
        await s.signIn()
        #expect(!s.mayUseCallCamera)
        clock.current = t0.addingTimeInterval(60)          // the token is a minute old: scheduled renewal would wait a day
        await s.refreshNow()
        #expect(api.renewCalls.current == 1)
        #expect(s.mayUseCallCamera)
        s.signOut()
        #expect(changes.current == [true, false])
    }

    @Test func checkoutRequiresSignInAndUsesTheAppLanguage() async {
        var api = FakeAPI()
        api.exchangeResult = .success(grant(.free))
        api.renewResult = .success(grant(.pro, interval: "once"))
        let account = make(api)
        #expect(account.checkoutURL(language: .en) == nil)
        await account.signIn()
        #expect(account.checkoutURL(language: .en)?.path == "/account")
        #expect(account.checkoutURL(language: .es)?.path == "/es/account")
        #expect(account.checkoutURL(language: .en)?.query == "checkout=1")
        #expect(account.checkoutURL(language: .es)?.query == "checkout=1")
        #expect(account.accountPageURL?.query == nil)
        await account.refreshNow()
        #expect(account.checkoutURL(language: .en) == nil)
    }

    @Test("Becoming active asks at most once a minute, only when signed in and not bought")
    func activeRefresh() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.free)); api.renewResult = .success(grant(.free))
        let s = make(api)
        await s.refreshIfWaitingForPurchase()
        #expect(api.renewCalls.current == 0)                  // signed out: nothing to ask
        await s.signIn()
        await s.refreshIfWaitingForPurchase()
        await s.refreshIfWaitingForPurchase()
        #expect(api.renewCalls.current == 1)
        clock.current = t0.addingTimeInterval(61)
        await s.refreshIfWaitingForPurchase()
        #expect(api.renewCalls.current == 2)

        var bought = FakeAPI(); bought.exchangeResult = .success(grant(.pro, interval: "once"))
        let b = make(bought)
        await b.signIn()
        await b.refreshIfWaitingForPurchase()
        #expect(bought.renewCalls.current == 0)               // bought: nothing to wait for
    }

    @Test("Signed out by default: anonymous Free, nothing gated")
    func signedOutDefault() {
        let s = make()
        #expect(!s.isSignedIn)
        #expect(s.plan == .anonymousFree)
        #expect(s.message == nil)
    }

    @Test("Sign in stores the credential and the plan, and the plan is read back from the verified token")
    func signIn() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro))
        let store = InMemoryStore()
        let s = make(api, store: store)
        await s.signIn()
        #expect(s.isSignedIn)
        #expect(s.plan.isUnlimited)
        #expect(s.plan.email == "person@example.com")
        #expect(try! store.read(AccountService.Key.credential) == Data("cred-1".utf8))
        // A second service on the same store (an app restart) sees the same plan with no network.
        let restarted = make(FakeAPI(), store: store)
        #expect(restarted.isSignedIn)
        #expect(restarted.plan.isUnlimited)
    }

    @Test("The browser opens the connect page with a fresh challenge and the app's return URL")
    func opensConnectPage() async throws {
        let browser = FakeBrowser(.cancel)
        let s = make(browser: browser)
        await s.signIn()
        let url = try #require(browser.openedURL)
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.path == "/desktop/connect")
        #expect(items["redirect_uri"] == "com.example.app://auth")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["code_challenge"]?.count == 43)
        #expect((items["state"]?.count ?? 0) >= 16)
    }

    @Test("A token the app cannot verify is never stored")
    func rejectsForgedGrant() async {
        var api = FakeAPI()
        api.exchangeResult = .success(TokenGrant(deviceCredential: "x", entitlement: Signer().token(kid: "test-1")))   // another key, same kid
        let store = InMemoryStore()
        let s = make(api, store: store)
        await s.signIn()
        #expect(!s.isSignedIn)
        #expect(!s.plan.isUnlimited)
        #expect(s.message != nil)
        #expect(try! store.read(AccountService.Key.credential) == nil)
    }

    @Test("Cancelling the browser is not an error")
    func cancel() async {
        let s = make(browser: FakeBrowser(.cancel))
        await s.signIn()
        #expect(!s.isSignedIn)
        #expect(s.message == nil)
        #expect(!s.isWorking)
    }

    @Test("A browser return with the wrong state is refused and nothing is stored")
    func wrongState() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant())
        let s = make(api, browser: FakeBrowser(.wrongState))
        await s.signIn()
        #expect(!s.isSignedIn)
        #expect(s.message == "The sign-in did not match this request. Try again.")
    }

    @Test("A refused code (400 invalid_grant) leaves the Mac signed out with a message")
    func invalidGrant() async {
        var api = FakeAPI(); api.exchangeResult = .failure(.invalidGrant)
        let s = make(api)
        await s.signIn()
        #expect(!s.isSignedIn)
        #expect(s.message == "Sign-in did not finish. Try again.")
    }

    @Test("A build with no config says so and does nothing")
    func notConfigured() async {
        let s = make(configured: false)
        await s.signIn()
        #expect(!s.isConfigured)
        #expect(s.message == "Sign-in is not set up in this build.")
    }

    @Test("Offline renewal keeps Pro, even after the token expired")
    func offlineKeepsPro() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro))
        let store = InMemoryStore()
        let s = make(api, store: store)
        await s.signIn()
        clock.current = t0.addingTimeInterval(20 * day)       // token expired 13 days ago, still inside the grace
        await s.renewIfNeeded(isStreaming: false)             // FakeAPI.renewResult is .offline
        s.load()
        #expect(s.isSignedIn)
        #expect(s.plan.isUnlimited)
        if case .pro(_, .offlineGrace) = s.plan {} else { Issue.record("expected offline grace, got \(s.plan)") }
    }

    @Test("After the grace the plan reads as lapsed (Free), still signed in, never blocked")
    func lapsedAfterGrace() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro))
        let s = make(api)
        await s.signIn()
        clock.current = t0.addingTimeInterval(38 * day)
        await s.renewIfNeeded(isStreaming: false)
        s.load()
        #expect(s.isSignedIn)
        #expect(s.plan == .lapsed(email: "person@example.com"))
    }

    @Test("Renewal never runs while a call is streaming, nor before the token is a day old")
    func renewTiming() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro)); api.renewResult = .success(grant(.pro, issued: t0.addingTimeInterval(2 * day)))
        let s = make(api)
        await s.signIn()
        clock.current = t0.addingTimeInterval(3_600)
        await s.renewIfNeeded(isStreaming: false)
        #expect(api.renewCalls.current == 0)
        clock.current = t0.addingTimeInterval(2 * day)
        await s.renewIfNeeded(isStreaming: true)
        #expect(api.renewCalls.current == 0)
        await s.renewIfNeeded(isStreaming: false)
        #expect(api.renewCalls.current == 1)
        #expect(api.lastCredential.current == "cred-1")
    }

    @Test("Signed out, renewal sends nothing")
    func noRenewSignedOut() async {
        let api = FakeAPI()
        let s = make(api)
        clock.current = t0.addingTimeInterval(9 * day)
        await s.renewIfNeeded(isStreaming: false)
        #expect(api.renewCalls.current == 0)
    }

    @Test("Renewal stores the rotated credential")
    func rotation() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro))
        api.renewResult = .success(grant(.pro, issued: t0.addingTimeInterval(2 * day), credential: "cred-2"))
        let store = InMemoryStore()
        let s = make(api, store: store)
        await s.signIn()
        clock.current = t0.addingTimeInterval(2 * day)
        await s.renewIfNeeded(isStreaming: false)
        #expect(try! store.read(AccountService.Key.credential) == Data("cred-2".utf8))
        #expect(s.claims?.issuedAt == t0.addingTimeInterval(2 * day))
    }

    @Test("Only an explicit 401 answer signs the user out")
    func revoked() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro)); api.renewResult = .failure(.credentialRevoked)
        let store = InMemoryStore()
        let s = make(api, store: store)
        await s.signIn()
        clock.current = t0.addingTimeInterval(2 * day)
        await s.renewIfNeeded(isStreaming: false)
        #expect(!s.isSignedIn)
        #expect(s.plan == .anonymousFree)
        #expect(s.message != nil)
        #expect(try! store.read(AccountService.Key.credential) == nil)
        #expect(try! store.read(AccountService.Key.entitlement) == nil)
    }

    @Test("A 5xx, a 429, a bad response or no network keeps the user signed in")
    func serverTrouble() async {
        for failure in [AccountAPIError.unavailable, .malformedResponse, .offline, .invalidGrant] {
            var api = FakeAPI(); api.exchangeResult = .success(grant(.pro)); api.renewResult = .failure(failure)
            let s = make(api)
            await s.signIn()
            clock.current = t0.addingTimeInterval(2 * day)
            await s.renewIfNeeded(isStreaming: false)
            #expect(s.isSignedIn)
            #expect(s.plan.isUnlimited)
            clock.current = t0
        }
    }

    @Test("A renewal answer that does not verify keeps the old plan")
    func forgedRenewal() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro))
        api.renewResult = .success(TokenGrant(deviceCredential: "evil", entitlement: Signer().token(plan: .free, kid: "test-1")))
        let store = InMemoryStore()
        let s = make(api, store: store)
        await s.signIn()
        clock.current = t0.addingTimeInterval(2 * day)
        await s.renewIfNeeded(isStreaming: false)
        #expect(s.plan.isUnlimited)
        #expect(try! store.read(AccountService.Key.credential) == Data("cred-1".utf8))
    }

    @Test("Downgrade is picked up on renewal: Pro token replaced by a Free token")
    func downgrade() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro))
        api.renewResult = .success(grant(.free, issued: t0.addingTimeInterval(2 * day), credential: "cred-2"))
        let s = make(api)
        await s.signIn()
        clock.current = t0.addingTimeInterval(2 * day)
        await s.renewIfNeeded(isStreaming: false)
        #expect(s.isSignedIn)
        #expect(!s.plan.isUnlimited)
        #expect(s.plan == .free(email: "person@example.com"))
    }

    @Test("Sign out removes both items and returns to anonymous Free")
    func signOut() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro))
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileSecretStore(folder: folder)
        let s = make(api, store: store)
        await s.signIn()
        #expect(s.isSignedIn)
        s.signOut()
        #expect(!s.isSignedIn)
        #expect(s.plan == .anonymousFree)
        #expect(s.claims == nil)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [])
        #expect(!make(FakeAPI(), store: store).isSignedIn)
    }

    @Test("A copied or edited token on disk is not trusted after a restart")
    func editedCache() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.free))
        let store = InMemoryStore()
        await make(api, store: store).signIn()
        try! store.write(Data(Signer().token(plan: .pro, kid: "test-1").utf8), for: AccountService.Key.entitlement)
        let restarted = make(FakeAPI(), store: store)
        #expect(!restarted.plan.isUnlimited)
        #expect(restarted.claims == nil)
    }

    @Test("The log never carries a credential, a code or a token")
    func logIsClean() async {
        var api = FakeAPI(); api.exchangeResult = .success(grant(.pro, credential: "SECRET-CRED"))
        api.renewResult = .failure(.credentialRevoked)
        let s = make(api, browser: FakeBrowser(.ok(code: "SECRET-CODE")))
        var lines: [String] = []
        s.log = { lines.append($0) }
        await s.signIn()
        clock.current = t0.addingTimeInterval(2 * day)
        await s.renewIfNeeded(isStreaming: false)
        #expect(lines.count == 2)
        for l in lines { #expect(!l.contains("SECRET") && !l.contains("eyJ")) }
    }
}
