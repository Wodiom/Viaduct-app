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
///
/// Both go by the counter. The time since the last key-down misses keys
/// typed into a secure field; the counter sees them.
final class KeyboardWatch {
    /// How long the counter has to stand still before the password goes in.
    static let quietPeriod: TimeInterval = 0.3
    static let poll: TimeInterval = 0.05
    /// Someone who never stops typing doesn't hold the password back longer.
    static let giveUp: TimeInterval = 5

    /// The system's running count of key-downs. It wraps around.
    let keyDowns: () -> UInt32
    let sleep: (TimeInterval) async -> Void
    let now: () -> Date

    /// The count when the password went in, nil before it has.
    private var countAtFill: UInt32?
    private var ownKeyDowns: UInt32 = 0

    init(keyDowns: @escaping () -> UInt32,
         sleep: @escaping (TimeInterval) async -> Void,
         now: @escaping () -> Date) {
        self.keyDowns = keyDowns
        self.sleep = sleep
        self.now = now
    }

    static var live: KeyboardWatch {
        KeyboardWatch(
            keyDowns: { CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown) },
            sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
            now: Date.init
        )
    }

    /// Waits until the key-down counter has stood still for `quietPeriod`,
    /// so even an idle keyboard costs that long. False if the keyboard was
    /// still busy after `giveUp`; the caller goes ahead anyway.
    func waitForQuiet() async -> Bool {
        let start = now()
        var count = keyDowns()
        var stillSince = start
        while true {
            await sleep(Self.poll)
            let time = now()
            let latest = keyDowns()
            if latest != count {
                count = latest
                stillSince = time
            }
            if time.timeIntervalSince(stillSince) >= Self.quietPeriod { return true }
            if time.timeIntervalSince(start) >= Self.giveUp { return false }
        }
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
