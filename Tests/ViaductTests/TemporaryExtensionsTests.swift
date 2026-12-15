import ServiceManagement
import XCTest
@testable import Viaduct

/// ViaductAgent's login item, as the app sees it.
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
                      defaults: UserDefaults, appBuild: String = "1") -> TemporaryExtensions {
        TemporaryExtensions(root: root, agent: agent, passwords: passwords, defaults: defaults, appBuild: appBuild)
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
        XCTAssertEqual(list.extensions, [TemporaryEntry(id: staged.id, name: "Dark Reader",
                                                        path: NoXcodePaths.staged(for: staged.id, in: root).path)])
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
}
