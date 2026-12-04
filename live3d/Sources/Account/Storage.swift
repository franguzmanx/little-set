// Where the app keeps its small private state: the device credential and the last plan token.
// Tests use the in-memory store and a file store in a temporary folder. No test touches the Keychain,
// so no test can prompt for the login password or write to the owner's keychain.
import Foundation
import Security

public protocol SecretStore: Sendable {
    func read(_ key: String) throws -> Data?
    func write(_ data: Data, for key: String) throws
    func delete(_ key: String) throws
}

public final class InMemoryStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}
    public func read(_ key: String) throws -> Data? { lock.withLock { items[key] } }
    public func write(_ data: Data, for key: String) throws { lock.withLock { items[key] = data } }
    public func delete(_ key: String) throws { lock.withLock { items[key] = nil } }
}

/// One file per item in a folder only this user can open (0700), each file 0600, written atomically.
public struct FileSecretStore: SecretStore {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    private func url(_ key: String) -> URL { folder.appendingPathComponent(key) }

    public func read(_ key: String) throws -> Data? {
        do { return try Data(contentsOf: url(key)) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { return nil }
    }

    public func write(_ data: Data, for key: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try data.write(to: url(key), options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url(key).path)
    }

    public func delete(_ key: String) throws {
        do { try FileManager.default.removeItem(at: url(key)) }
        catch let e as CocoaError where e.code == .fileNoSuchFile { }
    }
}

public struct KeychainError: Error, Equatable { public let status: OSStatus }

/// The login keychain. Used only when the app carries an Apple team id (Developer ID). Such a signature stays the same
/// from build to build, so macOS does not ask for the login password after an update.
public struct KeychainStore: SecretStore {
    public let service: String
    public init(service: String) { self.service = service }

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    public func read(_ key: String) throws -> Data? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        switch status {
        case errSecSuccess: return out as? Data
        case errSecItemNotFound: return nil
        default: throw KeychainError(status: status)
        }
    }

    public func write(_ data: Data, for key: String) throws {
        let status = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(key)
            add[kSecValueData as String] = data
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    public func delete(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// Picks the store for this build.
///
/// The login keychain ties an item to the code signature of the app that wrote it. A build without an Apple team id
/// (ad hoc, or the local signing identity tools/install-live.py uses) gets a new signature with every build, so macOS
/// would ask for the login password the first time each new build reads the credential. Such builds keep the two items in
/// a private file folder instead: ~/Library/Application Support/Little Set/Account (0700, files 0600). A build with a
/// team id uses the Keychain and moves anything left in that folder into it once.
public enum AccountStorage {
    public static let keychainService = "com.littleset.app.account"
    static let keys = [AccountService.Key.credential, AccountService.Key.entitlement]

    public static func make(teamID: String? = signingTeamID(), folder: URL = defaultFolder) -> any SecretStore {
        let file = FileSecretStore(folder: folder)
        guard let teamID, !teamID.isEmpty else { return file }
        let keychain = KeychainStore(service: keychainService)
        migrate(from: file, to: keychain)
        return keychain
    }

    /// Copies each item the target does not have yet, then removes the source file. Safe to run on every launch.
    static func migrate(from source: any SecretStore, to target: any SecretStore) {
        for key in keys {
            guard let data = (try? source.read(key)) ?? nil else { continue }
            if ((try? target.read(key)) ?? nil) == nil { try? target.write(data, for: key) }
            if ((try? target.read(key)) ?? nil) != nil { try? source.delete(key) }
        }
    }

    public static var defaultFolder: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Little Set/Account", isDirectory: true)
    }

    /// The Apple team id in this process's own signature, or nil (ad hoc, self-signed, unsigned). Reads no keychain.
    public static func signingTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
