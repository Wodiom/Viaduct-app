import XCTest
@testable import Viaduct

final class KeyboardWatchTests: XCTestCase {
    /// A keyboard on a clock whose sleep moves time forward instantly. Keys
    /// go down at `keyTimes`, seconds after the start.
    final class FakeKeyboard {
        let start = Date(timeIntervalSince1970: 1_000_000)
        lazy var current = start
        var sleeps: [TimeInterval] = []
        var keyTimes: [TimeInterval] = []
        var counter: UInt32 = 0

        var elapsed: TimeInterval { current.timeIntervalSince(start) }

        func secondsSinceKeyDown() -> TimeInterval {
            guard let last = keyTimes.last(where: { $0 <= elapsed + 1e-9 }) else { return 1_000 }
            return elapsed - last
        }
    }

    private func makeWatch(_ keyboard: FakeKeyboard) -> KeyboardWatch {
        KeyboardWatch(secondsSinceKeyDown: keyboard.secondsSinceKeyDown,
                      keyDowns: { keyboard.counter },
                      sleep: { seconds in
                          keyboard.sleeps.append(seconds)
                          keyboard.current = keyboard.current.addingTimeInterval(seconds)
                      },
                      now: { keyboard.current })
    }

    func testQuietKeyboardDoesNotWait() async {
        let keyboard = FakeKeyboard()

        let quiet = await makeWatch(keyboard).waitForQuiet()

        XCTAssertTrue(quiet)
        XCTAssertEqual(keyboard.sleeps, [])
    }

    /// Someone typing for a second: the fill waits until 0.3 s after their
    /// last key, looking every 50 ms.
    func testBusyKeyboardWaitsUntilQuiet() async {
        let keyboard = FakeKeyboard()
        keyboard.keyTimes = stride(from: 0, through: 1.0, by: 0.1).map { $0 }

        let quiet = await makeWatch(keyboard).waitForQuiet()

        XCTAssertTrue(quiet)
        XCTAssertGreaterThanOrEqual(keyboard.elapsed, 1.3 - 1e-6)
        XCTAssertLessThan(keyboard.elapsed, 1.35 + 1e-6)
        XCTAssertTrue(keyboard.sleeps.allSatisfy { $0 == 0.05 })
    }

    /// A keyboard that never goes quiet doesn't hold the password back for
    /// more than 5 s.
    func testNeverQuietGoesAheadAfterFiveSeconds() async {
        let keyboard = FakeKeyboard()
        keyboard.keyTimes = stride(from: 0, through: 60, by: 0.05).map { $0 }

        let quiet = await makeWatch(keyboard).waitForQuiet()

        XCTAssertFalse(quiet)
        XCTAssertGreaterThanOrEqual(keyboard.elapsed, 5 - 1e-6)
        XCTAssertLessThan(keyboard.elapsed, 5.05 + 1e-6)
    }

    func testNoFillMeansNoStrayKeys() {
        let keyboard = FakeKeyboard()
        let watch = makeWatch(keyboard)
        keyboard.counter = 40

        XCTAssertFalse(watch.strayKeysSinceFill)
    }

    /// Viaduct's own Returns go through the same counter; only keys beyond
    /// them are someone else's.
    func testOwnKeysAreNotStray() {
        let keyboard = FakeKeyboard()
        keyboard.counter = 10
        let watch = makeWatch(keyboard)
        watch.markFilled()

        keyboard.counter = 11
        watch.countOwnKeyDown()
        XCTAssertFalse(watch.strayKeysSinceFill)

        keyboard.counter = 12
        XCTAssertTrue(watch.strayKeysSinceFill)
    }

    /// Each fill starts the count again.
    func testRefillResetsTheCount() {
        let keyboard = FakeKeyboard()
        let watch = makeWatch(keyboard)
        watch.markFilled()
        keyboard.counter = 5
        watch.countOwnKeyDown()
        XCTAssertTrue(watch.strayKeysSinceFill)

        watch.markFilled()
        keyboard.counter = 6
        watch.countOwnKeyDown()
        XCTAssertFalse(watch.strayKeysSinceFill)
    }

    func testCounterWrappingAround() {
        let keyboard = FakeKeyboard()
        keyboard.counter = .max
        let watch = makeWatch(keyboard)
        watch.markFilled()

        keyboard.counter = 0
        watch.countOwnKeyDown()
        XCTAssertFalse(watch.strayKeysSinceFill)

        keyboard.counter = 1
        XCTAssertTrue(watch.strayKeysSinceFill)
    }
}
