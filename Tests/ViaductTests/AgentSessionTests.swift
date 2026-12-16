import XCTest
@testable import Viaduct

final class AgentSessionTests: XCTestCase {
    private var root: URL!
    private let started = Date(timeIntervalSince1970: 1_799_990_000.4)

    override func setUp() {
        root = TempDir.make()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func saved(safariPID: pid_t) throws -> AgentSession {
        let id = UUID()
        let session = AgentSession(safariPID: safariPID, safariStarted: Date(timeIntervalSince1970: 1_799_990_000),
                                   addedAt: [id: Date(timeIntervalSince1970: 1_800_000_100)],
                                   lastAdded: [id: Date(timeIntervalSince1970: 1_800_000_000)])
        try session.save(to: NoXcodePaths.session(in: root))
        return session
    }

    private func load(safariPID: pid_t, safariStarted: Date) -> AgentSession? {
        AgentSession.load(from: NoXcodePaths.session(in: root), safariPID: safariPID, safariStarted: safariStarted)
    }

    /// An agent restarted while the same Safari runs knows when it added each
    /// extension. The start time read back has fractions the file doesn't.
    func testRestartedAgentKeepsItsRecordForTheSameSafari() throws {
        let session = try saved(safariPID: 4242)
        XCTAssertEqual(load(safariPID: 4242, safariStarted: started), session)
    }

    /// A record from a Safari that has quit since says nothing about this one.
    func testRecordFromAnotherSafariIsDiscarded() throws {
        _ = try saved(safariPID: 4242)
        XCTAssertNil(load(safariPID: 4343, safariStarted: started))
    }

    /// A later Safari given the same pid, say after a restart of the Mac, is
    /// another session.
    func testSamePIDStartedLaterIsDiscarded() throws {
        _ = try saved(safariPID: 4242)
        XCTAssertNil(load(safariPID: 4242, safariStarted: started.addingTimeInterval(3_600)))
    }

    func testMissingRecordIsNil() {
        XCTAssertNil(load(safariPID: 4242, safariStarted: started))
    }

    /// The kernel's start time for a running process, which a pid alone
    /// doesn't pin down.
    func testStartDateOfThisProcess() throws {
        let start = try XCTUnwrap(AgentSession.startDate(of: getpid()))
        XCTAssertLessThanOrEqual(start, Date())
        XCTAssertGreaterThan(start, Date().addingTimeInterval(-24 * 60 * 60))
    }
}
