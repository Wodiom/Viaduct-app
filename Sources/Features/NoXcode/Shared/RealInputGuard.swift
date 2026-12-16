import Foundation

/// Decides when it's safe to send a real click or keypress to Safari: the user
/// hasn't touched the keyboard or mouse for a moment, Safari is frontmost, and
/// the window that will receive the input is Safari's key window.
struct RealInputGuard {
    static let quietPeriod: TimeInterval = 0.3
    static let poll: TimeInterval = 0.1
    static let giveUp: TimeInterval = 30

    let secondsSinceInput: () -> TimeInterval
    let safariFrontmost: () -> Bool
    let targetIsKey: () -> Bool
    let sleep: (TimeInterval) async -> Void
    let now: () -> Date

    func ready() -> Bool {
        secondsSinceInput() >= Self.quietPeriod && safariFrontmost() && targetIsKey()
    }

    /// Polls until `ready()` holds. Returns false if it doesn't within `giveUp` seconds.
    func waitUntilReady() async -> Bool {
        if ready() { return true }
        let start = now()
        while true {
            await sleep(Self.poll)
            if ready() { return true }
            if now().timeIntervalSince(start) >= Self.giveUp { return false }
        }
    }
}
