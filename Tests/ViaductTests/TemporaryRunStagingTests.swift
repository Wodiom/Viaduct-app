import ServiceManagement
import XCTest
@testable import Viaduct

/// Plays the CLI: remembers the run and ends it when the test says so. A
/// cancelled run never reports its exit, as with the real process once the
/// view model has moved on.
private final class FakeCLI: CLIProcess {
    private(set) var args: [String] = []
    private var onExit: ((Int32) -> Void)?

    var isRunning: Bool { onExit != nil }

    func run(args: [String], onLine: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) throws {
        self.args = args
        self.onExit = onExit
    }

    func cancel() { onExit = nil }

    func exit(_ code: Int32) {
        let onExit = self.onExit
        self.onExit = nil
        onExit?(code)
    }

    /// The folder passed as `-o`.
    var outputDir: URL? {
        args.firstIndex(of: "-o").map { URL(fileURLWithPath: args[$0 + 1], isDirectory: true) }
    }
}

private final class StubAgent: AgentService {
    var status: SMAppService.Status = .notRegistered
    func register() throws { status = .enabled }
    func unregister() throws { status = .notRegistered }
}

/// A temporary conversion driven through the view model, with the CLI and the
/// folders it writes to stood in.
@MainActor
final class TemporaryRunStagingTests: XCTestCase {
    private let vm = ConverterViewModel.shared
    private var root: URL!
    private var cli: FakeCLI!
    private var temporary: TemporaryExtensions!
    private var saved: (runner: CLIProcess, updater: CLIUpdater, temporary: TemporaryExtensions)!

    override func setUp() async throws {
        root = TempDir.make()
        cli = FakeCLI()
        temporary = TemporaryExtensions(root: root, agent: StubAgent(), passwords: InMemoryPasswordStore(),
                                        listKeys: InMemoryListKeyStore(), defaults: TestDefaults.make(name),
                                        appBuild: "1")
        // An installed engine, as far as the view model can tell.
        let cliDir = root.appendingPathComponent("cli", isDirectory: true)
        try FileManager.default.createDirectory(at: cliDir.appendingPathComponent("dist"),
                                                withIntermediateDirectories: true)
        try Data().write(to: cliDir.appendingPathComponent("dist/cli.js"))
        let source = root.appendingPathComponent("dark.crx")
        try Data("crx".utf8).write(to: source)

        saved = (vm.runner, vm.updater, vm.temporaryExtensions)
        vm.runner = cli
        vm.updater = CLIUpdater(cliDir: cliDir)
        vm.temporaryExtensions = temporary
        vm.resetUserFlow()
        vm.options.inputPath = source.path
        vm.options.appName = "Staging Test " + UUID().uuidString
    }

    override func tearDown() async throws {
        vm.runner = saved.runner
        vm.updater = saved.updater
        vm.temporaryExtensions = saved.temporary
        vm.isRunning = false
        vm.resetUserFlow()
        try? FileManager.default.removeItem(at: root)
    }

    func testCancellingATemporaryRunRemovesItsStagingFolder() throws {
        vm.startTemporaryRun()
        let id = try XCTUnwrap(vm.temporaryRunID)
        let staging = try XCTUnwrap(cli.outputDir)
        XCTAssertEqual(staging, NoXcodePaths.staging(for: id, in: root))
        // The CLI got partway through.
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("staged_extension"),
                                                withIntermediateDirectories: true)

        vm.cancel()

        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    /// The CLI says it worked but its extension can't be moved into place:
    /// the run fails, and Safari keeps the extension it already had.
    func testRunFailsWhenTheExtensionCantBeMovedIntoPlace() throws {
        vm.startTemporaryRun()
        let id = try XCTUnwrap(vm.temporaryRunID)
        let folder = temporary.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        // Something in the staging folder, but no staged_extension to move.
        let staging = try XCTUnwrap(cli.outputDir)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: staging.appendingPathComponent("TEMP_LOAD.md"))

        cli.exit(0)

        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(vm.failureSummary?.hasPrefix("Couldn't move the extension into place"), true)
        XCTAssertFalse(vm.history.records.contains { $0.id == id })
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("manifest.json"), encoding: .utf8), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }
}
