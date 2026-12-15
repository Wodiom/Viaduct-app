import Foundation

/// Where Viaduct and ViaductAgent keep the files for extensions installed as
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

    /// An empty file the app writes to ask the agent for a run now. The agent
    /// deletes it on sight.
    static func retry(in root: URL) -> URL {
        root.appendingPathComponent("agent-retry")
    }

    /// The CLI's output folder for one record. It must never move: Safari ties
    /// the extension's ID, and with it the extension's saved data, to the path.
    static func folder(for id: UUID, in root: URL) -> URL {
        root.appendingPathComponent("Temporary", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// The folder Safari loads, inside `folder(for:in:)`.
    static func staged(for id: UUID, in root: URL) -> URL {
        folder(for: id, in: root).appendingPathComponent("staged_extension", isDirectory: true)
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
    /// The `staged_extension` folder Safari loads.
    var path: String
}

/// `temporary.json`: every extension the agent keeps loaded in Safari.
struct TemporaryList: Codable, Equatable {
    var version = 1
    var extensions: [TemporaryEntry]

    /// The saved list, or an empty one when the file is missing or unreadable.
    static func load(from url: URL) -> TemporaryList {
        NoXcodeFile.read(TemporaryList.self, from: url) ?? TemporaryList(extensions: [])
    }

    func save(to url: URL) throws {
        try NoXcodeFile.write(self, to: url)
    }
}
