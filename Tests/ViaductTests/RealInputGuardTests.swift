import XCTest
@testable import Viaduct

final class RealInputGuardTests: XCTestCase {
    /// A clock whose sleep moves time forward instantly.
    final class FakeClock {
        var current = Date(timeIntervalSince1970: 1_000_000)
        var sleeps: [TimeInterval] = []
    }

    private func makeGuard(
        clock: FakeClock = FakeClock(),
        secondsSinceInput: @escaping () -> TimeInterval = { 10 },
        safariFrontmost: @escaping () -> Bool = { true },
        targetIsKey: @escaping () -> Bool = { true }
    ) -> RealInputGuard {
        RealInputGuard(
            secondsSinceInput: secondsSinceInput,
            safariFrontmost: safariFrontmost,
            targetIsKey: targetIsKey,
            sleep: { seconds in
                clock.sleeps.append(seconds)
                clock.current = clock.current.addingTimeInterval(seconds)
            },
            now: { clock.current }
        )
    }

    func testReadyNeedsAllThree() {
        XCTAssertTrue(makeGuard().ready())
        XCTAssertFalse(makeGuard(secondsSinceInput: { 0 }).ready())
        XCTAssertFalse(makeGuard(safariFrontmost: { false }).ready())
        XCTAssertFalse(makeGuard(targetIsKey: { false }).ready())
    }

    func testRecentInputBlocks() {
        XCTAssertFalse(makeGuard(secondsSinceInput: { 0.29 }).ready())
        XCTAssertTrue(makeGuard(secondsSinceInput: { 0.31 }).ready())
    }

    func testWaitsThenSucceeds() async {
        let clock = FakeClock()
        let guard_ = makeGuard(clock: clock, safariFrontmost: { clock.sleeps.count >= 5 })
        let result = await guard_.waitUntilReady()
        XCTAssertTrue(result)
        XCTAssertEqual(clock.sleeps.count, 5)
    }

    func testGivesUpAfter30Seconds() async {
        let clock = FakeClock()
        let start = clock.current
        let guard_ = makeGuard(clock: clock, targetIsKey: { false })
        let result = await guard_.waitUntilReady()
        XCTAssertFalse(result)
        XCTAssertGreaterThanOrEqual(clock.current.timeIntervalSince(start), 30 - 1e-6)
        XCTAssertLessThan(clock.current.timeIntervalSince(start), 30.5)
        XCTAssertTrue(clock.sleeps.allSatisfy { $0 == 0.1 })
        XCTAssertFalse(clock.sleeps.isEmpty)
    }
}
