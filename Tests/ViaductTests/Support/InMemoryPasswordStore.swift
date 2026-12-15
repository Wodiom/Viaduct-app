@testable import Viaduct

/// A password store that keeps the password in memory, for tests that must
/// not touch the keychain.
final class InMemoryPasswordStore: PasswordStore {
    var password: String?

    init(password: String? = nil) {
        self.password = password
    }

    func read() -> String? { password }

    func save(_ password: String) throws { self.password = password }

    func delete() { password = nil }
}
