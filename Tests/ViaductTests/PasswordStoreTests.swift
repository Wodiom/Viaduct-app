import XCTest
@testable import Viaduct

/// Runs against the real login keychain under a service of its own, so the
/// user's saved password is never touched.
final class PasswordStoreTests: XCTestCase {
    private var store: KeychainPasswordStore!

    override func setUp() {
        store = KeychainPasswordStore(service: "com.magicelk235.viaduct.safari-unlock.tests", trustedApplications: nil)
        store.delete()
    }

    override func tearDown() {
        store.delete()
    }

    func testRoundTripAndDelete() throws {
        try store.save("aaaa")
        XCTAssertEqual(store.read(), "aaaa")
        store.delete()
        XCTAssertNil(store.read())
    }

    func testSaveReplacesExisting() throws {
        try store.save("aaaa")
        try store.save("bbbb")
        XCTAssertEqual(store.read(), "bbbb")
    }

    /// The app makes the list key the first time it needs one and reuses it after.
    func testListKeyIsCreatedOnceAndKept() throws {
        let keys = KeychainListKeyStore(service: "com.magicelk235.viaduct.list-key.tests", trustedApplications: nil)
        keys.delete()
        defer { keys.delete() }
        XCTAssertNil(keys.read())

        let key = try keys.readOrCreate()

        XCTAssertEqual(key.count, 32)
        XCTAssertEqual(keys.read(), key)
        XCTAssertEqual(try keys.readOrCreate(), key)
    }

    /// Builds the item's access list, skipping an app that isn't on disk.
    func testSaveWithTrustedApplications() throws {
        let trusted = KeychainPasswordStore(service: "com.magicelk235.viaduct.safari-unlock.tests",
                                            trustedApplications: [Bundle.main.bundlePath, "/nonexistent/Missing.app"])
        try trusted.save("aaaa")
        XCTAssertEqual(trusted.read(), "aaaa")
        trusted.delete()
        XCTAssertNil(trusted.read())
    }

    /// An item someone else made first, with the default access list, gets
    /// thrown away and made again with Viaduct's.
    func testTrustedSaveReplacesAnItemMadeElsewhere() throws {
        let service = "com.magicelk235.viaduct.safari-unlock.tests"
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                                      kSecAttrService: service,
                                      kSecAttrAccount: NSUserName()]
        var planted = query
        planted[kSecValueData] = Data("aaaa".utf8)
        planted[kSecAttrLabel] = "planted"
        XCTAssertEqual(SecItemAdd(planted as CFDictionary, nil), errSecSuccess)

        let trusted = KeychainPasswordStore(service: service, trustedApplications: [Bundle.main.bundlePath])
        try trusted.save("bbbb")

        XCTAssertEqual(trusted.read(), "bbbb")
        var attributesQuery = query
        attributesQuery[kSecReturnAttributes] = true
        attributesQuery[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(attributesQuery as CFDictionary, &out), errSecSuccess)
        let attributes = try XCTUnwrap(out as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrLabel as String] as? String, "Viaduct Safari unlock")
    }
}
