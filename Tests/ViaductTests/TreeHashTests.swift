import XCTest
@testable import Viaduct

final class TreeHashTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = TempDir.make().appendingPathComponent("staged_extension", isDirectory: true)
        try write("manifest.json", "{\"name\":\"Dark Reader\"}")
        try write("js/background.js", "console.log(1)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    private func write(_ path: String, _ contents: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    func testSameFilesHashTheSame() throws {
        let hash = try XCTUnwrap(TreeHash.of(folder.path))
        XCTAssertEqual(hash.count, 64)
        XCTAssertEqual(TreeHash.of(folder.path), hash)
    }

    func testChangedBytesChangeTheHash() throws {
        let before = try XCTUnwrap(TreeHash.of(folder.path))
        try write("js/background.js", "console.log(2)")
        XCTAssertNotEqual(TreeHash.of(folder.path), before)
    }

    func testAddedFileChangesTheHash() throws {
        let before = try XCTUnwrap(TreeHash.of(folder.path))
        try write("js/extra.js", "")
        XCTAssertNotEqual(TreeHash.of(folder.path), before)
    }

    func testRenamedFileChangesTheHash() throws {
        let before = try XCTUnwrap(TreeHash.of(folder.path))
        try FileManager.default.moveItem(at: folder.appendingPathComponent("js/background.js"),
                                         to: folder.appendingPathComponent("js/content.js"))
        XCTAssertNotEqual(TreeHash.of(folder.path), before)
    }

    /// Finder drops a .DS_Store into any folder the user opens; it isn't part
    /// of the extension.
    func testFinderMetadataIsIgnored() throws {
        let before = try XCTUnwrap(TreeHash.of(folder.path))
        try write("js/.DS_Store", "finder")
        XCTAssertEqual(TreeHash.of(folder.path), before)
    }

    func testSymlinkInsideHasNoHash() throws {
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("js/linked.js"),
                                                   withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        XCTAssertNil(TreeHash.of(folder.path))
    }

    func testSymlinkedFolderHasNoHash() throws {
        let link = folder.deletingLastPathComponent().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertNil(TreeHash.of(link.path))
    }

    func testMissingFolderHasNoHash() {
        XCTAssertNil(TreeHash.of(folder.appendingPathComponent("nope").path))
    }
}
