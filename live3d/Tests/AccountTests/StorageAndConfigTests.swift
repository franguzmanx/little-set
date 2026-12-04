// The file store, the choice between file and Keychain, and the values the app ships with. No Keychain call is made here.
import Testing
import Foundation
@testable import LittleSetAccount

@Suite("Storage")
struct StorageTests {
    @Test("File store: write, read, overwrite, delete; private permissions")
    func fileStore() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileSecretStore(folder: folder)
        #expect(try store.read("a") == nil)
        try store.write(Data("one".utf8), for: "a")
        try store.write(Data("two".utf8), for: "a")
        #expect(try store.read("a") == Data("two".utf8))
        let fm = FileManager.default
        #expect((try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int) == 0o700)
        #expect((try fm.attributesOfItem(atPath: folder.appendingPathComponent("a").path)[.posixPermissions] as? Int) == 0o600)
        try store.delete("a")
        try store.delete("a")                     // deleting twice is fine
        #expect(try store.read("a") == nil)
    }

    @Test("A build without an Apple team id uses the file store, so a new build never asks for the login password")
    func noTeamUsesFile() {
        let folder = temporaryFolder()
        #expect(AccountStorage.make(teamID: nil, folder: folder) is FileSecretStore)
        #expect(AccountStorage.make(teamID: "", folder: folder) is FileSecretStore)
        #expect(!FileManager.default.fileExists(atPath: folder.path))       // choosing touches nothing
    }

    @Test("Moving to the Keychain later copies both items once, then removes the files")
    func migration() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = FileSecretStore(folder: folder), target = InMemoryStore()
        try file.write(Data("cred".utf8), for: AccountService.Key.credential)
        try file.write(Data("tok".utf8), for: AccountService.Key.entitlement)
        AccountStorage.migrate(from: file, to: target)
        #expect(try target.read(AccountService.Key.credential) == Data("cred".utf8))
        #expect(try target.read(AccountService.Key.entitlement) == Data("tok".utf8))
        #expect(try file.read(AccountService.Key.credential) == nil)
        AccountStorage.migrate(from: file, to: target)          // a second launch changes nothing
        #expect(try target.read(AccountService.Key.credential) == Data("cred".utf8))
    }
}

@Suite("Shipped configuration")
struct ShippedConfigTests {
    let config = AccountConfig.littleSet

    @Test("The embedded public key matches experiments/auth/desktop-public-key.txt when present and loads as Ed25519")
    func publicKey() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../experiments/auth/desktop-public-key.txt").standardizedFileURL
        if FileManager.default.fileExists(atPath: file.path) {
            let onDisk = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(config.keys.map(\.publicKey) == [onDisk])
        }
        #expect(!config.keys.isEmpty)
        for entry in config.keys {
            #expect(Data(base64Encoded: entry.publicKey)?.count == 32)
        }
        _ = try config.verifier()
    }

    @Test("The connect URL passes the site's own checks (validConnectRequest in web/lib/desktop.ts)")
    func connectURLShape() throws {
        let pkce = PKCE.generate(), state = PKCE.makeState()
        let url = try #require(config.connectURL(state: state, challenge: pkce.challenge))
        #expect(url.absoluteString.hasPrefix("https://littleset.com/desktop/connect?"))
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        func matches(_ s: String?, _ pattern: String) -> Bool { s.map { $0.range(of: pattern, options: .regularExpression) != nil } ?? false }
        #expect(matches(items["state"], "^[A-Za-z0-9_-]{16,128}$"))
        #expect(matches(items["code_challenge"], "^[A-Za-z0-9_-]{43}$"))
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["redirect_uri"] == "com.littleset.app://auth")       // the return URL the live page accepts
    }

    @Test("Issuer and audience match what the site signs")
    func claimsTargets() {
        #expect(config.issuers.contains("https://littleset.com"))
        #expect(config.audience == "mac-app")
    }
}
