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

    /// The last saved status, or nil when the agent hasn't written one (or it
    /// can't be read).
    static func load(from url: URL) -> AgentStatus? {
        NoXcodeFile.read(AgentStatus.self, from: url)
    }

    func save(to url: URL) throws {
        try NoXcodeFile.write(self, to: url)
    }
}
