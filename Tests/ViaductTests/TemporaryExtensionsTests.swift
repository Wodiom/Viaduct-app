import ServiceManagement
import XCTest
@testable import Viaduct

/// The agent's login item, as the app sees it.
private final class FakeAgentService: AgentService {
    var status: SMAppService.Status
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0

    init(status: SMAppService.Status = .notRegistered) { self.status = status }

    func register() throws {
        registerCalls += 1
        status = .enabled
    }

    func unregister() throws {
        unregisterCalls += 1
        status = .notRegistered
    }
}

@MainActor
final class TemporaryExtensionsTests: XCTestCase {
    private func make(root: URL, agent: FakeAgentService, passwords: PasswordStore = InMemoryPasswordStore(),
                      listKeys: ListKeyStore = InMemoryListKeyStore(),
                      defaults: UserDefaults, appBuild: String = "1") -> TemporaryExtensions {
        TemporaryExtensions(root: root, agent: agent, passwords: passwords, listKeys: listKeys, defaults: defaults,
                            appBuild: appBuild)
    }

    private func record(_ name: String, temporary: Bool?) -> ConversionRecord {
        var record = ConversionRecord(name: name, sourcePath: "/sources/\(name).crx", date: Date())
        record.temporary = temporary
        return record
    }

    /// What the CLI leaves after converting `record` without Xcode.
    private func stage(_ record: ConversionRecord, in root: URL) throws {
        try FileManager.default.createDirectory(at: NoXcodePaths.staged(for: record.id, in: root),
                                                withIntermediateDirectories: true)
    }

    func testSyncListsOnlyTemporaryRecordsWithFolders() throws {
        let root = TempDir.make()
        let staged = record("Dark Reader", temporary: true)
        let unstaged = record("uBlock", temporary: true)
        let regular = record("Bitwarden", temporary: false)
        let old = record("Old", temporary: nil)
        try stage(staged, in: root)
        try stage(regular, in: root)
        try stage(old, in: root)

        make(root: root, agent: FakeAgentService(), defaults: TestDefaults.make())
            .sync(records: [staged, unstaged, regular, old])

        let list = TemporaryList.load(from: NoXcodePaths.list(in: root))
        let path = NoXcodePaths.staged(for: staged.id, in: root).path
        XCTAssertEqual(list.extensions, [TemporaryEntry(id: staged.id, name: "Dark Reader", path: path,
                                                        treeHash: TreeHash.of(path))])
    }

    /// An extension the user uninstalled in Safari comes off the list the
    /// agent adds back. A list that doesn't check out removes nothing.
    func testSyncLeavesOutRemovedExtensions() throws {
        let root = TempDir.make()
        let key = Data(repeating: 7, count: 32)
        let keys = InMemoryListKeyStore(key: key)
        let kept = record("Dark Reader", temporary: true)
        let removed = record("uBlock", temporary: true)
        try stage(kept, in: root)
        try stage(removed, in: root)
        let removedFile = NoXcodePaths.removed(in: root)
        try RemovedList(entries: [RemovedEntry(id: removed.id, removedAt: Date())]).signed(with: key)
            .save(to: removedFile)
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())

        temporaries.sync(records: [kept, removed])
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id), [kept.id])

        try RemovedList(entries: [RemovedEntry(id: removed.id, removedAt: Date())]).signed(with: Data(count: 32))
            .save(to: removedFile)
        temporaries.sync(records: [kept, removed])
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id),
                       [kept.id, removed.id])
    }

    func testSyncSignsTheListAndHashesEachFolder() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let dark = record("Dark Reader", temporary: true)
        try stage(dark, in: root)
        let staged = NoXcodePaths.staged(for: dark.id, in: root)
        try Data("{}".utf8).write(to: staged.appendingPathComponent("manifest.json"))

        make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
            .sync(records: [dark])

        let key = try XCTUnwrap(keys.key)
        XCTAssertEqual(key.count, 32)
        let list = try XCTUnwrap(TemporaryList.loadVerified(from: NoXcodePaths.list(in: root), key: key))
        XCTAssertEqual(list.extensions.map(\.treeHash), [TreeHash.of(staged.path)])
        XCTAssertNotNil(list.extensions.first?.treeHash)
    }

    /// Re-converting rewrites the folder, so the list has to follow it.
    func testSyncRehashesAChangedFolder() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
        let dark = record("Dark Reader", temporary: true)
        try stage(dark, in: root)
        let manifest = NoXcodePaths.staged(for: dark.id, in: root).appendingPathComponent("manifest.json")
        try Data("{}".utf8).write(to: manifest)
        temporaries.sync(records: [dark])
        let before = TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.first?.treeHash

        try Data(#"{"version":"2"}"#.utf8).write(to: manifest)
        temporaries.sync(records: [dark])

        let list = try XCTUnwrap(TemporaryList.loadVerified(from: NoXcodePaths.list(in: root), key: try XCTUnwrap(keys.key)))
        XCTAssertNotEqual(list.extensions.first?.treeHash, before)
        XCTAssertEqual(list.extensions.first?.treeHash, TreeHash.of(manifest.deletingLastPathComponent().path))
    }

    /// Someone on the regular Xcode path never gets a list key in their keychain.
    func testListKeyIsCreatedOnlyOnceNeeded() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
        let regular = record("Bitwarden", temporary: false)
        try stage(regular, in: root)

        temporaries.sync(records: [])
        temporaries.sync(records: [regular])
        XCTAssertNil(keys.key)

        let dark = record("Dark Reader", temporary: true)
        try stage(dark, in: root)
        temporaries.sync(records: [regular, dark])
        let key = try XCTUnwrap(keys.key)

        temporaries.sync(records: [dark, record("Raindrop.io", temporary: true)])
        XCTAssertEqual(keys.key, key)
    }

    func testRegistersWhenListGainsFirstEntry() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let temporaries = make(root: root, agent: agent, defaults: TestDefaults.make())
        let dark = record("Dark Reader", temporary: true)

        temporaries.sync(records: [])
        XCTAssertEqual(agent.registerCalls, 0)

        try stage(dark, in: root)
        temporaries.sync(records: [dark])
        temporaries.sync(records: [dark])
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(agent.status, .enabled)
    }

    func testUnregistersWhenListEmpties() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let temporaries = make(root: root, agent: agent, defaults: TestDefaults.make())
        let dark = record("Dark Reader", temporary: true)
        try stage(dark, in: root)
        temporaries.sync(records: [dark])

        temporaries.sync(records: [])

        XCTAssertEqual(agent.unregisterCalls, 1)
        XCTAssertEqual(agent.status, .notRegistered)
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions, [])
    }

    func testReRegistersAfterAppUpdate() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let defaults = TestDefaults.make()
        let dark = record("Dark Reader", temporary: true)
        try stage(dark, in: root)
        make(root: root, agent: agent, defaults: defaults, appBuild: "1").sync(records: [dark])
        XCTAssertEqual(defaults.string(forKey: "agentRegisteredBuild"), "1")

        make(root: root, agent: agent, defaults: defaults, appBuild: "2").sync(records: [dark])

        XCTAssertEqual(agent.registerCalls, 2)
        XCTAssertEqual(defaults.string(forKey: "agentRegisteredBuild"), "2")
    }

    func testReconversionKeepsFolderPath() throws {
        let root = TempDir.make()
        let temporaries = make(root: root, agent: FakeAgentService(), defaults: TestDefaults.make())
        let dark = record("Dark Reader", temporary: true)
        let before = temporaries.folder(for: dark.id)
        try stage(dark, in: root)
        temporaries.sync(records: [dark])

        var rebuilt = dark
        rebuilt.date = Date().addingTimeInterval(60)
        temporaries.sync(records: [rebuilt])

        XCTAssertEqual(temporaries.folder(for: dark.id), before)
        XCTAssertEqual(before.standardizedFileURL,
                       root.appendingPathComponent("Temporary").appendingPathComponent(dark.id.uuidString).standardizedFileURL)
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.path),
                       [NoXcodePaths.staged(for: dark.id, in: root).path])
    }

    func testFinishedWithoutXcodeDeletesPasswordAndUnregisters() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let passwords = InMemoryPasswordStore(password: "hunter2")
        let temporaries = make(root: root, agent: agent, passwords: passwords, defaults: TestDefaults.make())
        let dark = record("Dark Reader", temporary: true)
        try stage(dark, in: root)
        temporaries.sync(records: [dark])

        temporaries.finishedWithoutXcode()

        XCTAssertNil(passwords.read())
        XCTAssertEqual(agent.unregisterCalls, 1)
        XCTAssertEqual(agent.status, .notRegistered)
    }

    // MARK: - Moving to Xcode

    /// A conversion without Xcode, saved the way the app saves one.
    @discardableResult
    private func convertWithoutXcode(_ name: String, history: ConversionHistory, temporaries: TemporaryExtensions,
                                     root: URL) throws -> ConversionRecord {
        let id = UUID()
        let staged = NoXcodePaths.staged(for: id, in: root)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        history.add(name: name, sourcePath: "/sources/\(name).crx", appName: name, installedPath: staged.path,
                    adHoc: nil, iconData: nil, id: id, temporary: true)
        temporaries.sync(records: history.records)
        return try XCTUnwrap(history.records.first { $0.id == id })
    }

    /// A conversion with Xcode that went through, as the Rebuild batch or a
    /// plain Convert Again saves it.
    private func convertWithXcode(_ name: String, history: ConversionHistory) {
        history.add(name: name, sourcePath: "/sources/\(name).crx", appName: name,
                    installedPath: "/Applications/\(name).app", adHoc: false, iconData: nil)
    }

    func testRebuildRemovesEntryAndFolder() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let passwords = InMemoryPasswordStore(password: "hunter2")
        let temporaries = make(root: root, agent: agent, passwords: passwords, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        let raindrop = try convertWithoutXcode("Raindrop.io", history: history, temporaries: temporaries, root: root)

        convertWithXcode("Dark Reader", history: history)

        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaries.folder(for: dark.id).path))
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id), [raindrop.id])
        XCTAssertEqual(history.records.filter { $0.temporary == true }.map(\.id), [raindrop.id])
        // Raindrop.io still needs the agent and the password.
        XCTAssertEqual(agent.status, .enabled)
        XCTAssertEqual(passwords.read(), "hunter2")
    }

    func testLastRebuildDeletesPasswordAndUnregisters() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let passwords = InMemoryPasswordStore(password: "hunter2")
        let defaults = TestDefaults.make()
        defaults.set(true, forKey: "noXcodeChosen")
        let temporaries = make(root: root, agent: agent, passwords: passwords, defaults: defaults)
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        XCTAssertEqual(agent.status, .enabled)

        convertWithXcode("Dark Reader", history: history)

        XCTAssertNil(passwords.read())
        XCTAssertEqual(agent.status, .notRegistered)
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions, [])
        XCTAssertFalse(defaults.bool(forKey: "noXcodeChosen"))
    }

    func testFailedRebuildKeepsTemporaryRecord() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let passwords = InMemoryPasswordStore(password: "hunter2")
        let defaults = TestDefaults.make()
        defaults.set(true, forKey: "noXcodeChosen")
        let temporaries = make(root: root, agent: agent, passwords: passwords, defaults: defaults)
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        let raindrop = try convertWithoutXcode("Raindrop.io", history: history, temporaries: temporaries, root: root)

        // The batch rebuilt Dark Reader; Raindrop.io failed, so nothing was saved for it.
        convertWithXcode("Dark Reader", history: history)

        XCTAssertEqual(history.records.first { $0.id == raindrop.id }?.temporary, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaries.staged(for: raindrop.id).path))
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id), [raindrop.id])
        XCTAssertEqual(passwords.read(), "hunter2")
        XCTAssertEqual(agent.status, .enabled)
        XCTAssertTrue(defaults.bool(forKey: "noXcodeChosen"))
    }

    func testReconvertingWithoutXcodeKeepsFolder() throws {
        let root = TempDir.make()
        let temporaries = make(root: root, agent: FakeAgentService(), defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)

        history.add(name: "Dark Reader", sourcePath: "/sources/Dark Reader.crx", appName: "Dark Reader",
                    installedPath: temporaries.staged(for: dark.id).path, adHoc: nil, iconData: nil,
                    id: dark.id, temporary: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaries.staged(for: dark.id).path))
    }

    func testPruneDeletedDropsTemporaryEntry() throws {
        let root = TempDir.make()
        let agent = FakeAgentService()
        let temporaries = make(root: root, agent: agent, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        try FileManager.default.removeItem(at: temporaries.staged(for: dark.id))

        history.pruneDeleted()

        XCTAssertTrue(history.records.isEmpty)
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions, [])
        XCTAssertEqual(agent.status, .notRegistered)
    }

    // MARK: - Removed in Safari

    /// What the agent writes when it notices the user uninstalled these.
    private func markRemoved(_ entries: [RemovedEntry], uninstalls: [SafariUninstall] = [], key: Data,
                             root: URL) throws {
        try RemovedList(entries: entries, uninstalls: uninstalls).signed(with: key)
            .save(to: NoXcodePaths.removed(in: root))
    }

    private static let day: TimeInterval = 24 * 60 * 60

    /// Now in whole seconds, as `removed.json` keeps dates, so a week to the
    /// second stays exactly that after a save.
    private static var now: Date { Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down)) }

    func testExpiredRemovalDeletesRecordAndFolder() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        let raindrop = try convertWithoutXcode("Raindrop.io", history: history, temporaries: temporaries, root: root)
        let key = try XCTUnwrap(keys.key)
        let now = Self.now
        try markRemoved([RemovedEntry(id: dark.id, removedAt: now.addingTimeInterval(-7 * Self.day)),
                         RemovedEntry(id: raindrop.id, removedAt: now.addingTimeInterval(-Self.day))],
                        uninstalls: [SafariUninstall(id: dark.id, removedDate: now.addingTimeInterval(-7 * Self.day))],
                        key: key, root: root)

        let deleted = history.removeExpiredRemovals(now: now)

        XCTAssertEqual(deleted.map(\.id), [dark.id])
        XCTAssertEqual(history.records.map(\.id), [raindrop.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaries.folder(for: dark.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaries.folder(for: raindrop.id).path))
        let removed = try XCTUnwrap(RemovedList.loadVerified(from: NoXcodePaths.removed(in: root), key: key))
        XCTAssertEqual(removed.ids, [raindrop.id])
        XCTAssertEqual(removed.uninstalls, [])
        // Raindrop.io is still removed, so nothing is left for the agent to add.
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions, [])
        // Done once: the second sweep has nothing left to delete.
        XCTAssertEqual(history.removeExpiredRemovals(now: now).count, 0)
    }

    /// Deleting an extension by hand while it's removed in Safari leaves no
    /// removal behind for a record that's gone.
    func testRemovingARemovedRecordForgetsItsRemoval() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        let key = try XCTUnwrap(keys.key)
        try markRemoved([RemovedEntry(id: dark.id, removedAt: Self.now)],
                        uninstalls: [SafariUninstall(id: dark.id, removedDate: Self.now)], key: key, root: root)

        history.remove(dark)

        let removed = try XCTUnwrap(RemovedList.loadVerified(from: NoXcodePaths.removed(in: root), key: key))
        XCTAssertEqual(removed.ids, [])
        XCTAssertEqual(removed.uninstalls, [])
    }

    func testRemovalSixDaysOldIsKept() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        let now = Self.now
        let removedAt = now.addingTimeInterval(-7 * Self.day + 1)
        try markRemoved([RemovedEntry(id: dark.id, removedAt: removedAt)], key: try XCTUnwrap(keys.key), root: root)

        XCTAssertEqual(history.removeExpiredRemovals(now: now).count, 0)
        XCTAssertEqual(history.removeExpiredRemovals(now: now.addingTimeInterval(-Self.day)).count, 0)

        XCTAssertEqual(history.records.map(\.id), [dark.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaries.folder(for: dark.id).path))
        XCTAssertEqual(RemovedList.load(from: NoXcodePaths.removed(in: root)).ids, [dark.id])
    }

    /// A removal list that doesn't check out only gets the extensions added
    /// back; it never deletes one.
    func testUnverifiedRemovalDeletesNothing() throws {
        let root = TempDir.make()
        let temporaries = make(root: root, agent: FakeAgentService(), defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        let removedAt = Date().addingTimeInterval(-30 * Self.day)
        try markRemoved([RemovedEntry(id: dark.id, removedAt: removedAt)], key: Data(count: 32), root: root)
        let before = try Data(contentsOf: NoXcodePaths.removed(in: root))

        XCTAssertEqual(history.removeExpiredRemovals(now: Date()).count, 0)

        XCTAssertEqual(history.records.map(\.id), [dark.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaries.folder(for: dark.id).path))
        XCTAssertEqual(try Data(contentsOf: NoXcodePaths.removed(in: root)), before)
    }

    func testRestoreClearsRemovalAndRelists() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let agent = FakeAgentService()
        let temporaries = make(root: root, agent: agent, listKeys: keys, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertWithoutXcode("Dark Reader", history: history, temporaries: temporaries, root: root)
        let raindrop = try convertWithoutXcode("Raindrop.io", history: history, temporaries: temporaries, root: root)
        let key = try XCTUnwrap(keys.key)
        let uninstall = SafariUninstall(id: dark.id, removedDate: Date(timeIntervalSince1970: 1_800_000_000))
        try markRemoved([RemovedEntry(id: dark.id, removedAt: Date()), RemovedEntry(id: raindrop.id, removedAt: Date())],
                        uninstalls: [uninstall], key: key, root: root)
        // Both removed: nothing on the list, so the agent stops.
        temporaries.sync(records: history.records)
        XCTAssertEqual(agent.status, .notRegistered)

        history.restore(dark)

        let removed = try XCTUnwrap(RemovedList.loadVerified(from: NoXcodePaths.removed(in: root), key: key))
        XCTAssertEqual(removed.ids, [raindrop.id])
        // Safari keeps the old RemovedDate until the agent adds it back.
        XCTAssertEqual(removed.uninstalls, [uninstall])
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id), [dark.id])
        XCTAssertEqual(agent.status, .enabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: NoXcodePaths.retry(in: root).path))
        XCTAssertEqual(history.records.count, 2)
    }

    private func convertFromStore(_ name: String, storeId: String, history: ConversionHistory,
                                  temporaries: TemporaryExtensions, root: URL) throws -> ConversionRecord {
        let id = UUID()
        try FileManager.default.createDirectory(at: NoXcodePaths.staged(for: id, in: root),
                                                withIntermediateDirectories: true)
        history.add(name: name, sourcePath: "/sources/\(name).crx", appName: name,
                    installedPath: NoXcodePaths.staged(for: id, in: root).path, adHoc: nil, iconData: nil,
                    storeId: storeId, freeRemovesAt: Date(timeIntervalSince1970: 1_900_000_000), id: id,
                    temporary: true)
        temporaries.sync(records: history.records)
        return try XCTUnwrap(history.records.first { $0.id == id })
    }

    func testRemovedStoreExtensionIsNotInstalled() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertFromStore("Dark Reader", storeId: "darkreader", history: history,
                                        temporaries: temporaries, root: root)
        XCTAssertTrue(history.isInstalled(storeId: "darkreader"))
        XCTAssertTrue(history.isInstalled(chromeId: "darkreader"))

        try markRemoved([RemovedEntry(id: dark.id, removedAt: Date())], key: try XCTUnwrap(keys.key), root: root)
        XCTAssertFalse(history.isInstalled(storeId: "darkreader"))
        XCTAssertFalse(history.isInstalled(chromeId: "darkreader"))

        // A list that doesn't check out removes nothing, here as anywhere.
        try markRemoved([RemovedEntry(id: dark.id, removedAt: Date())], key: Data(count: 32), root: root)
        XCTAssertTrue(history.isInstalled(storeId: "darkreader"))
    }

    /// The store page's Add for an extension removed in Safari this week puts
    /// the same record back: no new conversion, so no free conversion spent
    /// and the free plan's date stays.
    func testReconvertingRemovedStoreIdRestoresIt() throws {
        let root = TempDir.make()
        let keys = InMemoryListKeyStore()
        let temporaries = make(root: root, agent: FakeAgentService(), listKeys: keys, defaults: TestDefaults.make())
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"), temporaryExtensions: temporaries)
        let dark = try convertFromStore("Dark Reader", storeId: "darkreader", history: history,
                                        temporaries: temporaries, root: root)
        let key = try XCTUnwrap(keys.key)
        // Not removed: the store page's Add converts as usual.
        XCTAssertFalse(history.restoreRemoved(storeId: "darkreader"))
        try markRemoved([RemovedEntry(id: dark.id, removedAt: Date())], key: key, root: root)
        temporaries.sync(records: history.records)

        XCTAssertTrue(history.restoreRemoved(storeId: "darkreader"))

        let record = try XCTUnwrap(history.records.first)
        XCTAssertEqual(history.records.count, 1)
        XCTAssertEqual(record.id, dark.id)
        XCTAssertEqual(record.date, dark.date)
        XCTAssertEqual(record.freeRemovesAt, dark.freeRemovesAt)
        XCTAssertEqual(RemovedList.loadVerified(from: NoXcodePaths.removed(in: root), key: key)?.ids, [])
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id), [dark.id])
        XCTAssertTrue(history.isInstalled(storeId: "darkreader"))
        XCTAssertNotNil(temporaries.restoredAt[dark.id])
    }

    func testMissingFoldersNeedReconversion() throws {
        let root = TempDir.make()
        let temporaries = make(root: root, agent: FakeAgentService(), defaults: TestDefaults.make())
        let dark = record("Dark Reader", temporary: true)
        let raindrop = record("Raindrop.io", temporary: true)
        // Dark Reader was missing on the last run, but has been converted again since.
        try stage(dark, in: root)
        let status = AgentStatus(lastRun: Date(), result: .loaded, error: nil, missing: [dark.id, raindrop.id])

        XCTAssertEqual(temporaries.needsReconversion(status), [raindrop.id])
    }
}
