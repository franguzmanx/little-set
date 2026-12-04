// Where the account lives. It holds NO secret: a site URL, a URL scheme, the token issuer and public keys.
// The Clerk keys are not needed by the app at all, because the website talks to Clerk.
import Foundation

public struct AccountConfig: Codable, Sendable, Equatable {
    public struct KeyEntry: Codable, Sendable, Equatable {
        public let kid: String
        /// Base64 of the 32 raw bytes of an Ed25519 public key.
        public let publicKey: String
        public init(kid: String, publicKey: String) { self.kid = kid; self.publicKey = publicKey }
    }

    public let baseURL: URL
    public let callbackScheme: String
    /// Every issuer the app accepts. The site signs with the one in its own settings.
    public let issuers: [String]
    public let audience: String
    public let keys: [KeyEntry]

    public init(baseURL: URL, callbackScheme: String, issuers: [String], audience: String, keys: [KeyEntry]) {
        self.baseURL = baseURL
        self.callbackScheme = callbackScheme
        self.issuers = issuers
        self.audience = audience
        self.keys = keys
    }

    /// The website the official signed app ships with.
    /// - Return URL `com.littleset.app://auth`: accepted by `/desktop/connect`.
    /// - Issuer: the site origin (both apex and www spellings are accepted; the Ed25519 signature proves origin).
    /// - Key: Ed25519 public verification key (holds no secret; verifies entitlement tokens offline).
    public static let littleSet = AccountConfig(
        baseURL: URL(string: "https://littleset.com")!,
        callbackScheme: "com.littleset.app",
        issuers: ["https://littleset.com", "https://www.littleset.com"],
        audience: "mac-app",
        keys: [KeyEntry(kid: "2026-11", publicKey: "hmk5HyJCTOy8UNg/rLlLtcXWOIxy1Ptvut3TMjrjZms=")]
    )

    public var redirectURI: String { "\(callbackScheme)://auth" }

    public func verifier() throws -> EntitlementVerifier {
        var raw: [String: Data] = [:]
        for k in keys {
            guard let d = Data(base64Encoded: k.publicKey) else { throw TokenError.unknownKey }
            raw[k.kid] = d
        }
        return EntitlementVerifier(keyRing: try KeyRing(rawKeys: raw), issuers: issuers, audience: audience)
    }

    /// The page the app opens in the browser. The site must be reached over https.
    public func connectURL(state: String, challenge: String) -> URL? {
        guard baseURL.scheme == "https",
              var c = URLComponents(url: baseURL.appendingPathComponent("desktop/connect"), resolvingAgainstBaseURL: false)
        else { return nil }
        c.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
        ]
        return c.url
    }
}
