import XCTest
@testable import Viaduct

@MainActor
final class ShortcutsTests: XCTestCase {
    func test_listSkipsDeletedApps() throws {
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"))
        let app = TempDir.make().appendingPathComponent("A.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        history.add(name: "A", sourcePath: "/s/A.crx", appName: "A", installedPath: app.path, adHoc: false, iconData: nil)
        history.add(name: "B", sourcePath: "/s/B.crx", appName: "B",
                    installedPath: TempDir.make().appendingPathComponent("B.app").path, adHoc: false, iconData: nil)

        let entries = ListConvertedExtensionsIntent.entries(in: history)
        XCTAssertEqual(entries.map(\.name), ["A"])
        // Each entry is its record, so Shortcuts can look it up again by id.
        XCTAssertEqual(entries.map(\.id), history.records.filter { history.isPresent($0) }.map(\.id))
    }

    func test_entryReadsAsItsName() throws {
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"))
        let app = TempDir.make().appendingPathComponent("Dark Reader.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        history.add(name: "Dark Reader", sourcePath: "/s/x.crx", appName: "Dark Reader", installedPath: app.path,
                    adHoc: false, iconData: nil)
        let entry = try XCTUnwrap(ListConvertedExtensionsIntent.entries(in: history).first)
        XCTAssertEqual(String(localized: entry.displayRepresentation.title), "Dark Reader")
        XCTAssertNil(entry.displayRepresentation.subtitle)
    }
}
