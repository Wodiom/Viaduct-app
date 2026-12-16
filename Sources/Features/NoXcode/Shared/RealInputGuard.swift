import Foundation

/// Decides when it's safe to send a real click or keypress to Safari: Safari
/// is frontmost and the window that will receive the input is Safari's key
/// window. The user's own input is held off while it goes out (`InputHold`),
/// so there's normally no need to wait for them to stop typing or moving the
/// mouse. Only when that hold can't be set up does `waitUntilIdle` also wait
/// for a quiet moment.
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
        safariFrontmost() && targetIsKey()
    }

    /// Polls until `ready()` holds. Returns false if it doesn't within `giveUp` seconds.
    func waitUntilReady() async -> Bool {
        await wait(until: ready)
    }

    /// Polls until the user hasn't touched the keyboard or mouse for
    /// `quietPeriod` and `ready()` still holds. Returns false if that doesn't
    /// happen within `giveUp` seconds.
    func waitUntilIdle() async -> Bool {
        await wait { secondsSinceInput() >= Self.quietPeriod && ready() }
    }

    private func wait(until condition: () -> Bool) async -> Bool {
        if condition() { return true }
        let start = now()
        while true {
            await sleep(Self.poll)
            if condition() { return true }
            if now().timeIntervalSince(start) >= Self.giveUp { return false }
        }
    }
}
