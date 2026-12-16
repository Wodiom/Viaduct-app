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

    func testSheetGoneForCancelSettleIsCancelled() {
        var watch = UnlockWatch()
        XCTAssertNil(watch.observe(.gone, at: start))
        XCTAssertTrue(watch.judging)
        XCTAssertNil(watch.observe(.gone, at: start.addingTimeInterval(UnlockWatch.cancelSettle - 0.1)))
        XCTAssertEqual(watch.observe(.gone, at: start.addingTimeInterval(UnlockWatch.cancelSettle)), .cancelled)
    }

    func testSheetSwitchingLooksIsNotACancel() {
        // Touch ID to password: the sheet is missing for a moment, then back.
        XCTAssertNil(outcome(of: [.undecided, .gone, .gone, .undecided, .undecided, .undecided, .undecided]))
    }

    func testSheetGoneThenPickerIsUnlocked() {
        XCTAssertEqual(outcome(of: [.undecided, .gone, .gone, .unlocked]), .unlocked)
    }

    /// The user typed into the field after Safari rejected what the Return
    /// sent: the field never stays emptied or selected, but it doesn't hold
    /// the password either. That holding for `settle` is a spoiled try.
    func testTypingOverARejectionIsSpoiled() {
        var watch = UnlockWatch()
        XCTAssertNil(watch.observe(.rejectedLook, at: start))
        XCTAssertNil(watch.observe(.spoiledLook, at: start.addingTimeInterval(0.1)))
        XCTAssertTrue(watch.judging)
        XCTAssertNil(watch.observe(.rejectedLook, at: start.addingTimeInterval(0.8)))
        XCTAssertNil(watch.observe(.spoiledLook, at: start.addingTimeInterval(1.5)))
        XCTAssertEqual(watch.observe(.spoiledLook, at: start.addingTimeInterval(0.1 + UnlockWatch.settle)), .spoiled)
    }

    /// Keys typed while a right password is being taken: the sheet goes and
    /// the picker comes.
    func testSpoiledLookThenPickerIsUnlocked() {
        XCTAssertEqual(outcome(of: [.spoiledLook, .spoiledLook, .gone, .unlocked]), .unlocked)
    }

    func testSpoiledLookInterruptedRestartsTheClock() {
        var watch = UnlockWatch()
        XCTAssertNil(watch.observe(.spoiledLook, at: start))
        XCTAssertNil(watch.observe(.undecided, at: start.addingTimeInterval(1)))
        XCTAssertFalse(watch.judging)
        XCTAssertNil(watch.observe(.spoiledLook, at: start.addingTimeInterval(1.2)))
        XCTAssertNil(watch.observe(.spoiledLook, at: start.addingTimeInterval(2)))
        XCTAssertEqual(watch.observe(.spoiledLook, at: start.addingTimeInterval(2.7)), .spoiled)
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
