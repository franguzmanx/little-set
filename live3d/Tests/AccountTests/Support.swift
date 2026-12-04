// Test helpers. The signing key here is generated fresh for each test run and never leaves memory.
import Foundation
import CryptoKit
@testable import LittleSetAccount

let t0 = Date(timeIntervalSince1970: 1_800_000_000)   // a fixed "now" for every test
let day: TimeInterval = 86_400

struct Signer {
    let key = Curve25519.Signing.PrivateKey()
    let kid = "test-1"

    var keyRing: KeyRing { KeyRing(keys: [kid: key.publicKey]) }
    var verifier: EntitlementVerifier { EntitlementVerifier(keyRing: keyRing, issuers: ["https://example.com"], audience: "mac-app") }

    /// A token shaped as web/lib/desktop.ts `grantFor` signs it. `nulls` writes JSON null where the site has no value.
    func token(
        plan: Plan = .pro,
        issuedAt: Date = t0,
        life: TimeInterval = 7 * day,
        email: String? = "person@example.com",
        iss: String = "https://example.com",
        aud: String = "mac-app",
        ver: Int = 1,
        alg: String = "EdDSA",
        kid kidOverride: String? = nil,
        paidThrough: Date? = nil,
        interval: String? = nil,
        nulls: Bool = false
    ) -> String {
        var payload: [String: Any] = [
            "iss": iss, "aud": aud, "sub": "user_test", "plan": plan.rawValue,
            "iat": Int(issuedAt.timeIntervalSince1970), "exp": Int(issuedAt.addingTimeInterval(life).timeIntervalSince1970), "ver": ver,
        ]
        if let email { payload["email"] = email } else if nulls { payload["email"] = NSNull() }
        if let paidThrough { payload["pe"] = Int(paidThrough.timeIntervalSince1970) } else if nulls { payload["pe"] = NSNull() }
        if let interval { payload["interval"] = interval } else if nulls { payload["interval"] = plan == .pro ? "month" : NSNull() }
        let header: [String: Any] = ["alg": alg, "typ": "JWT", "kid": kidOverride ?? kid]
        let h = Base64URL.encode(try! JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
        let p = Base64URL.encode(try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
        let sig = try! key.signature(for: Data("\(h).\(p)".utf8))
        return "\(h).\(p).\(Base64URL.encode(sig))"
    }
}

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var current: T { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
}

struct FakeAPI: AccountAPI {
    var exchangeResult: Result<TokenGrant, AccountAPIError> = .failure(.offline)
    var renewResult: Result<TokenGrant, AccountAPIError> = .failure(.offline)
    let renewCalls = Box(0)
    let lastCredential = Box<String?>(nil)
    func exchange(code: String, verifier: String, redirectURI: String) async throws -> TokenGrant { try exchangeResult.get() }
    func renew(credential: String) async throws -> TokenGrant {
        renewCalls.current += 1; lastCredential.current = credential
        return try renewResult.get()
    }
}

final class FakeBrowser: AuthorizationBrowser, @unchecked Sendable {
    enum Mode { case ok(code: String), wrongState, cancel, error(String) }
    var mode: Mode
    var openedURL: URL?
    init(_ mode: Mode) { self.mode = mode }

    @MainActor func authorize(url: URL, callbackScheme: String) async throws -> URL {
        openedURL = url
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
        switch mode {
        case .ok(let code): return URL(string: "\(callbackScheme)://auth?code=\(code)&state=\(state)")!
        case .wrongState: return URL(string: "\(callbackScheme)://auth?code=abc&state=not-the-state")!
        case .cancel: throw SignInError.cancelled
        case .error(let e): return URL(string: "\(callbackScheme)://auth?error=\(e)&state=\(state)")!
        }
    }
}

func testConfig(_ signer: Signer) -> AccountConfig {
    AccountConfig(
        baseURL: URL(string: "https://example.com")!,
        callbackScheme: "com.example.app",
        issuers: ["https://example.com"],
        audience: "mac-app",
        keys: [.init(kid: signer.kid, publicKey: signer.key.publicKey.rawRepresentation.base64EncodedString())]
    )
}

func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("account-tests-\(UUID().uuidString)", isDirectory: true)
}
