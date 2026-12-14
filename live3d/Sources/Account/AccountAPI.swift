// The two calls the app makes to the website. Neither carries usage data, device data or analytics.
// Request bodies hold a one-time code and a PKCE verifier (sign-in), or nothing but the credential header (renewal).
import Foundation

public struct TokenGrant: Codable, Sendable, Equatable {
    public let deviceCredential: String
    public let entitlement: String

    enum CodingKeys: String, CodingKey {
        case deviceCredential = "device_credential"
        case entitlement
    }
}

public enum AccountAPIError: Error, Equatable {
    /// No network, timeout, DNS failure. Keep the cached plan. This is normal and silent.
    case offline
    /// The site answered 5xx, 429, or a 401 without one of the two known codes. Keep the cached plan and try later.
    case unavailable
    /// 401 `credential_revoked` or 401 `credential_invalid` from /api/desktop/entitlement. The only error that signs the user out.
    case credentialRevoked
    /// 400 `invalid_grant` from /api/desktop/token: the one-time code was refused (expired, wrong verifier, wrong return URL).
    case invalidGrant
    case malformedResponse
}

public protocol AccountAPI: Sendable {
    func exchange(code: String, verifier: String, redirectURI: String) async throws -> TokenGrant
    func renew(credential: String) async throws -> TokenGrant
}

/// A redirect must never carry a device credential, room ticket or request body elsewhere.
public final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct WebAccountAPI: AccountAPI {
    let baseURL: URL
    let session: URLSession

    public init(baseURL: URL) {
        self.init(baseURL: baseURL, configuration: .ephemeral)
    }

    /// Tests pass a configuration with a stub URLProtocol, so no request leaves the process.
    init(baseURL: URL, configuration cfg: URLSessionConfiguration) {
        self.baseURL = baseURL
        cfg.timeoutIntervalForRequest = 15
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    public func exchange(code: String, verifier: String, redirectURI: String) async throws -> TokenGrant {
        struct Body: Encodable {
            let grantType = "authorization_code"
            let code: String
            let codeVerifier: String
            let redirectUri: String
            enum CodingKeys: String, CodingKey { case grantType = "grant_type", code, codeVerifier = "code_verifier", redirectUri = "redirect_uri" }
        }
        var req = request(path: "api/desktop/token")
        req.httpBody = try JSONEncoder().encode(Body(code: code, codeVerifier: verifier, redirectUri: redirectURI))
        return try await send(req)
    }

    public func renew(credential: String) async throws -> TokenGrant {
        var req = request(path: "api/desktop/entitlement")
        req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        return try await send(req)
    }

    private func request(path: String) -> URLRequest {
        var r = URLRequest(url: baseURL.appendingPathComponent(path))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        // Generic on purpose: no product name, version, OS or machine id.
        r.setValue("mac-app", forHTTPHeaderField: "User-Agent")
        return r
    }

    private func send(_ req: URLRequest) async throws -> TokenGrant {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: req, delegate: RejectRedirects()) } catch { throw AccountAPIError.offline }
        guard let http = response as? HTTPURLResponse else { throw AccountAPIError.malformedResponse }
        switch http.statusCode {
        case 200:
            guard let grant = try? JSONDecoder().decode(TokenGrant.self, from: data) else { throw AccountAPIError.malformedResponse }
            return grant
        case 400:
            throw AccountAPIError.invalidGrant
        case 401:
            struct E: Decodable { let error: String }
            let code = (try? JSONDecoder().decode(E.self, from: data))?.error
            throw (code == "credential_revoked" || code == "credential_invalid") ? AccountAPIError.credentialRevoked : AccountAPIError.unavailable
        default:
            throw AccountAPIError.unavailable
        }
    }
}
