import Foundation

/// Decides when it's safe to send a real click or keypress to Safari: Safari
/// is frontmost and the window that will receive the input is Safari's key
/// window. The user's own input is held off while it goes out (`InputHold`),
/// so there's no need to wait for them to stop typing or moving the mouse.
struct RealInputGuard {
    static let poll: TimeInterval = 0.1
    static let giveUp: TimeInterval = 30

    let safariFrontmost: () -> Bool
    let targetIsKey: () -> Bool
    let sleep: (TimeInterval) async -> Void
    let now: () -> Date

    func ready() -> Bool {
        safariFrontmost() && targetIsKey()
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
