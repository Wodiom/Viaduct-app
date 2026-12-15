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
}
