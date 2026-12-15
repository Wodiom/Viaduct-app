import XCTest
@testable import Viaduct

final class RestoreRunTests: XCTestCase {
    private let a = TemporaryEntry(id: UUID(), name: "A", path: "/Temporary/A/staged_extension")
    private let b = TemporaryEntry(id: UUID(), name: "B", path: "/Temporary/B/staged_extension")
    private let c = TemporaryEntry(id: UUID(), name: "C", path: "/Temporary/C/staged_extension")
    private let finished = Date(timeIntervalSince1970: 2_000_000)

    private func run(_ trigger: RestoreTrigger = .safariLaunched,
                     driver: FakeSafariDriver,
                     passwords: InMemoryPasswordStore = InMemoryPasswordStore(password: "aaaa"),
                     entries: [TemporaryEntry]? = nil,
                     folderExists: @escaping (String) -> Bool = { _ in true }) async -> AgentStatus {
        let list = TemporaryList(extensions: entries ?? [a, b])
        let end = finished
        return await RestoreRun(driver: driver, passwords: passwords, list: { list },
                                folderExists: folderExists, now: { end }).run(trigger)
    }

    func testColdLaunchAddsEveryFolder() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .names, .add, .choosePasswordEntry, .fill("aaaa"), .submit,
            .unlockOutcome(5), .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id, b.id]))
    }

    func testReconcileAddsOnlyMissing() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["A"], ["A", "B"]]

        let status = await run(.reconcile, driver: driver)

        XCTAssertEqual(driver.chooseCalls, [[b.path]])
        XCTAssertEqual(status.result, .loaded)
    }

    func testReconcileWithNothingMissingNeverPressesAdd() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["A", "B"]]

        let status = await run(.reconcile, driver: driver)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .names, .close])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: []))
    }

    func testRejectedPasswordIsDeletedAndNeverRetried() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.rejected, .stillOpen]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .names, .add, .choosePasswordEntry, .fill("aaaa"), .submit,
            .unlockOutcome(5), .unlockOutcome(120), .close,
        ])
        XCTAssertEqual(driver.fillCount, 1)
        XCTAssertNil(passwords.read())
        XCTAssertEqual(status.result, .needsUser)
    }

    func testRejectedPasswordThenUserApprovesStillLoads() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.rejected, .unlocked]
        driver.nameLists = [[], ["A", "B"]]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.chooseCalls, [[a.path, b.path]])
        XCTAssertEqual(driver.count(.unlockOutcome(120)), 1)
        XCTAssertNil(passwords.read())
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .needsUser, error: nil, missing: [],
                                           added: [a.id, b.id]))
    }

    func testNoSavedPasswordWaitsForUser() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver, passwords: InMemoryPasswordStore())

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .names, .add, .unlockOutcome(120),
            .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(status.result, .loaded)
    }

    func testGuardGivesUpFallsBackToUser() async {
        let driver = FakeSafariDriver()
        driver.submitResults = [false]
        driver.nameLists = [[], ["A", "B"]]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .names, .add, .choosePasswordEntry, .fill("aaaa"), .submit,
            .unlockOutcome(120), .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(passwords.read(), "aaaa")
        XCTAssertEqual(status.result, .loaded)
    }

    func testAlreadyUnlockedSkipsPassword() async {
        let driver = FakeSafariDriver()
        driver.sheets = [.alreadyUnlocked]
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .names, .add, .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(status.result, .loaded)
    }

    func testConfirmOnlyPromptWaitsForUser() async {
        let driver = FakeSafariDriver()
        driver.sheets = [.confirmOnly]
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .names, .add, .unlockOutcome(120),
            .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(status.result, .loaded)
    }

    func testColdLaunchChoosesAllFoldersInOnePicker() async {
        let driver = FakeSafariDriver()
        driver.acceptsMultipleFolders = true
        driver.nameLists = [[], ["A", "B", "C"]]

        let status = await run(driver: driver, entries: [a, b, c])

        XCTAssertEqual(driver.count(.add), 1)
        XCTAssertEqual(driver.chooseCalls, [[a.path, b.path, c.path]])
        XCTAssertEqual(status.result, .loaded)
    }

    func testLaterAddsSkipTheUnlock() async {
        let driver = FakeSafariDriver()
        driver.acceptsMultipleFolders = false
        driver.sheets = [.touchID, .alreadyUnlocked]
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit, .unlockOutcome(5), .choose([a.path]),
            .add, .choose([b.path]),
            .names, .close,
        ])
        XCTAssertEqual(driver.fillCount, 1)
        XCTAssertEqual(status.result, .loaded)
    }

    func testLeavesSettingsOpenWhenUserHadItOpen() async {
        let driver = FakeSafariDriver()
        driver.settingsAlreadyOpen = true
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.count(.close), 0)
        XCTAssertEqual(status.result, .loaded)
    }

    func testControlNotFoundClosesAndFails() async {
        let driver = FakeSafariDriver()
        driver.errors = ["add": .controlNotFound("add")]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .names, .add, .close])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "add", missing: []))
    }

    func testSafariQuitStopsQuietly() async {
        let driver = FakeSafariDriver()
        driver.errors = ["add": .safariQuit]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .names, .add])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "safariQuit", missing: []))

        let neverUsable = FakeSafariDriver()
        neverUsable.safariUsable = false

        let neverUsableStatus = await run(driver: neverUsable)

        XCTAssertEqual(neverUsable.calls, [.waitForUsableSafari])
        XCTAssertEqual(neverUsableStatus.result, .failed)
        XCTAssertEqual(neverUsableStatus.error, "safariQuit")
    }

    func testMissingFolderIsSkippedAndReported() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A"]]
        let missingPath = b.path

        let status = await run(driver: driver, folderExists: { $0 != missingPath })

        XCTAssertEqual(driver.chooseCalls, [[a.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [b.id],
                                           added: [a.id]))
    }

    func testOnlyMissingFoldersNeverPressesAdd() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["A"]]
        let missingPath = b.path

        let status = await run(driver: driver, folderExists: { $0 != missingPath })

        XCTAssertEqual(driver.count(.add), 0)
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [b.id]))
    }

    func testStatusListsOnlyEntriesAddedThisRun() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["A"], ["A", "B"]]
        let missingPath = c.path

        let status = await run(.reconcile, driver: driver, entries: [a, b, c],
                               folderExists: { $0 != missingPath })

        XCTAssertEqual(status.added, [b.id])
        XCTAssertEqual(status.missing, [c.id])
    }

    func testOneFolderPerAddWhenPickerTakesOne() async {
        let driver = FakeSafariDriver()
        driver.acceptsMultipleFolders = false
        driver.sheets = [.touchID, .alreadyUnlocked]
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.count(.add), 2)
        XCTAssertEqual(driver.chooseCalls, [[a.path], [b.path]])
        XCTAssertEqual(status.result, .loaded)
    }

    func testVerifyFailsWhenANameIsMissing() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.chooseCalls, [[a.path, b.path]])
        XCTAssertEqual(driver.calls.last, .close)
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "verify", missing: [],
                                           added: [a.id]))
    }
}
