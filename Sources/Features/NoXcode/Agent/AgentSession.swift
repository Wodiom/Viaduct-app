import Foundation

/// What the agent knows about the Safari session it's in, kept on disk so a
/// restarted agent still knows when it added each extension. Only the agent
/// reads or writes it.
///
/// Not signed: all it changes is whether an uninstall is noticed, so a
/// forged file can at most stop Viaduct adding back an extension the user can
/// restore.
struct AgentSession: Codable, Equatable {
    /// The Safari process the record belongs to. Quitting Safari ends the
    /// session, and with it the record.
    let safariPID: pid_t
    /// `AgentController.addedAt`: what the agent takes Safari to have loaded,
    /// and since when.
    var addedAt: [UUID: Date]
    /// `AgentController.lastAdded`: when the agent itself last added each
    /// extension this session.
    var lastAdded: [UUID: Date]

    /// The saved record if it belongs to the Safari running now, nil for any
    /// other Safari or no record.
    static func load(from url: URL, safariPID: pid_t) -> AgentSession? {
        guard let session = NoXcodeFile.read(AgentSession.self, from: url),
              session.safariPID == safariPID
        else { return nil }
        return session
    }

    func save(to url: URL) throws {
        try NoXcodeFile.write(self, to: url)
    }
}
