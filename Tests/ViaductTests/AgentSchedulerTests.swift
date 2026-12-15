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

    func testSafariQuitDuringRunDropsTheQueuedRun() {
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
        XCTAssertEqual(handle(.listChanged(added: true)), AgentAction.none)
        XCTAssertEqual(handle(.safariTerminated), AgentAction.none)
        XCTAssertEqual(handle(.runFinished), AgentAction.none)
        XCTAssertEqual(handle(.safariLaunched), .start(.safariLaunched))
    }
}
