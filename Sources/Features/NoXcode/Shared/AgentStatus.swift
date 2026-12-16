import Foundation

/// `agent-status.json`: what the agent's last run did, for the app to show.
struct AgentStatus: Codable, Equatable {
    enum Result: String, Codable {
        /// Every extension in the list is loaded in Safari.
        case loaded
        /// The run needs the user, for example to enter their password.
        case needsUser
        case failed
    }

    var lastRun: Date
    var result: Result
    var error: String?
    /// Records whose folder was gone, so they were skipped.
    var missing: [UUID]
    /// Records this run added to Safari. Ones Safari already had aren't here.
    var added: [UUID] = []

    /// The last saved status, or nil when the agent hasn't written one (or it
    /// can't be read).
    static func load(from url: URL) -> AgentStatus? {
        NoXcodeFile.read(AgentStatus.self, from: url)
    }

    func save(to url: URL) throws {
        try NoXcodeFile.write(self, to: url)
    }
}

// Kept out of the struct so the memberwise initializer stays.
extension AgentStatus {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastRun = try container.decode(Date.self, forKey: .lastRun)
        result = try container.decode(Result.self, forKey: .result)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        missing = try container.decode([UUID].self, forKey: .missing)
        // Agents before this field existed didn't write it.
        added = try container.decodeIfPresent([UUID].self, forKey: .added) ?? []
    }
}
