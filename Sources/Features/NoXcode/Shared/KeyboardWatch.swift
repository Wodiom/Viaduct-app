import CoreGraphics
import Foundation

/// Keeps the user's typing apart from the saved password.
///
/// A key pressed while Safari's password field has focus lands in the field:
/// it's a secure field, which turns on secure input and hides key events from
/// every event tap, so `InputHold` can't drop them. So the password only goes
/// in once the keyboard has been quiet for a moment, and afterwards the
/// system's key-down counter tells whether keys other than Viaduct's own
/// Returns went down since it did.
final class KeyboardWatch {
    /// How long no key may have gone down before the password goes in.
    static let quietPeriod: TimeInterval = 0.3
    static let poll: TimeInterval = 0.05
    /// Someone who never stops typing doesn't hold the password back longer.
    static let giveUp: TimeInterval = 5

    let secondsSinceKeyDown: () -> TimeInterval
    /// The system's running count of key-downs. It wraps around.
    let keyDowns: () -> UInt32
    let sleep: (TimeInterval) async -> Void
    let now: () -> Date

    /// The count when the password went in, nil before it has.
    private var countAtFill: UInt32?
    private var ownKeyDowns: UInt32 = 0

    init(secondsSinceKeyDown: @escaping () -> TimeInterval,
         keyDowns: @escaping () -> UInt32,
         sleep: @escaping (TimeInterval) async -> Void,
         now: @escaping () -> Date) {
        self.secondsSinceKeyDown = secondsSinceKeyDown
        self.keyDowns = keyDowns
        self.sleep = sleep
        self.now = now
    }

    static var live: KeyboardWatch {
        KeyboardWatch(
            secondsSinceKeyDown: { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) },
            keyDowns: { CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown) },
            sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
            now: Date.init
        )
    }

    /// Waits until no key has gone down for `quietPeriod`. False if the
    /// keyboard was still busy after `giveUp`; the caller goes ahead anyway.
    func waitForQuiet() async -> Bool {
        let deadline = now().addingTimeInterval(Self.giveUp)
        while secondsSinceKeyDown() < Self.quietPeriod {
            if now() >= deadline { return false }
            await sleep(Self.poll)
        }
        return true
    }

    /// The password just went into the field: count keys from here.
    func markFilled() {
        countAtFill = keyDowns()
        ownKeyDowns = 0
    }

    /// Viaduct posted a key of its own, which the system counts too.
    func countOwnKeyDown() {
        ownKeyDowns &+= 1
    }

    /// Whether keys that weren't Viaduct's went down since the last fill.
    var strayKeysSinceFill: Bool {
        guard let countAtFill else { return false }
        return keyDowns() &- countAtFill > ownKeyDowns
    }
}
