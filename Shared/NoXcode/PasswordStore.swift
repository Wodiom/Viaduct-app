import CryptoKit
import Foundation
import Security

/// The Mac password ViaductAgent types into Safari's prompt when it adds the
/// temporary extensions back.
protocol PasswordStore: AnyObject {
    func read() -> String?
    func save(_ password: String) throws
    func delete()
    /// Whether a password is saved, without reading it.
    var hasPassword: Bool { get }
}

extension PasswordStore {
    var hasPassword: Bool { read() != nil }
}

/// Keeps the password in the login keychain.
final class KeychainPasswordStore: PasswordStore {
    private let item: KeychainItem

    init(service: String = "com.magicelk235.viaduct.safari-unlock",
         account: String = NSUserName(),
         trustedApplications: [String]? = nil) {
        item = KeychainItem(service: service, account: account, label: "Viaduct Safari unlock",
                            trustedApplications: trustedApplications)
    }

    /// The store both Viaduct and ViaductAgent use, trusting both apps.
    static func live() -> KeychainPasswordStore {
        KeychainPasswordStore(trustedApplications: KeychainItem.viaductApps())
    }

    /// Asks for the item's attributes only, so the app never holds the
    /// password just to show that one is saved.
    var hasPassword: Bool { item.exists }

    func read() -> String? {
        item.read().flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Replaces the saved password, or adds one when there is none yet.
    func save(_ password: String) throws {
        try item.save(Data(password.utf8))
    }

    func delete() {
        item.delete()
    }
}

/// The key `temporary.json` is signed with. The app makes it the first time
/// it writes a list; the agent only reads it, and won't load a list that
/// doesn't check out against it.
protocol ListKeyStore: AnyObject {
    func read() -> Data?
    func save(_ key: Data) throws
}

extension ListKeyStore {
    /// The saved key, or a new random one if there isn't one yet.
    func readOrCreate() throws -> Data {
        if let key = read() { return key }
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try save(key)
        return key
    }
}

/// Keeps the list key in the login keychain, readable without a prompt by
/// the same two apps as the password. Another process running as the user
/// can rewrite `temporary.json`, but can't read this key to sign what it wrote.
final class KeychainListKeyStore: ListKeyStore {
    private let item: KeychainItem

    init(service: String = "com.magicelk235.viaduct.list-key",
         account: String = NSUserName(),
         trustedApplications: [String]? = nil) {
        item = KeychainItem(service: service, account: account, label: "Viaduct extension list key",
                            trustedApplications: trustedApplications)
    }

    static func live() -> KeychainListKeyStore {
        KeychainListKeyStore(trustedApplications: KeychainItem.viaductApps())
    }

    func read() -> Data? { item.read() }

    func save(_ key: Data) throws { try item.save(key) }

    func delete() { item.delete() }
}

/// One generic password item in the login keychain.
///
/// This is the file-based keychain, not the data-protection one: sharing an
/// item through an access group needs `keychain-access-groups`, which a
/// Developer ID build can't carry without a provisioning profile (it won't
/// launch). Instead the item gets an access list naming both Viaduct.app and
/// ViaductAgent.app, built with `SecTrustedApplicationCreateFromPath`. That
/// API is deprecated, but it is still the only way to share a file-keychain
/// item between two apps without a prompt.
final class KeychainItem {
    let service: String
    let account: String
    let label: String
    /// Apps allowed to read the item without asking. `nil` leaves the
    /// keychain's default, which trusts only the app that creates it.
    let trustedApplications: [String]?

    init(service: String, account: String, label: String, trustedApplications: [String]?) {
        self.service = service
        self.account = account
        self.label = label
        self.trustedApplications = trustedApplications
    }

    /// Viaduct.app and the ViaductAgent.app inside it. The agent lives inside
    /// the app, so either one can work out the other's path.
    static func viaductApps() -> [String] {
        let main = Bundle.main.bundleURL
        let agentSuffix = "Contents/Library/LoginItems/ViaductAgent.app"
        let app = main.path.hasSuffix("/" + agentSuffix)
            ? main.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            : main
        return [app.path, app.appendingPathComponent(agentSuffix).path]
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: service,
         kSecAttrAccount: account]
    }

    /// Whether the item is there, without reading what's in it.
    var exists: Bool {
        var q = query
        q[kSecReturnAttributes] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    func read() -> Data? {
        var q = query
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    /// Replaces what's saved, or adds the item when there is none yet.
    func save(_ data: Data) throws {
        if trustedApplications != nil {
            // Another process could have made this item first with an open access list, so start fresh.
            let deleted = SecItemDelete(query as CFDictionary)
            guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw Self.error(deleted) }
        } else {
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound else { throw Self.error(status) }
        }

        var item = query
        item[kSecValueData] = data
        item[kSecAttrLabel] = label
        if let trustedApplications {
            item[kSecAttrAccess] = try (TrustedAccess.self as TrustedAccessBuilding.Type)
                .access(label: label, paths: trustedApplications)
        }
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.error(added) }
    }

    func delete() {
        SecItemDelete(query as CFDictionary)
    }

    private static func error(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}

// Called through a protocol so the deprecation warnings stay inside
// `TrustedAccess` instead of showing up on every build.
private protocol TrustedAccessBuilding {
    static func access(label: String, paths: [String]) throws -> SecAccess
}

private enum TrustedAccess: TrustedAccessBuilding {
    /// An access list trusting each app in `paths` that exists on disk.
    @available(macOS, deprecated: 10.10)
    static func access(label: String, paths: [String]) throws -> SecAccess {
        var apps: [SecTrustedApplication] = []
        for path in paths where FileManager.default.fileExists(atPath: path) {
            var app: SecTrustedApplication?
            let status = SecTrustedApplicationCreateFromPath(path, &app)
            guard status == errSecSuccess, let app else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            apps.append(app)
        }
        var access: SecAccess?
        let status = SecAccessCreate(label as CFString, apps as CFArray, &access)
        guard status == errSecSuccess, let access else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return access
    }
}
