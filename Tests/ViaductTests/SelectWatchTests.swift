import XCTest
@testable import Viaduct

/// A clock that moves only when the watch sleeps.
private final class FakeClock {
    var now: Date

    init(_ start: Date) {
        now = start
    }

    func sleep(_ seconds: TimeInterval) async {
        now = now.addingTimeInterval(seconds)
    }
}

final class SelectWatchTests: XCTestCase {
    private let pressed = Date(timeIntervalSince1970: 1_800_000_000)
    private let a = URL(fileURLWithPath: "/Users/test/Temporary/A", isDirectory: true)
    private let b = URL(fileURLWithPath: "/Users/test/Temporary/B", isDirectory: true)

    private func state(installed: [URL], removed: [URL] = []) -> SafariExtensionState {
        let date = Date(timeIntervalSince1970: 1_000_000)
        var entries: [String: SafariExtensionEntry] = [:]
        for folder in installed {
            entries[SafariExtensionID.of(folder: folder)] = SafariExtensionEntry(addedDate: date, removedDate: nil)
        }
        for folder in removed {
            entries[SafariExtensionID.of(folder: folder)] = SafariExtensionEntry(addedDate: date, removedDate: date)
        }
        return SafariExtensionState(entries: entries)
    }

    private func watch(clock: FakeClock,
                       alert: @escaping () -> String? = { nil },
                       state: @escaping () -> SafariExtensionState?,
                       modified: @escaping () -> Date?) async throws -> SelectAnswer<String> {
        try await SelectWatch.answer(folders: [a, b], pressedAt: pressed, alert: alert, state: state,
                                     stateModified: modified, now: { clock.now }, sleep: clock.sleep)
    }

    /// Safari wrote its state after Select with both folders in it: they're
    /// taken, without sitting out the rest of the second.
    func testWriteAfterSelectWithEveryFolderEndsTheWatchEarly() async throws {
        let clock = FakeClock(pressed)
        let written = pressed.addingTimeInterval(0.08)
        let entries = state(installed: [a, b])

        let answer = try await watch(clock: clock, state: { entries },
                                     modified: { clock.now >= written ? written : self.pressed.addingTimeInterval(-60) })

        guard case .taken = answer else { return XCTFail("expected taken, got \(answer)") }
        XCTAssertEqual(clock.now.timeIntervalSince(pressed), 0.1, accuracy: 0.001)
    }

    /// Entries left from before a Safari quit look the same as fresh ones,
    /// so without a write the watch waits the full second, and no alert in
    /// that time means Safari took the folders.
    func testOldEntriesWithoutAWriteWaitTheFullSecond() async throws {
        let clock = FakeClock(pressed)
        let entries = state(installed: [a, b])

        let answer = try await watch(clock: clock, state: { entries }, modified: { self.pressed.addingTimeInterval(-60) })

        guard case .taken = answer else { return XCTFail("expected taken, got \(answer)") }
        XCTAssertGreaterThanOrEqual(clock.now.timeIntervalSince(pressed), SelectWatch.wait)
    }

    /// A write that leaves a folder uninstalled doesn't show Safari took it.
    func testWriteWithAFolderStillRemovedKeepsWatching() async throws {
        let clock = FakeClock(pressed)
        let entries = state(installed: [a], removed: [b])

        let answer = try await watch(clock: clock, state: { entries }, modified: { self.pressed.addingTimeInterval(0.01) })

        guard case .taken = answer else { return XCTFail("expected taken, got \(answer)") }
        XCTAssertGreaterThanOrEqual(clock.now.timeIntervalSince(pressed), SelectWatch.wait)
    }

    func testAlertMeansRefused() async throws {
        let clock = FakeClock(pressed)
        let entries = state(installed: [a, b])
        let shownAt = pressed.addingTimeInterval(0.3)

        let answer = try await watch(clock: clock, alert: { clock.now >= shownAt ? "not a valid extension" : nil },
                                     state: { entries }, modified: { self.pressed.addingTimeInterval(-60) })

        guard case .refused(let alert) = answer else { return XCTFail("expected refused, got \(answer)") }
        XCTAssertEqual(alert, "not a valid extension")
    }
}
