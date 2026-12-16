import Foundation

/// What Safari did with the folders the picker handed it.
enum SelectAnswer<Alert> {
    case taken
    /// Safari showed this alert instead of loading them.
    case refused(Alert)
}

/// Watches Safari once the picker closes after Select. A folder Safari
/// won't load gets an alert a moment later; no alert within `wait` means it
/// took them. Safari writing its extension state after Select, with every
/// folder installed, shows the same sooner. The entries alone don't: they
/// outlive a quit, so a relaunch finds them there before anything is added.
enum SelectWatch {
    static let wait: TimeInterval = 1
    static let interval: TimeInterval = 0.05

    static func answer<Alert>(folders: [URL],
                              pressedAt: Date,
                              alert: () throws -> Alert?,
                              state: () -> SafariExtensionState?,
                              stateModified: () -> Date?,
                              now: () -> Date,
                              sleep: (TimeInterval) async -> Void) async throws -> SelectAnswer<Alert> {
        let deadline = now().addingTimeInterval(wait)
        while true {
            if let shown = try alert() { return .refused(shown) }
            if let modified = stateModified(), modified > pressedAt, let state = state(),
               folders.allSatisfy(state.isInstalled) {
                return .taken
            }
            if now() >= deadline { return .taken }
            await sleep(interval)
        }
    }
}
