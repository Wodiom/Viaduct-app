import ServiceManagement
import XCTest
@testable import Viaduct

/// The agent's login item, standing in for the real one.
private final class StubAgentService: AgentService {
    var status: SMAppService.Status = .notRegistered
    func register() throws { status = .enabled }
    func unregister() throws { status = .notRegistered }
}

@MainActor
final class NoXcodeConvertTests: XCTestCase {
    private func temporaryExtensions(root: URL) -> TemporaryExtensions {
        TemporaryExtensions(root: root, agent: StubAgentService(), passwords: InMemoryPasswordStore(),
                            listKeys: InMemoryListKeyStore(), defaults: TestDefaults.make(name + ".agent"),
                            appBuild: "1")
    }

    private func history(root: URL) -> ConversionHistory {
        ConversionHistory(defaults: TestDefaults.make(name + ".history"),
                          temporaryExtensions: temporaryExtensions(root: root))
    }

    func testTemporaryArgs() {
        let id = UUID()
        var options = ConvertOptions()
        options.inputPath = "/x.zip"
        options.appName = "X"
        let staging = NoXcodePaths.staging(for: id, in: URL(fileURLWithPath: "/r", isDirectory: true))
        XCTAssertEqual(options.temporaryConversionArgs(outputDir: staging),
                       ["/x.zip", "--temp-load", "-o", "/r/Temporary/.staging-\(id.uuidString)", "--app-name", "X"])
    }

    /// Converting again swaps the new extension into the same folder, since
    /// Safari ties the extension's ID to the path, and leaves nothing else in
    /// `Temporary/` for the picker to show.
    func testTemporaryConvertMovesStagedExtensionIntoRecordFolder() throws {
        let root = TempDir.make()
        let temporary = temporaryExtensions(root: root)
        let id = UUID()
        let folder = temporary.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("old".utf8).write(to: folder.appendingPathComponent("removed.js"))

        let staging = temporary.prepareStaging(for: id)
        let output = staging.appendingPathComponent("staged_extension", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: output.appendingPathComponent("manifest.json"))
        try Data("notes".utf8).write(to: staging.appendingPathComponent("TEMP_LOAD.md"))

        try temporary.finishStaging(for: id, succeeded: true)

        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("manifest.json"), encoding: .utf8), "new")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["manifest.json"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Temporary").path),
                       [id.uuidString])
    }

    /// A conversion that fails leaves the extension Safari already has alone.
    func testFailedTemporaryConvertKeepsTheExtensionItWouldReplace() throws {
        let root = TempDir.make()
        let temporary = temporaryExtensions(root: root)
        let id = UUID()
        let folder = temporary.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("manifest.json"))

        let staging = temporary.prepareStaging(for: id)
        let output = staging.appendingPathComponent("staged_extension", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: output.appendingPathComponent("manifest.json"))

        try temporary.finishStaging(for: id, succeeded: false)

        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("manifest.json"), encoding: .utf8), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Temporary").path),
                       [id.uuidString])
    }

    /// A run that reported success without writing its extension can't swap
    /// anything in: the old extension stays and the staging folder still goes.
    func testFailedMoveKeepsTheOldExtensionAndDropsStaging() throws {
        let root = TempDir.make()
        let temporary = temporaryExtensions(root: root)
        let id = UUID()
        let folder = temporary.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        let staging = temporary.prepareStaging(for: id)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        XCTAssertThrowsError(try temporary.finishStaging(for: id, succeeded: true))

        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("manifest.json"), encoding: .utf8), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testFirstTemporaryConvertCreatesTheRecordFolder() throws {
        let root = TempDir.make()
        let temporary = temporaryExtensions(root: root)
        let id = UUID()
        let output = temporary.prepareStaging(for: id).appendingPathComponent("staged_extension", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: output.appendingPathComponent("manifest.json"))

        try temporary.finishStaging(for: id, succeeded: true)

        let folder = temporary.folder(for: id)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("manifest.json"), encoding: .utf8), "new")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Temporary").path),
                       [id.uuidString])
    }

    /// A run that was interrupted leaves its staging folder behind; the next
    /// one starts from an empty folder.
    func testPreparingStagingClearsALeftoverRun() throws {
        let root = TempDir.make()
        let temporary = temporaryExtensions(root: root)
        let id = UUID()
        let leftover = NoXcodePaths.staging(for: id, in: root)
        try FileManager.default.createDirectory(at: leftover.appendingPathComponent("staged_extension"),
                                                withIntermediateDirectories: true)

        let staging = temporary.prepareStaging(for: id)

        XCTAssertEqual(staging, leftover)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testTemporaryModeNeedsXcodeMissingAndTheChoice() {
        XCTAssertTrue(ConverterViewModel.isTemporaryMode(xcodeStatus: .notInstalled, noXcodeChosen: true))
        XCTAssertFalse(ConverterViewModel.isTemporaryMode(xcodeStatus: .notInstalled, noXcodeChosen: false))
        XCTAssertFalse(ConverterViewModel.isTemporaryMode(xcodeStatus: .ready, noXcodeChosen: true))
    }

    func testReconversionReusesRecordIdAndFolder() {
        let root = TempDir.make()
        let history = history(root: root)
        let first = ConverterViewModel.temporaryRecordID(appName: "Dark Reader", in: history.records)
        history.add(name: "Dark Reader", sourcePath: "/sources/dark.crx", appName: "Dark Reader",
                    installedPath: NoXcodePaths.staged(for: first, in: root).path, adHoc: nil, iconData: nil,
                    id: first, temporary: true)

        let again = ConverterViewModel.temporaryRecordID(appName: "Dark Reader", in: history.records)
        XCTAssertEqual(again, first)
        history.add(name: "Dark Reader", sourcePath: "/sources/dark.crx", appName: "Dark Reader",
                    installedPath: NoXcodePaths.staged(for: again, in: root).path, adHoc: nil, iconData: nil,
                    id: again, temporary: true)
        XCTAssertEqual(history.records.map(\.id), [first])
        XCTAssertEqual(history.records[0].temporary, true)

        XCTAssertNotEqual(ConverterViewModel.temporaryRecordID(appName: "uBlock", in: history.records), first)
    }

    func testRemovingTemporaryRecordDropsItsEntry() throws {
        let root = TempDir.make()
        let temporary = temporaryExtensions(root: root)
        let history = ConversionHistory(defaults: TestDefaults.make(name + ".history"),
                                        temporaryExtensions: temporary)
        let id = UUID()
        let staged = NoXcodePaths.staged(for: id, in: root)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        history.add(name: "Dark Reader", sourcePath: "/sources/dark.crx", appName: "Dark Reader",
                    installedPath: staged.path, adHoc: nil, iconData: nil, id: id, temporary: true)
        temporary.sync(records: history.records)
        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id), [id])

        history.remove(history.records[0])

        XCTAssertEqual(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.folder(for: id).path))
    }

    /// A temporary store install gets store updates like any other, unless
    /// the user uninstalled it in Safari.
    func testTemporaryStoreRecordIsSelectedForUpdateUnlessRemoved() {
        var temporary = ConversionRecord(name: "Dark Reader", sourcePath: "/s/dark.crx", date: Date())
        temporary.storeId = "eimadpbcbfnmbkopoojfekhnkhdbieeh"
        temporary.temporary = true
        var regular = ConversionRecord(name: "uBlock", sourcePath: "/s/ublock.crx", date: Date())
        regular.storeId = "cjpalhdlnbpafiamejdnhcphjbkeiagm"

        let due = ExtensionUpdater.dueForUpdateCheck(in: [temporary, regular], now: Date())
        let dueWhenRemoved = ExtensionUpdater.dueForUpdateCheck(in: [temporary, regular], removed: [temporary.id],
                                                                now: Date())

        XCTAssertEqual(due.map(\.id), [temporary.id, regular.id])
        XCTAssertEqual(dueWhenRemoved.map(\.id), [regular.id])
    }

    /// Store updates keep the app at login for a temporary store install too.
    func testTemporaryStoreRecordKeepsTheAppAtLoginForUpdates() {
        var temporary = ConversionRecord(name: "Dark Reader", sourcePath: "/s/dark.crx", date: Date())
        temporary.storeId = "eimadpbcbfnmbkopoojfekhnkhdbieeh"
        temporary.temporary = true
        XCTAssertTrue(ConverterViewModel.wantsLoginItem(autoUpdate: true, records: [temporary], unlimited: true))
        XCTAssertFalse(ConverterViewModel.wantsLoginItem(autoUpdate: false, records: [temporary], unlimited: true))
    }

    /// Building for a device needs Xcode, which a temporary extension was
    /// converted without.
    func testTemporaryRecordsAreNotQueuedForDevices() throws {
        let root = TempDir.make()
        let defaults = TestDefaults.make(name + ".devices")
        let history = history(root: root)
        let source = root.appendingPathComponent("dark.crx")
        try Data("crx".utf8).write(to: source)
        history.add(name: "Dark Reader", sourcePath: source.path, appName: "Dark Reader",
                    installedPath: nil, adHoc: nil, iconData: nil, temporary: true)
        let sync = DeviceSync(history: history, defaults: defaults,
                              cli: DeviceCLI(listDevices: { .devices([]) }, install: { _, _, _ in InstallResult(ok: true) }),
                              licensed: { true }, notify: { _, _, _ in })
        sync.setSynced(true, udid: "00008110-000A", name: "iPhone")

        sync.queueSyncedInstalls()

        XCTAssertNil(history.records[0].deviceInstalls)
    }
}
