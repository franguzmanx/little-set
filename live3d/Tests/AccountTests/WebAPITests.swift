// The real HTTP client against a stub URLProtocol that answers as the deployed routes do
// (web/app/api/desktop/token/route.ts and entitlement/route.ts). No request leaves the process.
import Testing
import Foundation
@testable import LittleSetAccount

final class StubSite: URLProtocol, @unchecked Sendable {
    struct Answer: Sendable { var status: Int; var body: String }
    struct Seen: Sendable { var method: String; var path: String; var headers: [String: String]; var body: Data? }
    nonisolated(unsafe) static var answer = Answer(status: 200, body: "{}")
    nonisolated(unsafe) static var failWith: URLError.Code?
    nonisolated(unsafe) static var seen: [Seen] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
            body = data
        }
        Self.seen.append(Seen(method: request.httpMethod ?? "", path: request.url?.path ?? "", headers: request.allHTTPHeaderFields ?? [:], body: body))
        if let code = Self.failWith { client?.urlProtocol(self, didFailWithError: URLError(code)); return }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.answer.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Website client, as the deployed routes answer", .serialized)
struct WebAPITests {
    func api() -> WebAccountAPI {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubSite.self]
        return WebAccountAPI(baseURL: URL(string: "https://littleset.com")!, configuration: cfg)
    }
    func reply(_ status: Int, _ body: String) { StubSite.answer = .init(status: status, body: body); StubSite.failWith = nil; StubSite.seen = [] }

    @Test("Token route: the request is the JSON body the route reads")
    func exchangeRequest() async throws {
        reply(200, #"{"device_credential":"d","entitlement":"e"}"#)
        let grant = try await api().exchange(code: "the-code", verifier: "the-verifier", redirectURI: "com.littleset.app://auth")
        #expect(grant == TokenGrant(deviceCredential: "d", entitlement: "e"))
        let seen = try #require(StubSite.seen.first)
        #expect(seen.method == "POST")
        #expect(seen.path == "/api/desktop/token")
        let json = try #require(try JSONSerialization.jsonObject(with: seen.body ?? Data()) as? [String: String])
        #expect(json == ["grant_type": "authorization_code", "code": "the-code", "code_verifier": "the-verifier", "redirect_uri": "com.littleset.app://auth"])
        #expect(seen.headers["Authorization"] == nil)
        #expect(seen.headers["User-Agent"] == "mac-app")
    }

    @Test("Token route: 400 invalid_grant is a refused code")
    func exchange400() async {
        reply(400, #"{"error":"invalid_grant"}"#)
        await #expect(throws: AccountAPIError.invalidGrant) { try await api().exchange(code: "a.b.c", verifier: "x", redirectURI: "com.littleset.app://auth") }
    }

    @Test("Token route: 503 unavailable keeps nothing and says busy")
    func exchange503() async {
        reply(503, #"{"error":"unavailable"}"#)
        await #expect(throws: AccountAPIError.unavailable) { try await api().exchange(code: "a", verifier: "x", redirectURI: "r") }
    }

    @Test("Entitlement route: the request is a bearer header and no body")
    func renewRequest() async throws {
        reply(200, #"{"device_credential":"d2","entitlement":"e2"}"#)
        _ = try await api().renew(credential: "cred")
        let seen = try #require(StubSite.seen.first)
        #expect(seen.method == "POST")
        #expect(seen.path == "/api/desktop/entitlement")
        #expect(seen.headers["Authorization"] == "Bearer cred")
        #expect((seen.body ?? Data()).isEmpty)
    }

    @Test("Entitlement route: both documented 401 answers sign out")
    func renew401() async {
        for code in ["credential_invalid", "credential_revoked"] {
            reply(401, #"{"error":"\#(code)"}"#)
            await #expect(throws: AccountAPIError.credentialRevoked) { try await api().renew(credential: "c") }
        }
    }

    @Test("Entitlement route: any other answer keeps the cached plan")
    func renewOther() async {
        let cases: [(Int, String, AccountAPIError)] = [
            (401, #"{"error":"something_else"}"#, .unavailable),        // an unknown 401 is not one of the two
            (401, "not json", .unavailable),
            (429, "", .unavailable),
            (500, "", .unavailable),
            (503, #"{"error":"unavailable"}"#, .unavailable),
            (200, #"{"oops":1}"#, .malformedResponse),
        ]
        for (status, body, expected) in cases {
            reply(status, body)
            await #expect(throws: expected) { try await api().renew(credential: "c") }
        }
    }

    @Test("No network is offline, never a sign-out")
    func offline() async {
        for code in [URLError.Code.notConnectedToInternet, .timedOut, .cannotFindHost] {
            reply(200, "")
            StubSite.failWith = code
            await #expect(throws: AccountAPIError.offline) { try await api().renew(credential: "c") }
        }
        StubSite.failWith = nil
    }
}
