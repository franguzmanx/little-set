// The signed plan token. The website signs it (Ed25519, JWT "EdDSA"). The app only checks it.
// The app has the public keys compiled in (AccountConfig.littleSet), so a check needs no network.
import Foundation
import CryptoKit

public enum Plan: String, Codable, Sendable, Equatable {
    case free
    case pro
}

public struct EntitlementClaims: Codable, Sendable, Equatable {
    public let iss: String
    public let aud: String
    /// Account id. Opaque to the app.
    public let sub: String
    public let email: String?
    public let plan: Plan
    /// "once" for a purchase (never expires, see PlanResolver), "month" or "year" for a subscription, nil for Free.
    public let interval: String?
    public let iat: Int
    public let exp: Int
    /// End of a subscription's paid period; null for a purchase. Never used to decide access.
    public let pe: Int?
    public let ver: Int

    public var issuedAt: Date { Date(timeIntervalSince1970: TimeInterval(iat)) }
    public var expiresAt: Date { Date(timeIntervalSince1970: TimeInterval(exp)) }
    public var paidThrough: Date? { pe.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}

public enum TokenError: Error, Equatable {
    case malformed
    case unsupportedAlgorithm
    case unknownKey
    case badSignature
    case wrongIssuer
    case wrongAudience
    case unsupportedVersion
}

public struct KeyRing: Sendable {
    private let keys: [String: Curve25519.Signing.PublicKey]

    public init(keys: [String: Curve25519.Signing.PublicKey]) { self.keys = keys }

    /// `rawKeys` maps a key id to the 32 raw bytes of an Ed25519 public key.
    public init(rawKeys: [String: Data]) throws {
        var out: [String: Curve25519.Signing.PublicKey] = [:]
        for (kid, raw) in rawKeys { out[kid] = try Curve25519.Signing.PublicKey(rawRepresentation: raw) }
        self.keys = out
    }

    /// The key the token names. A kid this ring does not know gets every key in the ring: the site's key id is a server
    /// setting the app cannot read, and every key here is the site's own, so a valid signature still proves the site.
    func candidates(for kid: String?) -> (keys: [Curve25519.Signing.PublicKey], named: Bool) {
        if let kid, let key = keys[kid] { return ([key], true) }
        return (Array(keys.values), false)
    }
}

public struct EntitlementVerifier: Sendable {
    public static let supportedVersion = 1
    let keyRing: KeyRing
    let issuers: [String]
    let audience: String

    public init(keyRing: KeyRing, issuers: [String], audience: String) {
        self.keyRing = keyRing
        self.issuers = issuers
        self.audience = audience
    }

    /// Checks the signature, issuer, audience and version. It does NOT check expiry:
    /// expiry and grace belong to `PlanResolver`, so one clock rule lives in one place.
    public func verify(_ jwt: String, requireKnownKey: Bool = false) throws -> EntitlementClaims {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = Base64URL.decode(String(parts[0])),
              let payloadData = Base64URL.decode(String(parts[1])),
              let signature = Base64URL.decode(String(parts[2])),
              let header = try? JSONDecoder().decode(Header.self, from: headerData)
        else { throw TokenError.malformed }

        // Only EdDSA. "none" and HMAC algorithms are refused before any key lookup.
        guard header.alg == "EdDSA" else { throw TokenError.unsupportedAlgorithm }
        let (candidates, named) = keyRing.candidates(for: header.kid)
        if requireKnownKey && !named { throw TokenError.unknownKey }
        let signedBytes = Data("\(parts[0]).\(parts[1])".utf8)
        guard candidates.contains(where: { $0.isValidSignature(signature, for: signedBytes) }) else {
            throw named ? TokenError.badSignature : TokenError.unknownKey
        }

        guard let claims = try? JSONDecoder().decode(EntitlementClaims.self, from: payloadData) else {
            throw TokenError.malformed
        }
        guard issuers.contains(claims.iss) else { throw TokenError.wrongIssuer }
        guard claims.aud == audience else { throw TokenError.wrongAudience }
        guard claims.ver == Self.supportedVersion else { throw TokenError.unsupportedVersion }
        return claims
    }

    private struct Header: Decodable {
        let alg: String
        let kid: String?
    }
}
