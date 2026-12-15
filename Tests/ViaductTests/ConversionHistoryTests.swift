import XCTest
@testable import Viaduct

@MainActor
final class ConversionHistoryTests: XCTestCase {
    private let darkReaderId = "eimadpbcbfnmbkopoojfekhnkhdbieeh"

    func makeHistory(defaults: UserDefaults? = nil, test: String = #function) -> ConversionHistory {
        ConversionHistory(defaults: defaults ?? TestDefaults.make(test + ".history"))
    }

    /// A record whose .app is on disk, under a scratch folder.
    @discardableResult
    func addInstalled(_ history: ConversionHistory, name: String = "Dark Reader", storeId: String? = nil) throws -> URL {
        let app = TempDir.make().appendingPathComponent("\(name).app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        history.add(name: name, sourcePath: TempDir.make().appendingPathComponent("\(name).crx").path, appName: name,
                    installedPath: app.path, adHoc: false, iconData: nil, storeId: storeId)
        return app
    }

    func testRecordsWrittenBeforeFirefoxStillDecode() throws {
        let json = #"[{"id":"5C1F9E9A-0B5D-4E8B-9C59-3F2A1D7E6B10","name":"Dark Reader","sourcePath":"/sources/Dark Reader.crx","appName":"Dark Reader","installedPath":"/Applications/Dark Reader.app","date":783820800,"adHoc":false,"lastUpdateFailed":true,"iconData":"iVBORw0KGgo=","storeId":"eimadpbcbfnmbkopoojfekhnkhdbieeh","chromeId":"eimadpbcbfnmbkopoojfekhnkhdbieeh","version":"4.9.99","lastUpdateCheck":783907200,"freeRemovesAt":784425600}]"#
        let defaults = TestDefaults.make()
        defaults.set(Data(json.utf8), forKey: "conversionHistory")
        let rec = try XCTUnwrap(makeHistory(defaults: defaults).records.first)   // a decode failure would drop all history
        XCTAssertEqual(rec.id.uuidString, "5C1F9E9A-0B5D-4E8B-9C59-3F2A1D7E6B10")
        XCTAssertEqual(rec.installedPath, "/Applications/Dark Reader.app")
        XCTAssertEqual(rec.date, Date(timeIntervalSinceReferenceDate: 783_820_800))
        XCTAssertEqual(rec.adHoc, false); XCTAssertEqual(rec.lastUpdateFailed, true)
        XCTAssertEqual(rec.iconData, Data(base64Encoded: "iVBORw0KGgo="))
        XCTAssertEqual(rec.chromeId, "eimadpbcbfnmbkopoojfekhnkhdbieeh"); XCTAssertEqual(rec.version, "4.9.99")
        XCTAssertEqual(rec.lastUpdateCheck, Date(timeIntervalSinceReferenceDate: 783_907_200))
        XCTAssertEqual(rec.freeRemovesAt, Date(timeIntervalSinceReferenceDate: 784_425_600))
    }

    /// 1.5's history mixes Safari and Firefox records. The Firefox ones are
    /// Lavaduct's now: they drop out of the list, and out of the saved history
    /// at the next save, while the Safari ones stay as they were. Lavaduct
    /// finds them under their own key.
    func testFirefoxRecordsFrom15AreLeftOutAndTheRestSurvive() throws {
        let json = #"""
        [{"id":"0E0E0E0E-0000-4000-8000-000000000001","name":"Dark Reader","sourcePath":"/sources/firefox/Dark Reader.crx","appName":"Dark Reader","date":783820800,"browser":"firefox","addonId":"darkreader@viaduct","profilePath":"/profiles/a","freeRemovesAt":784425600},
         {"id":"0E0E0E0E-0000-4000-8000-000000000002","name":"Raindrop.io","sourcePath":"/sources/Raindrop.io.crx","appName":"Raindrop.io","installedPath":"/Applications/Raindrop.io.app","date":783820800,"browser":"safari"},
         {"id":"0E0E0E0E-0000-4000-8000-000000000003","name":"Momentum","sourcePath":"/sources/Momentum.crx","date":783820800}]
        """#
        let defaults = TestDefaults.make()
        defaults.set(Data(json.utf8), forKey: "conversionHistory")
        let history = makeHistory(defaults: defaults)
        XCTAssertEqual(history.records.map(\.name), ["Raindrop.io", "Momentum"])
        XCTAssertTrue(history.pendingFreeRemovals.isEmpty)   // the Firefox one's removal date went with it

        history.clear()
        try addInstalled(history)
        let saved = try XCTUnwrap(defaults.data(forKey: "conversionHistory"))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("browser"))

        let forLavaduct = try XCTUnwrap(defaults.data(forKey: ConversionHistory.firefoxHistoryKey))
        let kept = try XCTUnwrap(JSONSerialization.jsonObject(with: forLavaduct) as? [[String: Any]])
        XCTAssertEqual(kept.map { $0["name"] as? String }, ["Dark Reader"])
        XCTAssertEqual(kept.first?["addonId"] as? String, "darkreader@viaduct")
        // Loading again doesn't add it twice.
        defaults.set(Data(json.utf8), forKey: "conversionHistory")
        _ = makeHistory(defaults: defaults)
        let again = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: ConversionHistory.firefoxHistoryKey))) as? [[String: Any]])
        XCTAssertEqual(again.count, 1)
    }

    func testConvertingTheSameAppAgainReplacesItsRecord() {
        let history = makeHistory()
        history.add(name: "Dark Reader", sourcePath: "/s/a.crx", appName: "Dark Reader", installedPath: nil,
                    adHoc: false, iconData: nil, version: "4.9.99")
        history.add(name: "Dark Reader", sourcePath: "/s/a.crx", appName: "Dark Reader", installedPath: nil,
                    adHoc: false, iconData: nil, version: "4.9.100")
        XCTAssertEqual(history.records.map(\.version), ["4.9.100"])
    }

    func testIsInstalledNeedsTheAppOnDisk() throws {
        let history = makeHistory()
        let app = try addInstalled(history, storeId: darkReaderId)
        XCTAssertTrue(history.isInstalled(storeId: darkReaderId))
        XCTAssertTrue(history.isInstalled(chromeId: darkReaderId))
        try FileManager.default.removeItem(at: app)
        XCTAssertFalse(history.isInstalled(storeId: darkReaderId))
    }

    func testArchivingTheArchivedCopyAgainKeepsIt() throws {   // what Convert Again does
        let root = TempDir.make()
        let crx = TempDir.make().appendingPathComponent("x.crx"); try Data("crx".utf8).write(to: crx)
        let first = try XCTUnwrap(ExtensionUpdater.archiveSource(crx.path, appName: "Dark Reader", root: root))
        XCTAssertEqual(first, root.appendingPathComponent("Dark Reader.crx").path)
        XCTAssertEqual(ExtensionUpdater.archiveSource(first, appName: "Dark Reader", root: root), first)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: first)), Data("crx".utf8))
    }

    func testStorePageRemoveDeletesTheAppAndTheRecord() throws {
        let history = makeHistory()
        let app = try addInstalled(history, storeId: darkReaderId)
        try addInstalled(history, name: "Momentum")
        XCTAssertTrue(history.removeByStoreId(darkReaderId))
        XCTAssertEqual(history.records.map(\.name), ["Momentum"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.path))
        XCTAssertFalse(history.removeByStoreId(darkReaderId))   // nothing left with that id
    }

    func testPruneDropsRecordsWhoseAppWasDeleted() throws {
        let history = makeHistory()
        let gone = try addInstalled(history, name: "Gone")
        try addInstalled(history, name: "Kept")
        history.add(name: "Never installed", sourcePath: "/s/n.crx", appName: "Never installed", installedPath: nil,
                    adHoc: nil, iconData: nil)
        try FileManager.default.removeItem(at: gone)
        history.pruneDeleted()
        XCTAssertEqual(history.records.map(\.name), ["Never installed", "Kept"])
    }

    func testRemovingKeepsASourceAnotherRecordStillUses() throws {
        let history = makeHistory()
        let source = TempDir.make().appendingPathComponent("shared.crx"); try Data("crx".utf8).write(to: source)
        for name in ["A", "B"] {
            history.add(name: name, sourcePath: source.path, appName: name, installedPath: nil, adHoc: nil, iconData: nil)
        }
        history.remove(history.records[0])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        history.remove(history.records[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    private func deviceInstall(_ udid: String, version: String = "1.0") -> DeviceInstall {
        DeviceInstall(udid: udid, deviceName: "Phone \(udid)", version: version,
                      signedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
                      expiresAt: Date(timeIntervalSinceReferenceDate: 800_604_800), account: .free)
    }

    func testDeviceInstallsSurviveARelaunchAndReplaceByDevice() throws {
        let defaults = TestDefaults.make()
        let history = makeHistory(defaults: defaults)
        try addInstalled(history)
        let id = history.records[0].id
        XCTAssertNil(history.records[0].deviceInstalls)
        history.upsertDeviceInstall(id: id, deviceInstall("A"))
        history.upsertDeviceInstall(id: id, deviceInstall("B"))
        history.upsertDeviceInstall(id: id, deviceInstall("A", version: "2.0"))
        history.markDeviceAttempt(id: id, udid: "B", errorKind: .locked, at: Date(timeIntervalSinceReferenceDate: 800_100_000))

        let reloaded = try XCTUnwrap(makeHistory(defaults: defaults).records.first?.deviceInstalls)
        XCTAssertEqual(reloaded.map(\.udid), ["A", "B"])
        XCTAssertEqual(reloaded[0].version, "2.0")
        XCTAssertEqual(reloaded[1].lastErrorKind, .locked)
        XCTAssertEqual(reloaded[1].lastAttempt, Date(timeIntervalSinceReferenceDate: 800_100_000))

        history.forgetDevice(id: id, udid: "A")
        history.forgetDevice(id: id, udid: "B")
        XCTAssertNil(history.records[0].deviceInstalls)
    }

    /// Converting the same extension again keeps the bundle id, so the phone
    /// it's on still has to be kept current.
    func testConvertingAgainKeepsTheDevices() throws {
        let history = makeHistory()
        try addInstalled(history)
        history.upsertDeviceInstall(id: history.records[0].id, deviceInstall("A"))
        try addInstalled(history)
        XCTAssertEqual(history.records.count, 1)
        XCTAssertEqual(history.records[0].deviceInstalls?.map(\.udid), ["A"])
    }

    /// Records saved before temporary installs existed have no `temporary` key.
    func testOldRecordsDecodeWithoutTemporary() throws {
        let json = #"[{"id":"5C1F9E9A-0B5D-4E8B-9C59-3F2A1D7E6B10","name":"Dark Reader","sourcePath":"/sources/Dark Reader.crx","appName":"Dark Reader","installedPath":"/Applications/Dark Reader.app","date":783820800,"adHoc":false}]"#
        let defaults = TestDefaults.make()
        defaults.set(Data(json.utf8), forKey: "conversionHistory")
        let rec = try XCTUnwrap(makeHistory(defaults: defaults).records.first)
        XCTAssertNil(rec.temporary)
    }

    func testAnErrorKindFromANewerEngineReadsAsOther() throws {
        let json = #"{"udid":"A","deviceName":"Phone","version":"1","signedAt":0,"expiresAt":0,"account":"free","lastErrorKind":"somethingNew"}"#
        XCTAssertEqual(try JSONDecoder().decode(DeviceInstall.self, from: Data(json.utf8)).lastErrorKind, .other)
    }
}
