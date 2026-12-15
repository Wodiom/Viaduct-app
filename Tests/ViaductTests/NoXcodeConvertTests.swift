import ServiceManagement
import XCTest
@testable import Viaduct

/// ViaductAgent's login item, standing in for the real one.
private final class StubAgentService: AgentService {
    var status: SMAppService.Status = .notRegistered
    func register() throws { status = .enabled }
    func unregister() throws { status = .notRegistered }
}

@MainActor
final class NoXcodeConvertTests: XCTestCase {
    private func temporaryExtensions(root: URL) -> TemporaryExtensions {
        TemporaryExtensions(root: root, agent: StubAgentService(), passwords: InMemoryPasswordStore(),
                            defaults: TestDefaults.make(name + ".agent"), appBuild: "1")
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
        let folder = NoXcodePaths.folder(for: id, in: URL(fileURLWithPath: "/r", isDirectory: true))
        XCTAssertEqual(options.temporaryConversionArgs(outputDir: folder),
                       ["/x.zip", "--temp-load", "-o", "/r/Temporary/\(id.uuidString)", "--app-name", "X"])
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
