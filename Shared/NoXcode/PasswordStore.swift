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

/// Keeps the password as a generic password item in the login keychain.
///
/// This is the file-based keychain, not the data-protection one: sharing an
/// item through an access group needs `keychain-access-groups`, which a
/// Developer ID build can't carry without a provisioning profile (it won't
/// launch). Instead the item gets an access list naming both Viaduct.app and
/// ViaductAgent.app, built with `SecTrustedApplicationCreateFromPath`. That
/// API is deprecated, but it is still the only way to share a file-keychain
/// item between two apps without a prompt.
final class KeychainPasswordStore: PasswordStore {
    let service: String
    let account: String
    /// Apps allowed to read the item without asking. `nil` leaves the
    /// keychain's default, which trusts only the app that creates it.
    let trustedApplications: [String]?

    init(service: String = "com.magicelk235.viaduct.safari-unlock",
         account: String = NSUserName(),
         trustedApplications: [String]? = nil) {
        self.service = service
        self.account = account
        self.trustedApplications = trustedApplications
    }

    /// The store both Viaduct and ViaductAgent use, trusting both apps. The
    /// agent lives inside the app, so either one can work out the other's path.
    static func live() -> KeychainPasswordStore {
        let main = Bundle.main.bundleURL
        let agentSuffix = "Contents/Library/LoginItems/ViaductAgent.app"
        let app = main.path.hasSuffix("/" + agentSuffix)
            ? main.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            : main
        return KeychainPasswordStore(trustedApplications: [app.path, app.appendingPathComponent(agentSuffix).path])
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: service,
         kSecAttrAccount: account]
    }

    /// Asks for the item's attributes only, so the app never holds the
    /// password just to show that one is saved.
    var hasPassword: Bool {
        var q = query
        q[kSecReturnAttributes] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    func read() -> String? {
        var q = query
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Replaces the saved password, or adds one when there is none yet.
    func save(_ password: String) throws {
        let data = Data(password.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.error(status) }

        var item = query
        item[kSecValueData] = data
        item[kSecAttrLabel] = "Viaduct Safari unlock"
        if let trustedApplications {
            item[kSecAttrAccess] = try (TrustedAccess.self as TrustedAccessBuilding.Type)
                .access(label: "Viaduct Safari unlock", paths: trustedApplications)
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
