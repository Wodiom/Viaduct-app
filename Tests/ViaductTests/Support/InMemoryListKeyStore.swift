import Foundation
@testable import Viaduct

/// Keeps the list key in memory, for tests that must not touch the keychain.
final class InMemoryListKeyStore: ListKeyStore {
    var key: Data?

    init(key: Data? = nil) {
        self.key = key
    }

    func read() -> Data? { key }

    func save(_ key: Data) throws { self.key = key }
}
