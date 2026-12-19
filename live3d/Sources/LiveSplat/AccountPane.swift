// The purchase in Settings: sign in through the website, buy on the website, check again, sign out. The logic is in Sources/Account
// (LittleSetAccount). The one thing it gates is the call camera (`bindCallCamera`); the room in the app window is free for everyone.
import SwiftUI
import AppKit
import CryptoKit
import LittleSetAccount

/// Anonymous usage counts (Sources/Account/Usage.swift). Only the official signed app with its real window sends them:
/// source builds, forks, the bench, and capture modes send nothing.
let usage = UsageReporter(
    endpoint: AccountConfig.littleSet.baseURL.appendingPathComponent("api/app-event"),
    active: isOfficialBuild && productUI && !UIShot.active && ProcessInfo.processInfo.environment["SHOT"] == nil,
    context: ["activation_schema": "1", "app": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
              "macos": { v in "\(v.majorVersion).\(v.minorVersion)" }(ProcessInfo.processInfo.operatingSystemVersion)])

@MainActor
enum AppAccount {
    /// The one account for the app. The interface capture (UI_SHOT) gets a made-up one that never touches the disk or the network.
    static let shared: AccountService = UIShot.active ? preview(UIShot.env["ACCOUNT"]) : live()

    private static func live() -> AccountService {
        let account = AccountService(config: .littleSet, store: AccountStorage.make(), browser: SystemAuthorizationBrowser())
        account.log = { logLine($0) }
        return account
    }

    /// Checks about once an hour; a renewal goes out only when the plan token is a day old. Never while a call reads the camera.
    static func startRenewal(isStreaming: @escaping @MainActor @Sendable () -> Bool = { false }) {
        shared.startRenewal(isStreaming: isStreaming)
    }

    /// Source builds and third-party forks unlock the virtual camera by default (unless CALL_CAMERA=0 is set for testing).
    /// Official signed Little Set builds require an active purchase token on disk.
    static let callCameraOverride = buildPolicy.callCameraOverride(setting: ProcessInfo.processInfo.environment["CALL_CAMERA"])

    /// The call camera follows the purchase: set now from the token on disk (no network), then again on every change.
    /// `changed` runs after each change, so the engine can re-count who needs the physical camera.
    static func bindCallCamera(_ camera: VirtualCam, account: AccountService? = nil, changed: @escaping () -> Void) {
        if callCameraOverride {
            camera.unlocked = true
            logLine("account: call camera unlocked by the development override")
            return
        }
        let account = account ?? shared
        camera.unlocked = account.mayUseCallCamera
        account.onCallCameraChange = { unlocked in
            camera.unlocked = unlocked
            logLine("account: call camera \(unlocked ? "unlocked" : "locked")")
            changed()
        }
    }

    /// UI_SHOT only. ACCOUNT=free|pro shows a signed-in section (pro: bought) with a token signed by a throwaway key made here, in memory.
    private static func preview(_ plan: String?) -> AccountService {
        let key = Curve25519.Signing.PrivateKey()
        let config = AccountConfig(baseURL: URL(string: "https://example.com")!, callbackScheme: "invalid.preview", issuers: ["preview"],
                                   audience: "mac-app", keys: [.init(kid: "preview", publicKey: key.publicKey.rawRepresentation.base64EncodedString())])
        let store = InMemoryStore()
        if let plan, plan == "free" || plan == "pro" {
            let now = Int(Date().timeIntervalSince1970)
            let claims: [String: Any] = ["iss": "preview", "aud": "mac-app", "sub": "preview", "email": "you@example.com", "plan": plan,
                                         "interval": plan == "pro" ? PlanResolver.purchaseInterval : NSNull(), "pe": NSNull(),
                                         "iat": now, "exp": now + 7 * 86_400, "ver": 1]
            let b64 = { (d: Data) in Base64URL.encode(d) }
            let head = b64(try! JSONSerialization.data(withJSONObject: ["alg": "EdDSA", "kid": "preview"]))
            let body = b64(try! JSONSerialization.data(withJSONObject: claims))
            let sig = b64(try! key.signature(for: Data("\(head).\(body)".utf8)))
            try? store.write(Data("preview".utf8), for: "device_credential")
            try? store.write(Data("\(head).\(body).\(sig)".utf8), for: "entitlement")
        }
        return AccountService(config: config, api: NoNetwork(), store: store, browser: NoBrowser())
    }

    private struct NoNetwork: AccountAPI {
        func exchange(code: String, verifier: String, redirectURI: String) async throws -> TokenGrant { throw AccountAPIError.offline }
        func renew(credential: String) async throws -> TokenGrant { throw AccountAPIError.offline }
    }
    private struct NoBrowser: AuthorizationBrowser {
        @MainActor func authorize(url: URL, callbackScheme: String) async throws -> URL { throw SignInError.cancelled }
    }
}

/// Settings: buy and restore. Signed out: sign in. Signed in: buy on the website, or check again after buying. Bought: yours for good.
struct PurchaseSection: View {
    var revision: Int = 0
    private var account: AccountService { AppAccount.shared }

    var body: some View {
        let _ = revision
        let _ = LanguageStore.shared.revision
        Section {
            if !account.isSignedIn {
                LabeledContent {
                    if account.isWorking { ProgressView().controlSize(.small) }
                    else { Button(L10n.t("account.sign_in")) { Task { await account.signIn(); if account.isSignedIn { usage.record("signed_in") } } }.disabled(!account.isConfigured) }
                } label: {
                    Text(account.isWorking ? L10n.t("account.finish_in_browser") : L10n.t("account.sign_in_prompt"))
                    if let message { Text(message) }
                }
            } else {
                LabeledContent {
                    Button(L10n.t("account.sign_out")) { account.signOut() }.disabled(account.isWorking)
                } label: {
                    Text(account.plan.email ?? L10n.t("account.signed_in"))
                    if account.mayUseCallCamera { Text(L10n.t("account.purchased")) }
                    else if let message { Text(message) }
                }
                if !account.mayUseCallCamera {
                    HStack {
                        Spacer()
                        if account.isWorking { ProgressView().controlSize(.small) }
                        Button(L10n.t("account.check_again")) { Task { await account.refreshNow() } }.disabled(account.isWorking)
                        if let url = account.checkoutURL(language: AppLanguage.current) {
                            Button(L10n.t("account.buy")) {
                                usage.record("buy_clicked", ["source": "settings"])
                                NSWorkspace.shared.open(url)
                            }.disabled(account.isWorking)
                        }
                    }
                }
            }
        }
    }

    private var message: String? { account.message.flatMap { $0.isEmpty ? nil : $0 } }
}
