import XCTest
@testable import Viaduct

final class UnlockWatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    /// Feeds sightings taken every 0.2 s, like the driver does, and returns
    /// the first outcome.
    private func outcome(of sights: [UnlockWatch.Sight]) -> UnlockOutcome? {
        var watch = UnlockWatch()
        for (index, sight) in sights.enumerated() {
            if let outcome = watch.observe(sight, at: start.addingTimeInterval(Double(index) * 0.2)) {
                return outcome
            }
        }
        return nil
    }

    func testFieldEmptiedBrieflyThenSheetGoneIsUnlocked() {
        XCTAssertEqual(outcome(of: [.undecided, .rejectedLook, .rejectedLook, .undecided, .unlocked]), .unlocked)
    }

    func testRejectedLookHoldingForSettleIsRejected() {
        var watch = UnlockWatch()
        XCTAssertNil(watch.observe(.rejectedLook, at: start))
        XCTAssertNil(watch.observe(.rejectedLook, at: start.addingTimeInterval(UnlockWatch.settle - 0.1)))
        XCTAssertTrue(watch.judging)
        XCTAssertEqual(watch.observe(.rejectedLook, at: start.addingTimeInterval(UnlockWatch.settle)), .rejected)
    }

    func testSelectedThenClearedThenGoneIsUnlocked() {
        // Selected-all and emptied both read as the rejected look; the sheet
        // going away in between restarts the clock.
        let sights: [UnlockWatch.Sight] = [.rejectedLook, .rejectedLook, .rejectedLook, .undecided, .unlocked]
        XCTAssertEqual(outcome(of: sights), .unlocked)
    }

    func testInterruptedLookRestartsTheClock() {
        var watch = UnlockWatch()
        XCTAssertNil(watch.observe(.rejectedLook, at: start))
        XCTAssertNil(watch.observe(.undecided, at: start.addingTimeInterval(1)))
        XCTAssertFalse(watch.judging)
        XCTAssertNil(watch.observe(.rejectedLook, at: start.addingTimeInterval(1.2)))
        XCTAssertNil(watch.observe(.rejectedLook, at: start.addingTimeInterval(2)))
        XCTAssertEqual(watch.observe(.rejectedLook, at: start.addingTimeInterval(2.7)), .rejected)
    }
}
