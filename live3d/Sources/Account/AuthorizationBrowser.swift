// Opens the website sign-in in the system browser session and waits for the custom-scheme return.
// ASWebAuthenticationSession needs no Info.plist URL type, no entitlement and no Apple team.
import Foundation
import AuthenticationServices
import AppKit

public protocol AuthorizationBrowser: Sendable {
    /// Opens `url`, returns the URL the browser was sent back to (scheme `callbackScheme`).
    @MainActor func authorize(url: URL, callbackScheme: String) async throws -> URL
}

public enum SignInError: Error, Equatable {
    case cancelled
    case notConfigured
    case stateMismatch
    case missingCode
    case siteRefused(String)
    case browserFailed
}

public enum CallbackParser {
    /// Pure and testable. Checks the state first, then reads the code.
    public static func code(from url: URL, expectedState: String) throws -> String {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { throw SignInError.missingCode }
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        guard value("state") == expectedState else { throw SignInError.stateMismatch }
        if let err = value("error") { throw SignInError.siteRefused(err) }
        guard let code = value("code"), !code.isEmpty else { throw SignInError.missingCode }
        return code
    }
}

@MainActor
public final class SystemAuthorizationBrowser: NSObject, AuthorizationBrowser, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    public override init() { super.init() }

    public func authorize(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme)) { @Sendable callbackURL, error in
                // @Sendable: the system calls this on its own queue. Without it the closure belongs to the main actor and
                // the runtime stops the app when the browser returns (crash of 29 Nov 2026, 0.1.19).
                if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin {
                    continuation.resume(throwing: SignInError.cancelled)
                } else {
                    continuation.resume(throwing: SignInError.browserFailed)
                }
            }
            session.presentationContextProvider = self
            // Not ephemeral: the user may already be signed in to the website in the browser, and Apple or Google sign-in works best there.
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() { continuation.resume(throwing: SignInError.browserFailed) }
        }
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
    }
}
