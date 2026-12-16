import XCTest
@testable import Viaduct

final class RemovedListTests: XCTestCase {
    private var root: URL!
    private let key = Data(repeating: 7, count: 32)
    private let added = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        root = TempDir.make()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Safari's state with one entry per record, filed under its folder's ID.
    private func state(_ entries: [UUID: SafariExtensionEntry]) -> SafariExtensionState {
        var byID: [String: SafariExtensionEntry] = [:]
        for (id, entry) in entries {
            byID[SafariExtensionID.of(folder: NoXcodePaths.staged(for: id, in: root))] = entry
        }
        return SafariExtensionState(entries: byID)
    }

    private func record(_ ids: Set<UUID>, state: SafariExtensionState?, lastAdded: [UUID: Date] = [:],
                        now: Date = Date(timeIntervalSince1970: 1_900_000_000)) throws -> RemovedList {
        try RemovedList.record(uninstallsOf: ids, in: root, state: state, lastAdded: lastAdded, key: key, now: now)
    }

    // MARK: - The rule

    func testRemovedAfterAddIsUserRemoval() {
        XCTAssertTrue(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(60), lastAdded: added))
        XCTAssertTrue(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(3 * 86_400), lastAdded: added))
        // A removal from before the last add was undone by that add.
        XCTAssertFalse(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(-60), lastAdded: added))
        XCTAssertFalse(RemovalRule.isUserRemoval(removedDate: added, lastAdded: added))
    }

    /// Safari may stamp its own 24-hour expiry as a removal; that one gets
    /// added back, not recorded.
    func testRemovalNearTwentyFourHoursIsExpiry() {
        let day: TimeInterval = 24 * 60 * 60
        let minute: TimeInterval = 60
        XCTAssertFalse(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(day - 14 * minute),
                                                 lastAdded: added))
        XCTAssertFalse(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(day), lastAdded: added))
        XCTAssertFalse(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(day + 14 * minute),
                                                 lastAdded: added))
        XCTAssertTrue(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(day + 16 * minute),
                                                lastAdded: added))
        XCTAssertTrue(RemovalRule.isUserRemoval(removedDate: added.addingTimeInterval(day - 16 * minute),
                                                lastAdded: added))
    }

    // MARK: - The file

    func testSignedRoundTrip() throws {
        // Fractions of a second don't survive the file's ISO 8601 dates, and
        // the signature must not depend on them.
        let list = RemovedList(entries: [
            RemovedEntry(id: UUID(), removedAt: Date(timeIntervalSince1970: 1_800_000_000.75)),
            RemovedEntry(id: UUID(), removedAt: Date(timeIntervalSince1970: 1_800_000_100.25)),
        ]).signed(with: key)
        let file = NoXcodePaths.removed(in: root)
        try list.save(to: file)

        let loaded = try XCTUnwrap(RemovedList.loadVerified(from: file, key: key))
        XCTAssertEqual(loaded.entries.map(\.id), list.entries.map(\.id))
        XCTAssertEqual(loaded.entries.map(\.removedAt.timeIntervalSince1970), [1_800_000_000, 1_800_000_100])
        XCTAssertEqual(RemovedList.loadVerified(from: NoXcodePaths.removed(in: TempDir.make()), key: nil)?.entries,
                       [])
    }

    /// Editing the file can't move a removal's week or fake one.
    func testTamperedListIsRejected() throws {
        let entry = RemovedEntry(id: UUID(), removedAt: added)
        let list = RemovedList(entries: [entry]).signed(with: key)
        let file = NoXcodePaths.removed(in: root)

        var moved = list
        moved.entries[0] = RemovedEntry(id: entry.id, removedAt: added.addingTimeInterval(6 * 86_400))
        var faked = list
        faked.entries.append(RemovedEntry(id: UUID(), removedAt: added))
        var unsigned = list
        unsigned.signature = nil
        for tampered in [moved, faked, unsigned] {
            try tampered.save(to: file)
            XCTAssertNil(RemovedList.loadVerified(from: file, key: key))
        }

        try list.save(to: file)
        XCTAssertNil(RemovedList.loadVerified(from: file, key: Data(repeating: 8, count: 32)))
        XCTAssertNil(RemovedList.loadVerified(from: file, key: nil))
        XCTAssertEqual(RemovedList.loadVerified(from: file, key: key), list)
    }

    // MARK: - Recording

    func testUninstallIsRecordedAndSigned() throws {
        let id = UUID()
        let lastAdd = added.addingTimeInterval(3_600)
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let safari = state([id: SafariExtensionEntry(addedDate: added, removedDate: lastAdd.addingTimeInterval(600))])

        let list = try record([id], state: safari, lastAdded: [id: lastAdd], now: now)

        XCTAssertEqual(list.entries, [RemovedEntry(id: id, removedAt: now)])
        XCTAssertEqual(RemovedList.loadVerified(from: NoXcodePaths.removed(in: root), key: key)?.ids, [id])
    }

    /// Without Full Disk Access nothing can be told, so nothing is recorded
    /// and the file isn't touched.
    func testUnreadablePlistRecordsNoRemovals() throws {
        let id = UUID()
        let list = try record([id], state: nil, lastAdded: [id: added])

        XCTAssertEqual(list.entries, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: NoXcodePaths.removed(in: root).path))
    }

    /// The agent's own add wins over Safari's first-add date: removed a day
    /// after the agent added it back is Safari's expiry, however old the
    /// extension is.
    func testAgentsAddIsTheLastAdd() throws {
        let id = UUID()
        let agentAdd = added.addingTimeInterval(5 * 86_400)
        let safari = state([id: SafariExtensionEntry(addedDate: added,
                                                     removedDate: agentAdd.addingTimeInterval(86_400))])

        XCTAssertEqual(try record([id], state: safari, lastAdded: [id: agentAdd]).entries, [])
    }

    /// Without the agent's own add there's nothing to tell an uninstall from
    /// Safari's expiry by; Safari's AddedDate is the first add ever.
    func testIDWithoutARecordIsNeverMarkedRemoved() throws {
        let known = UUID()
        let unknown = UUID()
        let safari = state([
            known: SafariExtensionEntry(addedDate: added, removedDate: added.addingTimeInterval(600)),
            unknown: SafariExtensionEntry(addedDate: added, removedDate: added.addingTimeInterval(600)),
        ])

        XCTAssertEqual(try record([known, unknown], state: safari, lastAdded: [known: added]).ids, [known])
    }

    /// Restore drops the entry, and Safari keeps its RemovedDate until the
    /// agent adds the extension back. That same uninstall mustn't be recorded
    /// again in between.
    func testRestoredUninstallIsNotRecordedAgain() throws {
        let id = UUID()
        let removedDate = added.addingTimeInterval(600.5)
        let safari = state([id: SafariExtensionEntry(addedDate: added, removedDate: removedDate)])
        var list = try record([id], state: safari, lastAdded: [id: added])
        XCTAssertEqual(list.ids, [id])

        list.entries = []
        try list.signed(with: key).save(to: NoXcodePaths.removed(in: root))
        XCTAssertEqual(try record([id], state: safari, lastAdded: [id: added]).entries, [])

        // A later uninstall is a new one.
        let again = state([id: SafariExtensionEntry(addedDate: added, removedDate: removedDate.addingTimeInterval(3_600))])
        XCTAssertEqual(try record([id], state: again, lastAdded: [id: added]).ids, [id])
    }

    /// Only adding the folder clears RemovedDate, and the agent never adds a
    /// removed one, so the user added it back in Safari themselves.
    func testAddedBackInSafariIsNoLongerRemoved() throws {
        let id = UUID()
        let removed = state([id: SafariExtensionEntry(addedDate: added, removedDate: added.addingTimeInterval(600))])
        XCTAssertEqual(try record([id], state: removed, lastAdded: [id: added]).ids, [id])

        let back = state([id: SafariExtensionEntry(addedDate: added, removedDate: nil)])
        XCTAssertEqual(try record([id], state: back).entries, [])
        XCTAssertEqual(RemovedList.loadVerified(from: NoXcodePaths.removed(in: root), key: key)?.entries, [])
    }

    // MARK: - Updating the file

    /// Each update starts from what the last one saved.
    func testSequentialUpdatesBothLand() throws {
        let file = NoXcodePaths.removed(in: root)
        let first = RemovedEntry(id: UUID(), removedAt: added)
        let second = RemovedEntry(id: UUID(), removedAt: added.addingTimeInterval(60))

        try RemovedList.update(at: file, key: key) { $0.entries.append(first) }
        try RemovedList.update(at: file, key: key) { $0.entries.append(second) }

        XCTAssertEqual(RemovedList.loadVerified(from: file, key: key)?.ids, [first.id, second.id])
    }

    /// The app and the agent can update at the same moment; the lock keeps
    /// either from saving over the other's change.
    func testConcurrentUpdatesAllLand() throws {
        let file = NoXcodePaths.removed(in: root)
        let entries = (0..<16).map { RemovedEntry(id: UUID(), removedAt: added.addingTimeInterval(Double($0))) }

        let key = self.key
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            do {
                try RemovedList.update(at: file, key: key) { $0.entries.append(entries[index]) }
            } catch {
                XCTFail("Update failed: \(error)")
            }
        }

        XCTAssertEqual(RemovedList.loadVerified(from: file, key: key)?.ids, Set(entries.map(\.id)))
    }
}
