// PKCE (RFC 7636, S256) and URL-safe base64. The app makes a fresh verifier for every sign-in.
import Foundation
import CryptoKit
import Security

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }
}

public struct PKCE: Sendable, Equatable {
    public let verifier: String
    public let challenge: String

    public init(verifier: String) {
        self.verifier = verifier
        self.challenge = PKCE.challenge(forVerifier: verifier)
    }

    /// 32 random bytes give a 43 character verifier, the minimum RFC 7636 allows.
    public static func generate() -> PKCE {
        PKCE(verifier: Base64URL.encode(randomBytes(32)))
    }

    public static func challenge(forVerifier verifier: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// The `state` value: random, one use, checked when the browser returns.
    public static func makeState() -> String { Base64URL.encode(randomBytes(16)) }

    private static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "No secure random bytes")
        return Data(bytes)
    }
}
