import Testing
import Foundation
import CryptoKit
@testable import LittleSetAccount

@Suite("PKCE and callback")
struct PkceTests {
    @Test("RFC 7636 appendix B test vector")
    func rfcVector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        #expect(PKCE.challenge(forVerifier: verifier) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test("Generated verifier has 43 URL-safe characters and is never reused")
    func generated() {
        let a = PKCE.generate(), b = PKCE.generate()
        #expect(a.verifier.count == 43)
        #expect(a.verifier != b.verifier)
        #expect(!a.verifier.contains("+") && !a.verifier.contains("/") && !a.verifier.contains("="))
        #expect(PKCE.makeState() != PKCE.makeState())
    }

    @Test("Callback with right state returns the code")
    func callbackOK() throws {
        let url = URL(string: "com.example.app://auth?code=abc123&state=S")!
        #expect(try CallbackParser.code(from: url, expectedState: "S") == "abc123")
    }

    @Test("Callback with wrong state, error, or no code is refused")
    func callbackBad() {
        #expect(throws: SignInError.stateMismatch) { try CallbackParser.code(from: URL(string: "x://auth?code=a&state=OTHER")!, expectedState: "S") }
        #expect(throws: SignInError.siteRefused("access_denied")) { try CallbackParser.code(from: URL(string: "x://auth?error=access_denied&state=S")!, expectedState: "S") }
        #expect(throws: SignInError.missingCode) { try CallbackParser.code(from: URL(string: "x://auth?state=S")!, expectedState: "S") }
    }

    @Test("The connect URL is https only and carries the challenge, not the verifier")
    func connectURL() throws {
        let s = Signer()
        let url = try #require(testConfig(s).connectURL(state: "S", challenge: "C"))
        #expect(url.absoluteString.hasPrefix("https://example.com/desktop/connect?"))
        #expect(url.query?.contains("code_challenge=C") == true)
        #expect(url.query?.contains("code_challenge_method=S256") == true)
        let http = AccountConfig(baseURL: URL(string: "http://example.com")!, callbackScheme: "x", issuers: ["i"], audience: "a", keys: [])
        #expect(http.connectURL(state: "S", challenge: "C") == nil)
    }
}

@Suite("Entitlement token")
struct TokenTests {
    @Test("A good token verifies and exposes its claims")
    func good() throws {
        let s = Signer()
        let c = try s.verifier.verify(s.token(plan: .pro, paidThrough: t0.addingTimeInterval(20 * day)))
        #expect(c.plan == .pro)
        #expect(c.email == "person@example.com")
        #expect(c.paidThrough == t0.addingTimeInterval(20 * day))
    }

    @Test("An edited payload fails the signature")
    func tampered() throws {
        let s = Signer()
        let parts = s.token(plan: .free).split(separator: ".").map(String.init)
        let forged = Base64URL.encode(try JSONSerialization.data(withJSONObject: [
            "iss": "https://example.com", "aud": "mac-app", "sub": "user_test", "plan": "pro", "iat": 1, "exp": 9_999_999_999, "ver": 1,
        ] as [String: Any]))
        #expect(throws: TokenError.badSignature) { try s.verifier.verify("\(parts[0]).\(forged).\(parts[2])") }
    }

    @Test("A token signed by another key is refused")
    func otherKey() {
        let mine = Signer(), attacker = Signer()
        #expect(throws: TokenError.badSignature) { try mine.verifier.verify(attacker.token()) }
    }

    @Test("alg none and HS256 are refused before any key lookup")
    func algorithms() {
        let s = Signer()
        #expect(throws: TokenError.unsupportedAlgorithm) { try s.verifier.verify(s.token(alg: "none")) }
        #expect(throws: TokenError.unsupportedAlgorithm) { try s.verifier.verify(s.token(alg: "HS256")) }
    }

    @Test("Wrong issuer, wrong audience, future version")
    func claimsChecks() {
        let s = Signer()
        #expect(throws: TokenError.wrongIssuer) { try s.verifier.verify(s.token(iss: "https://evil.example")) }
        #expect(throws: TokenError.wrongAudience) { try s.verifier.verify(s.token(aud: "web")) }
        #expect(throws: TokenError.unsupportedVersion) { try s.verifier.verify(s.token(ver: 2)) }
    }

    @Test("Garbage is malformed, not a crash")
    func garbage() {
        let s = Signer()
        for bad in ["", "a.b", "a.b.c.d", "....", "e30.e30.e30"] {
            #expect(throws: (any Error).self) { try s.verifier.verify(bad) }
        }
    }

    @Test("Two keys in the ring: old tokens keep verifying after a rotation")
    func rotation() throws {
        let old = Signer(), new = Signer()
        let ring = KeyRing(keys: ["old": old.key.publicKey, "new": new.key.publicKey])
        let v = EntitlementVerifier(keyRing: ring, issuers: ["https://example.com"], audience: "mac-app")
        #expect(try v.verify(old.token(kid: "old")).plan == .pro)
        #expect(try v.verify(new.token(kid: "new")).plan == .pro)
    }
}

@Suite("Key id and issuer as the site sets them")
struct SiteSettingsTests {
    @Test("A kid the app does not know still verifies with the app's own key (the site's kid is a server setting)")
    func unknownKidOwnKey() throws {
        let s = Signer()
        #expect(try s.verifier.verify(s.token(kid: "2026-12")).plan == .pro)
    }

    @Test("A kid the app does not know, signed by another key, is refused")
    func unknownKidOtherKey() {
        let mine = Signer(), attacker = Signer()
        #expect(throws: TokenError.unknownKey) { try mine.verifier.verify(attacker.token(kid: "attacker")) }
    }

    @Test("A known kid with another key's signature is refused, even if another key in the ring would match")
    func knownKidWrongKey() {
        let a = Signer(), b = Signer()
        let v = EntitlementVerifier(keyRing: KeyRing(keys: ["a": a.key.publicKey, "b": b.key.publicKey]), issuers: ["https://example.com"], audience: "mac-app")
        #expect(throws: TokenError.badSignature) { try v.verify(b.token(kid: "a")) }
    }

    @Test("Every listed issuer is accepted, nothing else")
    func issuers() throws {
        let s = Signer()
        let v = EntitlementVerifier(keyRing: s.keyRing, issuers: ["https://littleset.com", "https://www.littleset.com"], audience: "mac-app")
        #expect(try v.verify(s.token(iss: "https://littleset.com")).plan == .pro)
        #expect(try v.verify(s.token(iss: "https://www.littleset.com")).plan == .pro)
        #expect(throws: TokenError.wrongIssuer) { try v.verify(s.token(iss: "https://littleset.vercel.app")) }
    }

    @Test("A token as the site signs it: email, interval and paid-through may be JSON null")
    func siteNulls() throws {
        let s = Signer()
        let free = try s.verifier.verify(s.token(plan: .free, email: nil, nulls: true))
        #expect(free.plan == .free && free.email == nil && free.interval == nil && free.paidThrough == nil)
        let pro = try s.verifier.verify(s.token(plan: .pro, nulls: true))
        #expect(pro.interval == "month")
    }
}

@Suite("Plan and offline grace")
struct PlanTests {
    private func claims(_ s: Signer, _ plan: Plan, issued: Date = t0, life: TimeInterval = 7 * day, interval: String? = nil) throws -> EntitlementClaims {
        try s.verifier.verify(s.token(plan: plan, issuedAt: issued, life: life, interval: interval))
    }

    @Test("A purchase never lapses: years past expiry, or with the clock set before it was issued")
    func purchaseNeverLapses() throws {
        let s = Signer()
        let c = try claims(s, .pro, interval: "once")
        for now in [t0, t0.addingTimeInterval(38 * day), t0.addingTimeInterval(10 * 365 * day), t0.addingTimeInterval(-400 * day)] {
            let plan = PlanResolver.resolve(claims: c, now: now)
            #expect(plan == .pro(email: "person@example.com", confidence: .purchased))
            #expect(plan.isUnlimited)
        }
    }

    @Test("A purchase as the site signs it: interval once, paid-through null")
    func purchaseAsSigned() throws {
        let s = Signer()
        let c = try s.verifier.verify(s.token(plan: .pro, interval: "once", nulls: true))
        #expect(c.interval == "once" && c.paidThrough == nil)
        #expect(PlanResolver.resolve(claims: c, now: t0.addingTimeInterval(1000 * day)).isUnlimited)
    }

    @Test("A monthly or yearly subscription still lapses after the grace")
    func subscriptionLapses() throws {
        let s = Signer()
        for interval in ["month", "year"] {
            let c = try claims(s, .pro, interval: interval)
            #expect(PlanResolver.resolve(claims: c, now: t0.addingTimeInterval(36 * day)).isUnlimited)
            #expect(PlanResolver.resolve(claims: c, now: t0.addingTimeInterval(38 * day)) == .lapsed(email: "person@example.com"))
        }
    }

    @Test("Free stays Free, also when the token is long expired or names an interval")
    func freeStaysFree() throws {
        let s = Signer()
        #expect(PlanResolver.resolve(claims: try claims(s, .free), now: t0.addingTimeInterval(400 * day)) == .free(email: "person@example.com"))
        #expect(!PlanResolver.resolve(claims: try claims(s, .free, interval: "once"), now: t0).isUnlimited)
    }

    @Test("No token means anonymous Free, which is allowed to work")
    func anonymous() {
        let plan = PlanResolver.resolve(claims: nil, now: t0)
        #expect(plan == .anonymousFree)
        #expect(!plan.isUnlimited)
    }

    @Test("Signed-in Free is Free")
    func free() throws {
        let s = Signer()
        #expect(PlanResolver.resolve(claims: try claims(s, .free), now: t0) == .free(email: "person@example.com"))
    }

    @Test("Fresh Pro is unlimited")
    func freshPro() throws {
        let s = Signer()
        let plan = PlanResolver.resolve(claims: try claims(s, .pro), now: t0.addingTimeInterval(3 * day))
        #expect(plan.isUnlimited)
        #expect(plan == .pro(email: "person@example.com", confidence: .verified(until: t0.addingTimeInterval(7 * day))))
    }

    @Test("Expired token inside the 30 day grace stays Pro")
    func grace() throws {
        let s = Signer()
        let c = try claims(s, .pro)
        let now = t0.addingTimeInterval(7 * day + 29 * day)       // 36 days offline since the last renewal
        let plan = PlanResolver.resolve(claims: c, now: now)
        #expect(plan.isUnlimited)
        #expect(plan == .pro(email: "person@example.com", confidence: .offlineGrace(until: t0.addingTimeInterval(37 * day))))
    }

    @Test("After the grace, Pro becomes lapsed, which behaves as Free. It never becomes blocked")
    func lapsed() throws {
        let s = Signer()
        let plan = PlanResolver.resolve(claims: try claims(s, .pro), now: t0.addingTimeInterval(38 * day))
        #expect(plan == .lapsed(email: "person@example.com"))
        #expect(!plan.isUnlimited)
    }

    @Test("Renewal is wanted after a day, not before")
    func renewal() throws {
        let s = Signer()
        let c = try claims(s, .pro)
        #expect(!PlanResolver.shouldRenew(claims: c, now: t0.addingTimeInterval(3_600)))
        #expect(PlanResolver.shouldRenew(claims: c, now: t0.addingTimeInterval(day + 1)))
        #expect(!PlanResolver.shouldRenew(claims: nil, now: t0))
    }
}
