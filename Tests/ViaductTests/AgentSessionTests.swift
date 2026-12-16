import XCTest
@testable import Viaduct

final class AgentSessionTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = TempDir.make()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func saved(safariPID: pid_t) throws -> AgentSession {
        let id = UUID()
        let session = AgentSession(safariPID: safariPID,
                                   addedAt: [id: Date(timeIntervalSince1970: 1_800_000_100)],
                                   lastAdded: [id: Date(timeIntervalSince1970: 1_800_000_000)])
        try session.save(to: NoXcodePaths.session(in: root))
        return session
    }

    /// An agent restarted while the same Safari runs knows when it added each
    /// extension.
    func testRestartedAgentKeepsItsRecordForTheSameSafari() throws {
        let session = try saved(safariPID: 4242)
        XCTAssertEqual(AgentSession.load(from: NoXcodePaths.session(in: root), safariPID: 4242), session)
    }

    /// A record from a Safari that has quit since says nothing about this one.
    func testRecordFromAnotherSafariIsDiscarded() throws {
        _ = try saved(safariPID: 4242)
        XCTAssertNil(AgentSession.load(from: NoXcodePaths.session(in: root), safariPID: 4343))
    }

    func testMissingRecordIsNil() {
        XCTAssertNil(AgentSession.load(from: NoXcodePaths.session(in: root), safariPID: 4242))
    }
}
