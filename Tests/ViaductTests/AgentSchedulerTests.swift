import XCTest
@testable import Viaduct

final class AgentSchedulerTests: XCTestCase {
    private var scheduler = AgentScheduler()

    private func handle(_ event: AgentEvent, frontmost: Bool = true, locked: Bool = false) -> AgentAction {
        scheduler.handle(event, safariFrontmost: frontmost, screenLocked: locked)
    }

    func testSafariLaunchFrontmostStartsColdRun() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
    }

    func testSafariLaunchInBackgroundWaitsForActivation() {
        XCTAssertEqual(handle(.safariLaunched, frontmost: false), .waitForActivation)
        XCTAssertEqual(handle(.safariActivated), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
    }

    func testLaunchWhileRunningIsIgnored() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.safariLaunched), AgentAction.none)
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
    }

    func testStartedWithSafariOpenStartsReconcile() {
        XCTAssertEqual(handle(.started(safariRunning: true)), .start(.reconcile))
    }

    func testStartedWithSafariClosedWaitsForLaunch() {
        XCTAssertEqual(handle(.started(safariRunning: false)), AgentAction.none)
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
    }

    func testListGrowthWhileSafariOpenStartsReconcile() {
        XCTAssertEqual(handle(.started(safariRunning: true)), .start(.reconcile))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.listChanged(added: true)), .start(.reconcile))
    }

    func testListGrowthDuringRunStartsAnotherWhenItFinishes() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.listChanged(added: true)), AgentAction.none)
        XCTAssertEqual(handle(.runFinished), .start(.reconcile))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
    }

    func testListGrowthWithSafariClosedDoesNothing() {
        XCTAssertEqual(handle(.started(safariRunning: false)), AgentAction.none)
        XCTAssertEqual(handle(.listChanged(added: true)), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated), AgentAction.none)
    }

    func testListShrinkDoesNothing() {
        XCTAssertEqual(handle(.started(safariRunning: true)), .start(.reconcile))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.listChanged(added: false)), AgentAction.none)
    }

    func testRetryWhileSafariOpenStartsReconcile() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.retryRequested), .start(.reconcile))
    }

    func testRetryWithSafariClosedWaitsForLaunch() {
        XCTAssertEqual(handle(.started(safariRunning: false)), AgentAction.none)
        XCTAssertEqual(handle(.retryRequested), AgentAction.none)
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
    }

    func testRetryInBackgroundWaitsForActivation() {
        XCTAssertEqual(handle(.started(safariRunning: true)), .start(.reconcile))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.retryRequested, frontmost: false), .waitForActivation)
        XCTAssertEqual(handle(.safariActivated), .start(.reconcile))
    }

    func testExpiryWhileSafariFrontmostStartsReconcile() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.expiryDue), .start(.reconcile))
    }

    func testExpiryWithSafariClosedDoesNothing() {
        XCTAssertEqual(handle(.started(safariRunning: false)), AgentAction.none)
        XCTAssertEqual(handle(.expiryDue), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated), AgentAction.none)
    }

    func testExpiryInBackgroundWaitsForActivation() {
        XCTAssertEqual(handle(.started(safariRunning: true)), .start(.reconcile))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.expiryDue, frontmost: false), .waitForActivation)
        XCTAssertEqual(handle(.safariActivated), .start(.reconcile))
    }

    func testNoExpiryCheckWithNothingAdded() {
        XCTAssertNil(AgentScheduler.nextExpiryCheck(addedAt: [:]))
    }

    func testExpiryCheckFollowsTheOldestAdd() {
        let earlier = Date(timeIntervalSince1970: 1_000_000)
        let later = earlier.addingTimeInterval(3_600)

        let check = AgentScheduler.nextExpiryCheck(addedAt: [UUID(): later, UUID(): earlier])

        XCTAssertEqual(check, earlier.addingTimeInterval(24 * 60 * 60 + 120))
    }

    /// What a finished run neither added nor skipped, Safari already had.
    func testAlreadyLoadedIsWhatTheRunNeitherAddedNorSkipped() {
        let present = UUID(), added = UUID(), gone = UUID()
        let listed: Set<UUID> = [present, added, gone]
        let loaded = AgentStatus(lastRun: Date(), result: .loaded, error: nil, missing: [gone], added: [added])

        XCTAssertEqual(AgentScheduler.alreadyLoaded(listed, after: loaded), [present])
    }

    /// A run that didn't finish never learned what Safari has.
    func testUnfinishedRunFindsNothingLoaded() {
        let listed: Set<UUID> = [UUID()]
        for result in [AgentStatus.Result.failed, .needsUser] {
            let status = AgentStatus(lastRun: Date(), result: result, error: nil, missing: [])
            XCTAssertEqual(AgentScheduler.alreadyLoaded(listed, after: status), [])
        }
    }

    func testLockedScreenDefersUntilUnlock() {
        XCTAssertEqual(handle(.safariLaunched, locked: true), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated, locked: true), AgentAction.none)
        XCTAssertEqual(handle(.screenUnlocked), .start(.safariLaunched))
    }

    func testUnlockWithSafariInBackgroundWaitsForActivation() {
        XCTAssertEqual(handle(.safariLaunched, locked: true), AgentAction.none)
        XCTAssertEqual(handle(.screenUnlocked, frontmost: false), .waitForActivation)
        XCTAssertEqual(handle(.safariActivated), .start(.safariLaunched))
    }

    func testUnlockWithNothingPendingDoesNothing() {
        XCTAssertEqual(handle(.screenUnlocked), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated), AgentAction.none)
    }

    func testSafariQuitClearsPending() {
        XCTAssertEqual(handle(.safariLaunched, frontmost: false), .waitForActivation)
        XCTAssertEqual(handle(.safariTerminated), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated), AgentAction.none)
        XCTAssertEqual(handle(.listChanged(added: true)), AgentAction.none)
    }

    func testBusyRunWaitsForSafariToComeForward() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runBusy, frontmost: false), .waitForActivation)
        XCTAssertEqual(handle(.safariActivated), .start(.reconcile))
    }

    /// Starting straight away would only wait out the same guard again.
    func testBusyRunWithSafariInFrontStillWaits() {
        XCTAssertEqual(handle(.started(safariRunning: true)), .start(.reconcile))
        XCTAssertEqual(handle(.runBusy), .waitForActivation)
        XCTAssertEqual(handle(.safariActivated), .start(.reconcile))
    }

    func testBusyRunAfterSafariQuitWaitsForLaunch() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.safariTerminated), AgentAction.none)
        XCTAssertEqual(handle(.runBusy), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated), AgentAction.none)
    }

    // MARK: - Retrying a failed run

    /// A launch run that failed partway is retried as a reconcile, so the
    /// extensions it did add aren't added twice.
    func testTransientFailureRetriesOnce() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFailedTransient), .retryAfter(2))
        XCTAssertEqual(handle(.retryDue), .start(.reconcile))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
    }

    func testSecondTransientFailureIsFinal() {
        XCTAssertEqual(handle(.started(safariRunning: true)), .start(.reconcile))
        XCTAssertEqual(handle(.runFailedTransient), .retryAfter(2))
        XCTAssertEqual(handle(.retryDue), .start(.reconcile))
        XCTAssertEqual(handle(.runFailedTransient), AgentAction.none)
        XCTAssertEqual(handle(.retryDue), AgentAction.none)
        // The next thing that asks for a run gets its own retry.
        XCTAssertEqual(handle(.listChanged(added: true)), .start(.reconcile))
        XCTAssertEqual(handle(.runFailedTransient), .retryAfter(2))
    }

    func testNoRetryWhenSafariNotFrontmost() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFailedTransient, frontmost: false), AgentAction.none)
        XCTAssertEqual(handle(.retryDue), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated), AgentAction.none)
    }

    /// Anything asked for while the retry waits is covered by the retry.
    func testRequestsDuringRetryWaitJoinTheRetry() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFailedTransient), .retryAfter(2))
        XCTAssertEqual(handle(.listChanged(added: true)), AgentAction.none)
        XCTAssertEqual(handle(.safariActivated), AgentAction.none)
        XCTAssertEqual(handle(.retryDue), .start(.reconcile))
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
    }

    func testRetryDueWithSafariInBackgroundWaitsForIt() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFailedTransient), .retryAfter(2))
        XCTAssertEqual(handle(.retryDue, frontmost: false), .waitForActivation)
        XCTAssertEqual(handle(.safariActivated), .start(.reconcile))
        // That run was the retry.
        XCTAssertEqual(handle(.runFailedTransient), AgentAction.none)
    }

    func testSafariQuitCancelsTheRetry() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.runFailedTransient), .retryAfter(2))
        XCTAssertEqual(handle(.safariTerminated), AgentAction.none)
        XCTAssertEqual(handle(.retryDue), AgentAction.none)
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
    }

    func testSafariQuitDuringRunDropsTheQueuedRun() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.listChanged(added: true)), AgentAction.none)
        XCTAssertEqual(handle(.safariTerminated), AgentAction.none)
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
    }
}
