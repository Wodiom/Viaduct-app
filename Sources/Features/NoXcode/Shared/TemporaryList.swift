import CryptoKit
import Foundation

/// Where Viaduct and its agent keep the files for extensions installed as
/// Safari temporary extensions. Everything lives under `root`; the functions
/// take it as a parameter so tests can point them at a scratch folder.
enum NoXcodePaths {
    /// `~/Library/Application Support/Viaduct`.
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Viaduct", isDirectory: true)
    }

    /// The list of extensions the agent adds back, written only by the app.
    static func list(in root: URL) -> URL {
        root.appendingPathComponent("temporary.json")
    }

    /// The outcome of the agent's last run, written only by the agent.
    static func status(in root: URL) -> URL {
        root.appendingPathComponent("agent-status.json")
    }

    /// What the agent knows about the current Safari session,
    /// `AgentSession`, written only by the agent.
    static func session(in root: URL) -> URL {
        root.appendingPathComponent("agent-session.json")
    }

    /// The extensions the user uninstalled in Safari, `RemovedList`. The
    /// agent records them; the app clears one when the user restores it.
    static func removed(in root: URL) -> URL {
        root.appendingPathComponent("removed.json")
    }

    /// An empty file the app writes to ask the agent for a run now. The agent
    /// deletes it on sight.
    static func retry(in root: URL) -> URL {
        root.appendingPathComponent("agent-retry")
    }

    /// One record's extension. It must never move: Safari ties the extension's
    /// ID, and with it the extension's saved data, to the path. Every record's
    /// folder sits in `Temporary/`, so one picker selection can take them all.
    static func folder(for id: UUID, in root: URL) -> URL {
        root.appendingPathComponent("Temporary", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// The folder Safari loads: the record's folder itself.
    static func staged(for id: UUID, in root: URL) -> URL {
        folder(for: id, in: root)
    }

    /// Where the CLI writes a conversion of this record before its extension
    /// moves into `folder(for:in:)`. Hidden, so the folder picker never lists it.
    static func staging(for id: UUID, in root: URL) -> URL {
        root.appendingPathComponent("Temporary", isDirectory: true)
            .appendingPathComponent(".staging-" + id.uuidString, isDirectory: true)
    }
}

/// Reads and writes the JSON files the app and the agent share. Dates are
/// ISO 8601 so the files stay readable, and writes go to a temporary file
/// that is then renamed, so the other process never reads a half-written one.
enum NoXcodeFile {
    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

/// One extension the agent adds to Safari as a temporary extension.
struct TemporaryEntry: Codable, Equatable {
    /// The conversion record's id.
    let id: UUID
    var name: String
    /// The folder Safari loads, `NoXcodePaths.staged(for:in:)`.
    var path: String
    /// `TreeHash.of(path)` when the app wrote the list. The agent hashes the
    /// folder again before adding it, so files swapped in since don't load.
    var treeHash: String?
}

/// `temporary.json`: every extension the agent keeps loaded in Safari.
///
/// Anything running as the user can write this file, so the app signs it
/// with a key kept in the keychain (`ListKeyStore`) and the agent loads
/// nothing from a list whose signature doesn't check out.
struct TemporaryList: Codable, Equatable {
    var version = 1
    var extensions: [TemporaryEntry]
    /// HMAC-SHA256 of `signedBytes()`, in hex.
    var signature: String?

    /// The saved list, or an empty one when the file is missing or unreadable.
    static func load(from url: URL) -> TemporaryList {
        NoXcodeFile.read(TemporaryList.self, from: url) ?? TemporaryList(extensions: [])
    }

    /// The saved list if the app signed it with `key`, which is what the
    /// agent runs from. An empty list loads anyway: it asks for nothing.
    static func loadVerified(from url: URL, key: Data?) -> TemporaryList? {
        let list = load(from: url)
        if list.extensions.isEmpty { return list }
        guard let key, list.verified(with: key) else { return nil }
        return list
    }

    func save(to url: URL) throws {
        try NoXcodeFile.write(self, to: url)
    }

    func signed(with key: Data) -> TemporaryList {
        var list = self
        let code = HMAC<SHA256>.authenticationCode(for: signedBytes(), using: SymmetricKey(data: key))
        list.signature = Data(code).hexString
        return list
    }

    func verified(with key: Data) -> Bool {
        guard let signature, let code = Data(hexString: signature) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: signedBytes(),
                                                       using: SymmetricKey(data: key))
    }

    /// The same bytes for the same entries in any order: JSON with sorted
    /// keys, entries sorted by id.
    private func signedBytes() -> Data {
        struct Signed: Encodable {
            let version: Int
            let extensions: [TemporaryEntry]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sorted = extensions.sorted { $0.id.uuidString < $1.id.uuidString }
        // Strings and UUIDs always encode.
        return try! encoder.encode(Signed(version: version, extensions: sorted))
    }
}

extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    /// Nil unless `hexString` is an even number of hex digits.
    init?(hexString: String) {
        let digits = Array(hexString.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(digits.count / 2)
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}
