import XCTest
@testable import Viaduct

private let root = URL(fileURLWithPath: "/Users/test/Library/Application Support/Viaduct", isDirectory: true)

/// An entry the way the app lists it: its folder under `root`, and a tree
/// hash the fake hasher below reproduces from the path.
private func entry(_ name: String) -> TemporaryEntry {
    let id = UUID()
    let path = NoXcodePaths.staged(for: id, in: root).path
    return TemporaryEntry(id: id, name: name, path: path, treeHash: "hash:" + path)
}

/// Safari's state with an entry for each folder: `installed` ones as Safari
/// leaves them after an add (and after a quit), `removed` ones uninstalled.
private func safariState(installed: [TemporaryEntry] = [], removed: [TemporaryEntry] = []) -> SafariExtensionState {
    let added = Date(timeIntervalSince1970: 1_000_000)
    var entries: [String: SafariExtensionEntry] = [:]
    for entry in installed {
        entries[SafariExtensionID.of(folder: URL(fileURLWithPath: entry.path))] =
            SafariExtensionEntry(addedDate: added, removedDate: nil)
    }
    for entry in removed {
        entries[SafariExtensionID.of(folder: URL(fileURLWithPath: entry.path))] =
            SafariExtensionEntry(addedDate: added, removedDate: added.addingTimeInterval(60))
    }
    return SafariExtensionState(entries: entries)
}

/// Plays back one state per read; the last one repeats.
private final class StateReads {
    private var states: [SafariExtensionState?]
    private(set) var count = 0

    init(_ states: [SafariExtensionState?]) {
        self.states = states
    }

    func next() -> SafariExtensionState? {
        count += 1
        return states.count > 1 ? states.removeFirst() : states[0]
    }
}

final class RestoreRunTests: XCTestCase {
    private let a = entry("A")
    private let b = entry("B")
    private let c = entry("C")
    private let finished = Date(timeIntervalSince1970: 2_000_000)

    private func run(_ trigger: RestoreTrigger = .safariLaunched,
                     driver: FakeSafariDriver,
                     passwords: InMemoryPasswordStore = InMemoryPasswordStore(password: "aaaa"),
                     entries: [TemporaryEntry]? = nil,
                     list: TemporaryList?? = nil,
                     folderExists: @escaping (String) -> Bool = { _ in true },
                     treeHash: @escaping (String) -> String? = { "hash:" + $0 },
                     sessionAdded: Set<UUID>? = nil,
                     expiring: Set<UUID> = [],
                     states: StateReads = StateReads([nil])) async -> AgentStatus {
        let loaded = list ?? TemporaryList(extensions: entries ?? [a, b])
        let end = finished
        return await RestoreRun(driver: driver, passwords: passwords, root: root, list: { loaded },
                                folderExists: folderExists, treeHash: treeHash, now: { end },
                                safariState: states.next, sessionAdded: sessionAdded, expiring: expiring,
                                pause: { _ in }, log: { _ in }).run(trigger).status
    }

    /// Only a step that timed out or couldn't find its control is worth
    /// running again straight away.
    func testTimeoutAndMissingControlAreTransient() async {
        let list = TemporaryList(extensions: [a, b])
        let cases: [(DriverError, Bool)] = [
            (.timeout("add"), true),
            (.controlNotFound("Settings window"), true),
            (.notReady("add"), false),
            (.safariQuit, false),
        ]
        for (error, transient) in cases {
            let driver = FakeSafariDriver()
            driver.errors = ["add": error]
            let outcome = await RestoreRun(driver: driver, passwords: InMemoryPasswordStore(password: "aaaa"),
                                           root: root, list: { list },
                                           folderExists: { _ in true }, treeHash: { "hash:" + $0 }, now: Date.init,
                                           safariState: { nil }, sessionAdded: [], expiring: [],
                                           pause: { _ in }, log: { _ in }).run(.safariLaunched)
            XCTAssertEqual(outcome.transient, transient, "\(error)")
        }

        let unverified = FakeSafariDriver()
        unverified.nameLists = [["A"]]
        let verify = await RestoreRun(driver: unverified, passwords: InMemoryPasswordStore(password: "aaaa"),
                                      root: root, list: { list },
                                      folderExists: { _ in true }, treeHash: { "hash:" + $0 }, now: Date.init,
                                      safariState: { nil }, sessionAdded: [], expiring: [],
                                      pause: { _ in }, log: { _ in }).run(.safariLaunched)
        XCTAssertEqual(verify.status.error, "verify")
        XCTAssertFalse(verify.transient)
    }

    /// A list that failed its signature check never reaches Safari.
    func testUnverifiedListFailsWithoutTouchingSafari() async {
        let driver = FakeSafariDriver()
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords, list: .some(nil))

        XCTAssertEqual(driver.calls, [])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "list", missing: []))
        XCTAssertEqual(passwords.read(), "aaaa")
    }

    /// With every extension uninstalled in Safari there's nothing to add, so
    /// Safari's Settings never opens.
    func testEmptyListLoadsWithoutTouchingSafari() async {
        let driver = FakeSafariDriver()
        let states = StateReads([nil])

        let status = await run(.reconcile, driver: driver, entries: [], states: states)

        XCTAssertEqual(driver.calls, [])
        XCTAssertEqual(states.count, 0)
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: []))
    }

    func testChangedFolderIsSkippedAndReported() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A"]]
        let changed = b.path

        let status = await run(driver: driver, treeHash: { $0 == changed ? "something else" : "hash:" + $0 })

        XCTAssertEqual(driver.chooseCalls, [[a.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [b.id],
                                           added: [a.id]))
    }

    func testEntryWithoutTreeHashIsSkipped() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A"]]
        var unhashed = b
        unhashed.treeHash = nil

        let status = await run(driver: driver, entries: [a, unhashed])

        XCTAssertEqual(driver.chooseCalls, [[a.path]])
        XCTAssertEqual(status.missing, [b.id])
    }

    /// The agent loads only folders the app staged, whatever the list says.
    func testPathOutsideTemporaryFolderIsSkipped() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A"]]
        var elsewhere = b
        elsewhere.path = "/Users/test/Downloads/evil"
        elsewhere.treeHash = "hash:" + elsewhere.path
        var otherID = c
        otherID.path = a.path
        otherID.treeHash = a.treeHash

        let status = await run(driver: driver, entries: [a, elsewhere, otherID])

        XCTAssertEqual(driver.chooseCalls, [[a.path]])
        XCTAssertEqual(status.missing, [b.id, c.id])
        XCTAssertEqual(status.added, [a.id])
    }

    /// Safari keeps its entries across a quit, so the ones it still lists
    /// from the last session mean nothing on a fresh launch: everything is
    /// added, without a look at Settings → Extensions.
    func testFreshLaunchSkipsBeforeCheck() async {
        let driver = FakeSafariDriver()
        let states = StateReads([safariState(installed: [a, b])])

        let status = await run(driver: driver, sessionAdded: [], states: states)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"),
            .unlockOutcome(5), .choose([a.path, b.path]), .close,
        ])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id, b.id]))
    }

    /// Loaded means the agent added it this session and the user hasn't
    /// uninstalled it since; an entry left from an earlier session isn't.
    func testLoadedMeansAddedThisSessionAndNotRemoved() async {
        let driver = FakeSafariDriver()
        let states = StateReads([safariState(installed: [a, c], removed: [b]), safariState(installed: [a, b, c])])

        let status = await run(.reconcile, driver: driver, entries: [a, b, c], sessionAdded: [a.id, b.id],
                               states: states)

        XCTAssertEqual(driver.count(.names), 0)
        XCTAssertEqual(driver.chooseCalls, [[b.path, c.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [b.id, c.id]))
    }

    /// Safari's list shows names that don't match the records (it shows the
    /// manifest's name); the run goes by ID and never reads them.
    func testVerifyUsesStateNotNames() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["Alpha Extension", "Beta Extension"]]
        let states = StateReads([safariState(installed: [a, b])])

        let status = await run(driver: driver, sessionAdded: [], states: states)

        XCTAssertEqual(driver.count(.names), 0)
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id, b.id]))
    }

    func testVerifyFailsWhenSafariHasNoLiveEntry() async {
        let driver = FakeSafariDriver()
        let states = StateReads([safariState(installed: [a], removed: [b])])

        let status = await run(driver: driver, sessionAdded: [], states: states)

        XCTAssertEqual(driver.calls.last, .close)
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "verify", missing: [],
                                           added: [a.id]))
    }

    /// On a relaunch Safari still lists the folder from its last session, so
    /// only the driver's watch after Select can tell that Safari refused it.
    func testSingleFolderRefusedOnRelaunchIsNotLoaded() async {
        let driver = FakeSafariDriver()
        driver.errors = ["choose": .timeout("add")]
        let states = StateReads([safariState(installed: [a])])

        let status = await run(driver: driver, entries: [a], sessionAdded: [], states: states)

        XCTAssertEqual(driver.chooseCalls, [[a.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "add", missing: []))
    }

    /// The one-by-one fallback stops at the folder Safari refuses. The one
    /// it took before that is reported, so the next run leaves it alone; the
    /// refused one isn't, though Safari still has its entry from before.
    func testFolderTakenBeforeARefusalIsReportedAdded() async {
        let driver = FakeSafariDriver()
        driver.multiSelectWorks = false
        driver.refused = [b.path]
        driver.sheets = [.touchID, .alreadyUnlocked]
        let states = StateReads([safariState(installed: [a, b, c])])

        let status = await run(driver: driver, entries: [a, b, c], sessionAdded: [], states: states)

        XCTAssertEqual(driver.chooseCalls, [[a.path, b.path, c.path], [a.path], [b.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "add", missing: [],
                                           added: [a.id]))
    }

    /// Safari's state doesn't change when it drops an extension after 24
    /// hours, so the expiry run looks in Settings → Extensions for the due
    /// ones and leaves alone what's still there.
    func testExpiryRunKeepsDueExtensionStillInPane() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["A"]]
        let states = StateReads([safariState(installed: [a, b])])

        let status = await run(.reconcile, driver: driver, sessionAdded: [b.id], expiring: [a.id], states: states)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .close])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: []))
    }

    func testExpiryRunReaddsDueExtensionGoneFromPane() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["B"]]
        let states = StateReads([safariState(installed: [a, b])])

        let status = await run(.reconcile, driver: driver, sessionAdded: [b.id], expiring: [a.id], states: states)

        XCTAssertEqual(driver.count(.names), 1)
        XCTAssertEqual(driver.chooseCalls, [[a.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id]))
    }

    /// Safari writes its state a moment after the picker closes.
    func testVerifyWaitsForSafariToWriteItsState() async {
        let driver = FakeSafariDriver()
        let states = StateReads([safariState(), safariState(installed: [a]), safariState(installed: [a, b])])

        let status = await run(driver: driver, sessionAdded: [], states: states)

        XCTAssertEqual(states.count, 3)
        XCTAssertEqual(status.result, .loaded)
        XCTAssertEqual(status.added, [a.id, b.id])
    }

    /// Without Full Disk Access the state can't be read, and the run checks
    /// Settings → Extensions by name before and after, as it always did.
    func testUnreadablePlistFallsBackToNames() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["A"], ["A", "B"]]

        let status = await run(.reconcile, driver: driver, sessionAdded: [a.id], states: StateReads([nil]))

        XCTAssertEqual(driver.count(.names), 2)
        XCTAssertEqual(driver.chooseCalls, [[b.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [b.id]))
    }

    /// The agent started while Safari was open, so it doesn't know what this
    /// session has. One look at Settings → Extensions tells it, and what the
    /// run found there is what the agent tracks from then on.
    func testAgentStartedMidSessionSeedsFromPane() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [["A"]]
        let states = StateReads([safariState(installed: [a, b])])

        let status = await run(.reconcile, driver: driver, sessionAdded: nil, states: states)

        XCTAssertEqual(driver.count(.names), 1)
        XCTAssertEqual(driver.chooseCalls, [[b.path]])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [b.id]))
        XCTAssertEqual(AgentScheduler.alreadyLoaded([a.id, b.id], after: status), [a.id])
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

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .close])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: []))
    }

    func testRejectedPasswordIsDeletedAndNeverRetried() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.rejected, .stillOpen]
        driver.strayKeys = [false]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"),
            .unlockOutcome(5), .unlockOutcome(120), .close,
        ])
        XCTAssertEqual(driver.fillCount, 1)
        XCTAssertNil(passwords.read())
        XCTAssertEqual(status.result, .needsUser)
    }

    /// Keys the user typed between the fill and the Return reached the
    /// secure field, so the rejection says nothing about the password. It's
    /// kept and entered once more.
    func testRejectionWithStrayKeysTriesOnceMore() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.rejected, .unlocked]
        driver.strayKeys = [true]
        driver.nameLists = [[], ["A", "B"]]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5),
            .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5),
            .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(passwords.read(), "aaaa")
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id, b.id]))
    }

    /// A sheet left undecided after stray keys gets the same one extra try.
    func testStillOpenWithStrayKeysTriesOnceMore() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.stillOpen, .unlocked]
        driver.strayKeys = [true]
        driver.nameLists = [[], ["A", "B"]]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.fillCount, 2)
        XCTAssertEqual(driver.count(.unlockOutcome(120)), 0)
        XCTAssertEqual(passwords.read(), "aaaa")
        XCTAssertEqual(status.result, .loaded)
    }

    /// Only one extra try per run: stray keys spoiling that one too leave the
    /// sheet to the user, and the password stays.
    func testStrayKeysTwiceWaitsForUserAndKeepsPassword() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.rejected, .rejected, .stillOpen]
        driver.strayKeys = [true]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5),
            .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5),
            .unlockOutcome(120), .close,
        ])
        XCTAssertEqual(passwords.read(), "aaaa")
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .needsUser, error: nil, missing: []))
    }

    /// The extra try went in with a quiet keyboard and Safari still said no:
    /// the password itself is wrong, so it goes.
    func testCleanRejectionOnTheExtraTryDeletesPassword() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.rejected, .rejected, .stillOpen]
        driver.strayKeys = [true, false]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.fillCount, 2)
        XCTAssertEqual(driver.count(.unlockOutcome(120)), 1)
        XCTAssertNil(passwords.read())
        XCTAssertEqual(status.result, .needsUser)
    }

    /// Typing filled the field again right after Safari rejected it, so the
    /// driver says the try was spoiled rather than waiting the sheet out.
    func testSpoiledTryIsRetriedAndKeepsPassword() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.spoiled, .unlocked]
        driver.nameLists = [[], ["A", "B"]]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5),
            .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5),
            .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(passwords.read(), "aaaa")
        XCTAssertEqual(status.result, .loaded)
    }

    func testSpoiledTwiceWaitsForUserAndKeepsPassword() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.spoiled, .spoiled, .stillOpen]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.fillCount, 2)
        XCTAssertEqual(driver.count(.unlockOutcome(120)), 1)
        XCTAssertEqual(passwords.read(), "aaaa")
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .needsUser, error: nil, missing: []))
    }

    /// A rejection after a spoiled try, with no typing this time: the
    /// password itself is wrong.
    func testCleanRejectionAfterSpoiledTryDeletesPassword() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.spoiled, .rejected, .stillOpen]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.fillCount, 2)
        XCTAssertNil(passwords.read())
        XCTAssertEqual(status.result, .needsUser)
    }

    /// The user's own wait isn't retried, whatever they typed meanwhile.
    func testStrayKeysWhileWaitingForUserChangeNothing() async {
        let driver = FakeSafariDriver()
        driver.submitResults = [false]
        driver.outcomes = [.stillOpen]
        driver.strayKeys = [true]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.fillCount, 1)
        XCTAssertEqual(passwords.read(), "aaaa")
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

    /// Cancel on the sheet after the saved password went in: the run stops
    /// for the user straight away, and the password, which Safari never
    /// judged, stays.
    func testCancelledAfterPasswordStopsAndKeepsIt() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.cancelled]
        let passwords = InMemoryPasswordStore(password: "aaaa")

        let status = await run(driver: driver, passwords: passwords)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"),
            .unlockOutcome(5), .close,
        ])
        XCTAssertEqual(passwords.read(), "aaaa")
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .needsUser, error: nil, missing: []))
    }

    func testCancelledWhileWaitingForUserNeedsUser() async {
        let driver = FakeSafariDriver()
        driver.outcomes = [.cancelled]

        let status = await run(driver: driver, passwords: InMemoryPasswordStore())

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .add, .unlockOutcome(120), .close,
        ])
        XCTAssertEqual(status.result, .needsUser)
        XCTAssertEqual(driver.chooseCalls, [])
    }

    func testNoSavedPasswordWaitsForUser() async {
        let driver = FakeSafariDriver()
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver, passwords: InMemoryPasswordStore())

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .add, .unlockOutcome(120),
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
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"),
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
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .add, .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(status.result, .loaded)
    }

    func testConfirmOnlyPromptWaitsForUser() async {
        let driver = FakeSafariDriver()
        driver.sheets = [.confirmOnly]
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .add, .unlockOutcome(120),
            .choose([a.path, b.path]), .names, .close,
        ])
        XCTAssertEqual(status.result, .loaded)
    }

    func testRestoreAddsAllFoldersWithOneAdd() async {
        let driver = FakeSafariDriver()
        driver.acceptsMultipleFolders = true
        driver.nameLists = [[], ["A", "B", "C"]]

        let status = await run(driver: driver, entries: [a, b, c])

        XCTAssertEqual(driver.count(.add), 1)
        XCTAssertEqual(driver.chooseCalls, [[a.path, b.path, c.path]])
        XCTAssertEqual(status.result, .loaded)
    }

    /// When the picker won't take the folders together, each gets its own Add,
    /// and the password still goes in only once.
    func testMultiSelectThatDoesntTakeFallsBackToOneAddPerFolder() async {
        let driver = FakeSafariDriver()
        driver.acceptsMultipleFolders = true
        driver.multiSelectWorks = false
        driver.sheets = [.touchID, .alreadyUnlocked]
        driver.nameLists = [[], ["A", "B", "C"]]

        let status = await run(driver: driver, entries: [a, b, c])

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5), .choose([a.path, b.path, c.path]),
            .add, .choose([a.path]),
            .add, .choose([b.path]),
            .add, .choose([c.path]),
            .names, .close,
        ])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id, b.id, c.id]))
    }

    /// Safari refused what Select handed it (an alert instead of the
    /// extensions) and the driver dismissed the alert. Safari is unlocked by
    /// then, so every folder goes in with its own Add and no further unlock.
    func testMultiSelectRefusedAfterSelectStillLoadsOneByOne() async {
        let driver = FakeSafariDriver()
        driver.multiSelectWorks = false
        driver.sheets = [.touchID, .alreadyUnlocked]
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.chooseCalls, [[a.path, b.path], [a.path], [b.path]])
        XCTAssertEqual(driver.count(.add), 3)
        XCTAssertEqual(driver.fillCount, 1)
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id, b.id]))
    }

    /// Any other failure in the picker still ends the run.
    func testChooseFailureOtherThanMultiSelectEndsTheRun() async {
        let driver = FakeSafariDriver()
        driver.errors = ["choose": .controlNotFound("Select button")]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.chooseCalls, [[a.path, b.path]])
        XCTAssertEqual(driver.count(.add), 1)
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "Select button", missing: []))
    }

    func testLaterAddsSkipTheUnlock() async {
        let driver = FakeSafariDriver()
        driver.acceptsMultipleFolders = false
        driver.sheets = [.touchID, .alreadyUnlocked]
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"), .unlockOutcome(5), .choose([a.path]),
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

    /// An unlock sheet left up by an earlier run would keep the Extensions
    /// list from showing. The run clears it first; Add brings up its own.
    func testLeftoverUnlockSheetIsDismissedBeforeReadingNames() async {
        let driver = FakeSafariDriver()
        driver.settingsAlreadyOpen = true
        driver.leftoverSheet = true
        driver.nameLists = [[], ["A", "B"]]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [
            .waitForUsableSafari, .open, .dismissLeftoverSheet, .names,
            .add, .choosePasswordEntry, .fill("aaaa"), .submit("aaaa"),
            .unlockOutcome(5), .choose([a.path, b.path]), .names,
        ])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .loaded, error: nil, missing: [],
                                           added: [a.id, b.id]))
    }

    func testLeftoverSheetThatWontCloseReportsBusy() async {
        let driver = FakeSafariDriver()
        driver.leftoverSheet = true
        driver.errors = ["dismissLeftoverSheet": .notReady("dismissLeftoverUnlockSheet")]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .dismissLeftoverSheet, .close])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "busy", missing: []))
    }

    func testControlNotFoundClosesAndFails() async {
        let driver = FakeSafariDriver()
        driver.errors = ["add": .controlNotFound("add")]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .add, .close])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "add", missing: []))
    }

    func testGuardGivingUpClosesAndReportsBusy() async {
        let driver = FakeSafariDriver()
        driver.errors = ["add": .notReady("add")]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .add, .close])
        XCTAssertEqual(status, AgentStatus(lastRun: finished, result: .failed, error: "busy", missing: []))
    }

    func testSafariQuitStopsQuietly() async {
        let driver = FakeSafariDriver()
        driver.errors = ["add": .safariQuit]

        let status = await run(driver: driver)

        XCTAssertEqual(driver.calls, [.waitForUsableSafari, .open, .dismissLeftoverSheet, .names, .add])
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

    // MARK: - Waiting for Safari

    /// The real driver with Safari's process looked up through `lookup`. It
    /// never gets as far as real input here.
    private func axDriver(ready: @escaping () -> Bool,
                          terminated: @escaping (pid_t) -> Bool = { _ in false },
                          lookup: AXSafariDriver.Lookup) -> AXSafariDriver {
        AXSafariDriver(guard: { _ in
                           RealInputGuard(secondsSinceInput: { 0 }, safariFrontmost: { false }, targetIsKey: { false },
                                          sleep: { _ in }, now: Date.init)
                       },
                       hold: InputHold(tap: InputHoldTests.FakeTap(), cursor: InputHoldTests.FakeCursor(at: .zero),
                                       now: Date.init),
                       keyboard: KeyboardWatch(secondsSinceKeyDown: { 10 }, keyDowns: { 0 }, sleep: { _ in },
                                               now: Date.init),
                       safariState: { nil },
                       stateModified: { nil },
                       safariReady: ready,
                       safariTerminated: terminated,
                       log: { _ in },
                       lookup: lookup)
    }

    /// Viaduct's extension saying Safari is up is enough, even while AX can't
    /// see a window yet. The window check keeps going until it arrives.
    func testReadySignalEndsTheWaitWithoutWindows() async {
        var signals = 0
        var windowLookups = 0
        let driver = axDriver(ready: { signals += 1; return signals >= 3 },
                              lookup: .init(runningPID: { 42 }, frontmostPID: { 42 },
                                            hasWindow: { _ in windowLookups += 1; return false }))

        let usable = await driver.waitForUsableSafari()

        XCTAssertTrue(usable)
        XCTAssertEqual(signals, 3)
        XCTAssertEqual(windowLookups, 2)
    }

    /// Ready or not, nothing is clicked until Safari is in front.
    func testReadySignalStillWaitsForSafariInFront() async {
        var frontmostLookups = 0
        let driver = axDriver(ready: { true },
                              lookup: .init(runningPID: { 42 },
                                            frontmostPID: { frontmostLookups += 1; return frontmostLookups >= 3 ? 42 : 7 },
                                            hasWindow: { _ in false }))

        let usable = await driver.waitForUsableSafari()

        XCTAssertTrue(usable)
        XCTAssertEqual(frontmostLookups, 3)
    }

    func testWaitEndsWhenSafariIsGone() async {
        let driver = axDriver(ready: { true },
                              lookup: .init(runningPID: { nil }, frontmostPID: { 42 }, hasWindow: { _ in true }))

        let usable = await driver.waitForUsableSafari()

        XCTAssertFalse(usable)
    }

    // MARK: - Safari quitting

    /// The Safari the run started with is the one it drives. Once the system
    /// says that one terminated, the run is over, even if a new Safari is
    /// already up.
    func testSafariTerminatedDuringRunIsAQuit() async {
        var running: pid_t = 42
        var terminated = false
        let driver = axDriver(ready: { true }, terminated: { $0 == 42 && terminated },
                              lookup: .init(runningPID: { running }, frontmostPID: { running },
                                            hasWindow: { _ in false }))
        let usable = await driver.waitForUsableSafari()
        XCTAssertTrue(usable)

        terminated = true
        running = 43

        await XCTAssertThrowsErrorAsync(try await driver.openDeveloperSettings()) { error in
            XCTAssertEqual(error as? DriverError, .safariQuit)
        }
    }

    /// A Safari whose process has exited is gone, whether or not the
    /// termination notice has come through yet.
    func testSafariWhoseProcessExitedIsAQuit() async throws {
        let exited = Process()
        exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exited.run()
        exited.waitUntilExit()
        let pid = exited.processIdentifier
        var running: pid_t = pid
        let driver = axDriver(ready: { true },
                              lookup: .init(runningPID: { running }, frontmostPID: { running },
                                            hasWindow: { _ in false }))
        let usable = await driver.waitForUsableSafari()
        XCTAssertTrue(usable)
        // Safari relaunched as a new process meanwhile.
        running = 43

        await XCTAssertThrowsErrorAsync(try await driver.openDeveloperSettings()) { error in
            XCTAssertEqual(error as? DriverError, .safariQuit)
        }
    }
}
