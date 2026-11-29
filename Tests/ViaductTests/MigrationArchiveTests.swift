import XCTest
@testable import Viaduct

@MainActor
final class MigrationArchiveTests: XCTestCase {
    private func manifest(_ json: String) throws -> MigrationArchive.Manifest {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return try d.decode(MigrationArchive.Manifest.self, from: Data(json.utf8))
    }

    func test_exportFromAnOlderVersionImports() throws {
        let json = #"{"format":1,"exported":"2026-10-01T00:00:00Z","extensions":[{"name":"Dark Reader","appName":"Dark Reader","storeId":"eimadpbcbfnmbkopoojfekhnkhdbieeh"}]}"#
        let items = MigrationArchive.queueItems(from: try manifest(json), root: TempDir.make())
        XCTAssertEqual(items.map(\.name), ["Dark Reader"])
        XCTAssertEqual(items.first?.storeId, "eimadpbcbfnmbkopoojfekhnkhdbieeh")
    }

    /// A 1.5 export can hold Firefox add-ons. Those are Lavaduct's to bring
    /// over; the Safari ones still come in.
    func test_firefoxEntriesFromA15ExportAreLeftOut() throws {
        let json = #"{"format":1,"exported":"2026-11-01T00:00:00Z","extensions":[{"name":"A","appName":"A","storeId":"eimadpbcbfnmbkopoojfekhnkhdbieeh","browser":"safari"},{"name":"B","appName":"B","storeId":"gebbhagfogifgggkldgodflihgfeippi","browser":"firefox"}]}"#
        XCTAssertEqual(MigrationArchive.queueItems(from: try manifest(json), root: TempDir.make()).map(\.name), ["A"])
    }

    func test_exportRoundTrips() throws {
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"))
        let sources = TempDir.make()
        for name in ["A", "B"] {
            try Data("zip \(name)".utf8).write(to: sources.appendingPathComponent("\(name).zip"))
            history.add(name: name, sourcePath: sources.appendingPathComponent("\(name).zip").path, appName: name,
                        installedPath: nil, adHoc: false, iconData: nil)
        }
        let zip = TempDir.make().appendingPathComponent("Viaduct extensions.zip")
        XCTAssertEqual(try MigrationArchive.export(history.records, to: zip), 2)
        let unpacked = try MigrationArchive.unpack(zip)
        defer { MigrationArchive.removeExtracted(unpacked.folder, keeping: []) }
        XCTAssertEqual(Set(unpacked.items.map(\.name)), ["A", "B"])
    }
}
