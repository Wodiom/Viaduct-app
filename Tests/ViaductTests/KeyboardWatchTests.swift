import XCTest
@testable import Viaduct

final class KeyboardWatchTests: XCTestCase {
    /// A keyboard on a clock whose sleep moves time forward instantly. Its
    /// key-down counter starts at `counter` and goes up by one at each of
    /// `keyTimes`, seconds after the start.
    final class FakeKeyboard {
        let start = Date(timeIntervalSince1970: 1_000_000)
        lazy var current = start
        var sleeps: [TimeInterval] = []
        var keyTimes: [TimeInterval] = []
        var counter: UInt32 = 0

        var elapsed: TimeInterval { current.timeIntervalSince(start) }

        func keyDowns() -> UInt32 {
            counter &+ UInt32(keyTimes.filter { $0 <= elapsed + 1e-9 }.count)
        }
    }

    private func makeWatch(_ keyboard: FakeKeyboard) -> KeyboardWatch {
        KeyboardWatch(keyDowns: keyboard.keyDowns,
                      sleep: { seconds in
                          keyboard.sleeps.append(seconds)
                          keyboard.current = keyboard.current.addingTimeInterval(seconds)
                      },
                      now: { keyboard.current })
    }

    /// Only watching the counter can tell the keyboard is quiet, so even an
    /// idle one costs the quiet period.
    func testQuietKeyboardWaitsTheQuietPeriod() async {
        let keyboard = FakeKeyboard()
        keyboard.counter = 7

        let quiet = await makeWatch(keyboard).waitForQuiet()

        XCTAssertTrue(quiet)
        XCTAssertGreaterThanOrEqual(keyboard.elapsed, 0.3 - 1e-6)
        XCTAssertLessThan(keyboard.elapsed, 0.35 + 1e-6)
        XCTAssertTrue(keyboard.sleeps.allSatisfy { $0 == 0.05 })
    }

    /// Someone typing for a second: the fill waits until the counter has
    /// stood still for 0.3 s after their last key, looking every 50 ms.
    func testBusyKeyboardWaitsUntilQuiet() async {
        let keyboard = FakeKeyboard()
        keyboard.keyTimes = stride(from: 0, through: 1.0, by: 0.1).map { $0 }

        let quiet = await makeWatch(keyboard).waitForQuiet()

        XCTAssertTrue(quiet)
        XCTAssertGreaterThanOrEqual(keyboard.elapsed, 1.3 - 1e-6)
        // The last key shows at the next look, up to 50 ms late, and the
        // quiet period is counted in looks too.
        XCTAssertLessThan(keyboard.elapsed, 1.4 + 1e-3)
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

    /// The counter wrapping around while someone types is still a key.
    func testCounterWrappingWhileTypingIsNotQuiet() async {
        let keyboard = FakeKeyboard()
        keyboard.counter = .max
        keyboard.keyTimes = stride(from: 0.1, through: 1.0, by: 0.1).map { $0 }

        let quiet = await makeWatch(keyboard).waitForQuiet()

        XCTAssertTrue(quiet)
        XCTAssertGreaterThanOrEqual(keyboard.elapsed, 1.3 - 1e-6)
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
