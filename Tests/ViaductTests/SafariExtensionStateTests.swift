import XCTest
@testable import Viaduct

final class SafariExtensionStateTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SafariExtensionStateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func writePlist(_ root: [String: Any]) throws -> URL {
        let url = dir.appendingPathComponent("Extensions.plist")
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try data.write(to: url)
        return url
    }

    private func unsignedKey(_ id: String) -> String {
        "com.apple.Safari.UnpackedExtensions.\(id) (UNSIGNED)"
    }

    func testIDHashesFileURLWithTrailingSlash() {
        // Safari 27.3 stored the extension loaded from this folder under this ID.
        let folder = URL(fileURLWithPath: "/tmp/viaduct-uninstall-spike")
        XCTAssertEqual(SafariExtensionID.of(folder: folder),
                       "7827CB69E1EA7E9A91F25205F055993E3AFE2389441437C00589DF787FB7AEBA")
    }

    func testParsesAddedAndRemovedDates() throws {
        let installed = dir.appendingPathComponent("installed", isDirectory: true)
        let removed = dir.appendingPathComponent("removed", isDirectory: true)
        let added = Date(timeIntervalSince1970: 1_800_000_000)
        let gone = Date(timeIntervalSince1970: 1_800_000_100)
        let url = try writePlist([
            unsignedKey(SafariExtensionID.of(folder: installed)): [
                "AddedDate": added, "Enabled": true, "Permissions": ["storage"],
            ],
            unsignedKey(SafariExtensionID.of(folder: removed)): [
                "AddedDate": added, "RemovedDate": gone, "Enabled": true,
            ],
        ])

        let state = try XCTUnwrap(SafariExtensionState.load(from: url))

        XCTAssertEqual(state.entry(for: installed), SafariExtensionEntry(addedDate: added, removedDate: nil))
        XCTAssertEqual(state.entry(for: removed), SafariExtensionEntry(addedDate: added, removedDate: gone))
        XCTAssertNil(state.entry(for: dir.appendingPathComponent("never-added", isDirectory: true)))
    }

    func testIgnoresSignedExtensions() throws {
        let url = try writePlist([
            "com.magicelk235.viaduct.Extension (V8K8L3ZSD5)": [
                "AddedDate": Date(), "Enabled": true,
            ],
        ])

        let state = try XCTUnwrap(SafariExtensionState.load(from: url))

        XCTAssertTrue(state.entries.isEmpty)
    }

    func testInstalledMeansAnEntryWithoutRemovedDate() {
        let installed = dir.appendingPathComponent("installed", isDirectory: true)
        let removed = dir.appendingPathComponent("removed", isDirectory: true)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let state = SafariExtensionState(entries: [
            SafariExtensionID.of(folder: installed): SafariExtensionEntry(addedDate: date, removedDate: nil),
            SafariExtensionID.of(folder: removed): SafariExtensionEntry(addedDate: date, removedDate: date),
        ])

        XCTAssertTrue(state.isInstalled(installed))
        XCTAssertFalse(state.isInstalled(removed))
        XCTAssertFalse(state.isInstalled(dir.appendingPathComponent("never-added", isDirectory: true)))
    }

    /// Only an entry that's new, or that came back from being uninstalled,
    /// shows Safari took the folder just now. One it already had says nothing:
    /// adding the same folder again leaves it as it was.
    func testNewlyInstalledNeedsEveryFolderToChange() {
        let fresh = dir.appendingPathComponent("fresh", isDirectory: true)
        let back = dir.appendingPathComponent("back", isDirectory: true)
        let stale = dir.appendingPathComponent("stale", isDirectory: true)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let live = SafariExtensionEntry(addedDate: date, removedDate: nil)
        let before = SafariExtensionState(entries: [
            SafariExtensionID.of(folder: back): SafariExtensionEntry(addedDate: date, removedDate: date),
            SafariExtensionID.of(folder: stale): live,
        ])
        let after = SafariExtensionState(entries: [
            SafariExtensionID.of(folder: fresh): live,
            SafariExtensionID.of(folder: back): live,
            SafariExtensionID.of(folder: stale): live,
        ])

        XCTAssertTrue(after.newlyInstalled([fresh, back], since: before))
        XCTAssertFalse(after.newlyInstalled([fresh, stale], since: before))
        XCTAssertFalse(before.newlyInstalled([fresh], since: before))
    }

    func testUnreadableFileIsNil() throws {
        XCTAssertNil(SafariExtensionState.load(from: dir.appendingPathComponent("missing.plist")))

        let garbage = dir.appendingPathComponent("garbage.plist")
        try Data("not a plist".utf8).write(to: garbage)
        XCTAssertNil(SafariExtensionState.load(from: garbage))
    }
}
