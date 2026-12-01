@testable import Viaduct
import XCTest

@MainActor
final class FreePlanBookkeepingTests: XCTestCase {
    private let now = LicenseFixtures.now

    func testALicenseKeepsEveryFreeExtension() {
        let history = ConversionHistory(defaults: TestDefaults.make())
        for name in ["A", "B"] {
            history.add(name: name, sourcePath: "/tmp/\(name)", appName: name, installedPath: nil,
                        adHoc: false, iconData: nil, freeRemovesAt: now.addingTimeInterval(7 * 86_400))
        }
        history.keepFreeExtensions()
        XCTAssertTrue(history.pendingFreeRemovals.isEmpty)
    }

    func testTheSweepRemovesWhatsDueAndLeavesTheRest() async throws {
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"))
        let app = TempDir.make().appendingPathComponent("Due.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        history.add(name: "Due", sourcePath: "/tmp/due", appName: "Due", installedPath: app.path, adHoc: false,
                    iconData: nil, freeRemovesAt: now.addingTimeInterval(-60))
        history.add(name: "Later", sourcePath: "/tmp/later", appName: "Later", installedPath: nil, adHoc: false,
                    iconData: nil, freeRemovesAt: now.addingTimeInterval(86_400))
        let license = await LicenseFixtures.manager()
        let plan = FreePlan(history: history, license: license, now: { self.now }, notifications: nil)
        var told: [String] = []
        plan.onRemoved = { told += $0.map(\.name) }
        XCTAssertEqual(plan.sync().map(\.name), ["Due"])
        XCTAssertEqual(told, ["Due"])
        XCTAssertEqual(history.records.map(\.name), ["Later"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.path))
    }

    func testASafariKeySweepsNothing() async {
        let history = ConversionHistory(defaults: TestDefaults.make(#function + ".history"))
        history.add(name: "Due", sourcePath: "/tmp/due", appName: "Due", installedPath: nil, adHoc: false,
                    iconData: nil, freeRemovesAt: now.addingTimeInterval(-60))
        let license = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.safari)])
        let plan = FreePlan(history: history, license: license, now: { self.now }, notifications: nil)
        XCTAssertTrue(plan.sync().isEmpty)
        XCTAssertEqual(history.records.map(\.name), ["Due"])
        XCTAssertNil(history.records.first?.freeRemovesAt)
    }

    func testRemovedNamesFrom15DropTheFirefoxOnes() {
        let defaults = TestDefaults.make()
        defaults.set(Data(#"[{"name":"A","browser":"safari"},{"name":"B","browser":"firefox"}]"#.utf8), forKey: "freePlanRemoved")
        XCTAssertEqual(FreePlan.RemovedNames.saved(in: defaults), ["A"])
        defaults.set(["Old"], forKey: "freePlanRemoved")   // 1.4 and earlier
        XCTAssertEqual(FreePlan.RemovedNames.saved(in: defaults), ["Old"])
        FreePlan.RemovedNames.save(["C"], in: defaults)
        XCTAssertEqual(FreePlan.RemovedNames.saved(in: defaults), ["C"])
    }

    func testLoginItemFollowsUpdatableRecordsAndPendingRemovals() {
        let store = ConversionRecord(name: "Store", sourcePath: "/tmp/s", date: now, storeId: "abcdefghijklmnopabcdefghijklmnop")
        let local = ConversionRecord(name: "Local", sourcePath: "/tmp/l", date: now)
        let pending = ConversionRecord(name: "Free", sourcePath: "/tmp/f", date: now, freeRemovesAt: now)
        XCTAssertTrue(ConverterViewModel.wantsLoginItem(autoUpdate: true, records: [store], unlimited: true))
        XCTAssertFalse(ConverterViewModel.wantsLoginItem(autoUpdate: true, records: [store], unlimited: false))
        XCTAssertFalse(ConverterViewModel.wantsLoginItem(autoUpdate: false, records: [store], unlimited: true))
        XCTAssertFalse(ConverterViewModel.wantsLoginItem(autoUpdate: true, records: [local], unlimited: true))
        XCTAssertTrue(ConverterViewModel.wantsLoginItem(autoUpdate: false, records: [pending], unlimited: false))
        var onPhone = local
        onPhone.deviceInstalls = [DeviceInstall(udid: "u", deviceName: "iPhone", version: "1", signedAt: now,
                                                expiresAt: now, account: .free)]
        XCTAssertTrue(ConverterViewModel.wantsLoginItem(autoUpdate: false, records: [onPhone], unlimited: true),
                      "a phone install has to be renewed even with store updates off")
        XCTAssertFalse(ConverterViewModel.wantsLoginItem(autoUpdate: false, records: [onPhone], unlimited: false))
    }
}
