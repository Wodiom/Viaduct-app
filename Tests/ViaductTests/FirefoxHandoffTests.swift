import ServiceManagement
import XCTest
@testable import Viaduct

/// Viaduct 1.5's Firefox agent, as the handoff sees it.
private final class FakeLegacyAgent: LegacyFirefoxAgent {
    var status: SMAppService.Status
    var unregisterError: Error?
    private(set) var unregisterCalls = 0

    init(status: SMAppService.Status) { self.status = status }

    func unregister() throws {
        unregisterCalls += 1
        if let unregisterError { throw unregisterError }
        status = .notRegistered
    }
}

final class FirefoxHandoffTests: XCTestCase {
    private var root: URL!
    private var stateDir: URL { root.appendingPathComponent("Application Support/lavaduct", isDirectory: true) }
    private var hostManifest: URL {
        root.appendingPathComponent("Application Support/Mozilla/NativeMessagingHosts/com.magicelk235.viaduct.json")
    }
    private let keptJSON = #"""
    [{"id":"store-button@viaduct.magicelklabs.com","name":"Viaduct Install","profilePath":"/p/a","dir":"/s/persistent/b"},
     {"id":"darkreader@viaduct","name":"Dark Reader","profilePath":"/p/a","dir":"/s/persistent/d"},
     {"id":"darkreader@viaduct","name":"Dark Reader","profilePath":"/p/b","dir":"/s/persistent/d"}]
    """#

    override func setUp() {
        root = TempDir.make()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func handoff(_ agent: FakeLegacyAgent, defaults: UserDefaults) -> FirefoxHandoff {
        FirefoxHandoff(agent: agent, stateDir: stateDir, hostManifest: hostManifest, defaults: defaults)
    }

    /// What 1.5 leaves on a Mac with kept add-ons: persist's state, a copy of
    /// an add-on, the store button's native messaging manifest and its defaults.
    private func leave15Behind(in defaults: UserDefaults, kept: String? = nil) throws {
        try FileManager.default.createDirectory(at: stateDir.appendingPathComponent("persistent/d"), withIntermediateDirectories: true)
        try Data((kept ?? keptJSON).utf8).write(to: stateDir.appendingPathComponent("persistent.json"))
        try Data("{}".utf8).write(to: stateDir.appendingPathComponent("persistent/d/manifest.json"))
        try FileManager.default.createDirectory(at: hostManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"name":"com.magicelk235.viaduct"}"#.utf8).write(to: hostManifest)
        for key in FirefoxHandoff.legacyKeys { defaults.set("1.5", forKey: key) }
    }

    func testUnregistersThe15AgentOnceAndLeavesTheKeptAddonsAlone() throws {
        let defaults = TestDefaults.make()
        try leave15Behind(in: defaults)
        let before = try Data(contentsOf: stateDir.appendingPathComponent("persistent.json"))
        let agent = FakeLegacyAgent(status: .enabled)

        XCTAssertTrue(handoff(agent, defaults: defaults).run(), "they had add-ons, so they hear where Firefox went")
        XCTAssertEqual(agent.unregisterCalls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hostManifest.path))
        XCTAssertEqual(try Data(contentsOf: stateDir.appendingPathComponent("persistent.json")), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("persistent/d/manifest.json").path))
        for key in FirefoxHandoff.legacyKeys { XCTAssertNil(defaults.object(forKey: key), key) }

        // Once per Mac: the next launch does nothing and says nothing.
        agent.status = .enabled
        XCTAssertFalse(handoff(agent, defaults: defaults).run())
        XCTAssertEqual(agent.unregisterCalls, 1)
    }

    func testAnAgentWaitingForApprovalIsUnregisteredToo() throws {
        let defaults = TestDefaults.make()
        try leave15Behind(in: defaults)
        let agent = FakeLegacyAgent(status: .requiresApproval)
        XCTAssertTrue(handoff(agent, defaults: defaults).run())
        XCTAssertEqual(agent.unregisterCalls, 1)
    }

    func testAMacThatNeverUsedFirefoxSeesNothing() {
        let defaults = TestDefaults.make()
        let agent = FakeLegacyAgent(status: .notRegistered)
        XCTAssertFalse(handoff(agent, defaults: defaults).run())
        XCTAssertEqual(agent.unregisterCalls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDir.path), "the state folder is never made")
    }

    func testTheStoreButtonAloneIsntTheirAddons() throws {
        let defaults = TestDefaults.make()
        try leave15Behind(in: defaults, kept: #"[{"id":"store-button@viaduct.magicelklabs.com","profilePath":"/p/a"}]"#)
        let agent = FakeLegacyAgent(status: .enabled)
        XCTAssertFalse(handoff(agent, defaults: defaults).run())
        XCTAssertEqual(agent.unregisterCalls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hostManifest.path))
    }

    func testAnAgentThatWontUnregisterIsTriedAgainNextLaunch() throws {
        let defaults = TestDefaults.make()
        try leave15Behind(in: defaults)
        let agent = FakeLegacyAgent(status: .enabled)
        agent.unregisterError = NSError(domain: "SMAppServiceErrorDomain", code: 1)
        XCTAssertFalse(handoff(agent, defaults: defaults).run())
        XCTAssertTrue(FileManager.default.fileExists(atPath: hostManifest.path))

        agent.unregisterError = nil
        XCTAssertTrue(handoff(agent, defaults: defaults).run())
        XCTAssertEqual(agent.unregisterCalls, 2)
    }

    func testCountsKeptAddonsPerProfileAndSkipsTheStoreButton() throws {
        let defaults = TestDefaults.make()
        try leave15Behind(in: defaults)
        XCTAssertEqual(handoff(FakeLegacyAgent(status: .notRegistered), defaults: defaults).keptAddonCount(), 2)
        try Data("not json".utf8).write(to: stateDir.appendingPathComponent("persistent.json"))
        XCTAssertEqual(handoff(FakeLegacyAgent(status: .notRegistered), defaults: defaults).keptAddonCount(), 0)
    }

    func testTheNoticeWaitsInDefaultsUntilItsSeen() {
        let defaults = TestDefaults.make()
        XCTAssertFalse(FirefoxHandoff.noticePending(in: defaults))
        FirefoxHandoff.setNoticePending(true, in: defaults)
        XCTAssertTrue(FirefoxHandoff.noticePending(in: defaults))
        FirefoxHandoff.setNoticePending(false, in: defaults)
        XCTAssertFalse(FirefoxHandoff.noticePending(in: defaults))
    }

    func testTheLiveHandoffPointsAtPersistsDefaultFolderAnd15sAgent() {
        let live = FirefoxHandoff.live
        XCTAssertTrue(live.stateDir.path.hasSuffix("/Library/Application Support/lavaduct"))
        XCTAssertTrue(live.hostManifest.path.hasSuffix(
            "/Library/Application Support/Mozilla/NativeMessagingHosts/com.magicelk235.viaduct.json"))
        XCTAssertEqual(ViaductFirefoxAgent.plistName, "com.magicelk235.viaduct.firefox-agent.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents/\(ViaductFirefoxAgent.plistName)").path),
                      "unregister needs the plist where SMAppService looks for it")
    }
}
