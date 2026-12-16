import XCTest
@testable import Viaduct

final class TemporaryListTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = TempDir.make()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func entry(_ name: String) -> TemporaryEntry {
        let id = UUID()
        return TemporaryEntry(id: id, name: name, path: NoXcodePaths.staged(for: id, in: root).path)
    }

    func testRoundTrip() throws {
        let list = TemporaryList(extensions: [entry("Dark Reader"), entry("uBlock Origin Lite")])
        let file = NoXcodePaths.list(in: root)
        try list.save(to: file)
        XCTAssertEqual(TemporaryList.load(from: file), list)
    }

    /// Safari loads each record's own folder, so the staged extensions all sit
    /// side by side in `Temporary/` and one picker selection can take them.
    func testStagedPathIsTheRecordFolder() {
        let id = UUID()
        XCTAssertEqual(NoXcodePaths.staged(for: id, in: root), NoXcodePaths.folder(for: id, in: root))
    }

    func testMissingFileIsEmpty() {
        let list = TemporaryList.load(from: NoXcodePaths.list(in: root))
        XCTAssertEqual(list.extensions, [])
        XCTAssertEqual(list.version, 1)
    }

    func testCorruptFileIsEmpty() throws {
        let file = NoXcodePaths.list(in: root)
        try Data("{".utf8).write(to: file)
        XCTAssertEqual(TemporaryList.load(from: file).extensions, [])
    }

    /// Saving over the file the agent reads leaves only the new file behind,
    /// never a half-written one or a temporary sibling.
    func testSaveIsAtomic() throws {
        let file = NoXcodePaths.list(in: root)
        try TemporaryList(extensions: [entry("Old")]).save(to: file)
        let replacement = TemporaryList(extensions: [entry("New")])
        try replacement.save(to: file)

        XCTAssertEqual(TemporaryList.load(from: file), replacement)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(siblings, [file.lastPathComponent])
        XCTAssertFalse(siblings.contains { $0.hasSuffix(".tmp") })
    }

    func testDatesAreISO8601() throws {
        var components = DateComponents(year: 2026, month: 12, day: 15, hour: 9)
        components.timeZone = TimeZone(identifier: "UTC")
        let lastRun = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: components))
        let status = AgentStatus(lastRun: lastRun, result: .needsUser, error: nil, missing: [UUID()])
        let file = NoXcodePaths.status(in: root)
        try status.save(to: file)

        let json = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(json.contains(#""lastRun":"2026-"#), json)
        XCTAssertEqual(AgentStatus.load(from: file), status)
    }

    // MARK: - Signature

    private let key = Data(repeating: 7, count: 32)

    private func signedList() -> TemporaryList {
        var dark = entry("Dark Reader")
        dark.treeHash = String(repeating: "a", count: 64)
        return TemporaryList(extensions: [dark, entry("uBlock Origin Lite")]).signed(with: key)
    }

    func testSignatureSurvivesSaveAndLoad() throws {
        let list = signedList()
        XCTAssertNotNil(list.signature)
        let file = NoXcodePaths.list(in: root)
        try list.save(to: file)

        let loaded = TemporaryList.load(from: file)
        XCTAssertTrue(loaded.verified(with: key))
        XCTAssertEqual(TemporaryList.loadVerified(from: file, key: key), list)
    }

    /// The entries are signed as a set: the order they're listed in doesn't matter.
    func testReorderedEntriesStillVerify() {
        var list = signedList()
        list.extensions.reverse()
        XCTAssertTrue(list.verified(with: key))
    }

    func testChangedEntryFailsVerification() {
        let list = signedList()
        let changes: [(inout TemporaryEntry) -> Void] = [
            { $0.path = "/Users/test/Downloads/evil" },
            { $0.name = "Something Else" },
            { $0 = TemporaryEntry(id: UUID(), name: $0.name, path: $0.path, treeHash: $0.treeHash) },
            { $0.treeHash = String(repeating: "b", count: 64) },
        ]
        for change in changes {
            var tampered = list
            change(&tampered.extensions[0])
            XCTAssertFalse(tampered.verified(with: key))
        }

        var added = list
        added.extensions.append(entry("Added"))
        XCTAssertFalse(added.verified(with: key))
    }

    func testMissingSignatureFailsVerification() {
        var list = signedList()
        list.signature = nil
        XCTAssertFalse(list.verified(with: key))
        list.signature = "not hex"
        XCTAssertFalse(list.verified(with: key))
    }

    func testWrongKeyFailsVerification() {
        XCTAssertFalse(signedList().verified(with: Data(repeating: 8, count: 32)))
    }

    /// What the agent reads: nothing at all unless the list checks out.
    func testLoadVerifiedRefusesUnsignedOrUnkeyedList() throws {
        let file = NoXcodePaths.list(in: root)
        try signedList().save(to: file)
        XCTAssertNil(TemporaryList.loadVerified(from: file, key: nil))
        XCTAssertNil(TemporaryList.loadVerified(from: file, key: Data(repeating: 8, count: 32)))

        var unsigned = signedList()
        unsigned.signature = nil
        try unsigned.save(to: file)
        XCTAssertNil(TemporaryList.loadVerified(from: file, key: key))
    }

    /// An empty list asks the agent to load nothing, so it needs no key.
    func testLoadVerifiedAcceptsEmptyList() {
        XCTAssertEqual(TemporaryList.loadVerified(from: NoXcodePaths.list(in: root), key: nil)?.extensions, [])
    }

    /// Status files written before the agent recorded what it added.
    func testStatusWithoutAddedStillLoads() throws {
        let file = NoXcodePaths.status(in: root)
        try Data(#"{"lastRun":"2026-12-15T09:00:00Z","result":"loaded","missing":[]}"#.utf8).write(to: file)

        let status = try XCTUnwrap(AgentStatus.load(from: file))
        XCTAssertEqual(status.result, .loaded)
        XCTAssertEqual(status.added, [])
    }
}
