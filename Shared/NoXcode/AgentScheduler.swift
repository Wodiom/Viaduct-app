import Foundation

/// What ViaductAgent hears about: its own start, Safari coming and going,
/// changes to `temporary.json`, a retry from the app, and the screen unlocking.
enum AgentEvent {
    case started(safariRunning: Bool)
    case safariLaunched
    case safariActivated
    case safariTerminated
    case listChanged(added: Bool)
    case retryRequested
    case screenUnlocked
    case runFinished
}

enum AgentAction: Equatable {
    case none
    case start(RestoreTrigger)
    /// A run is due but Safari is in the background. The agent clicks and
    /// types into Safari, so it waits until the user brings Safari forward.
    case waitForActivation
}

/// Decides when a restore run starts. One run at a time; anything that asks
/// for a run meanwhile is remembered and started once the current run ends.
/// A run needs Safari frontmost and the screen unlocked, so a run that's due
/// while either isn't true waits for `safariActivated` or `screenUnlocked`.
struct AgentScheduler {
    private(set) var running = false
    private(set) var pending: RestoreTrigger?
    private(set) var safariRunning = false

    mutating func handle(_ e: AgentEvent, safariFrontmost: Bool, screenLocked: Bool) -> AgentAction {
        switch e {
        case .started(let open):
            safariRunning = open
            guard open else { return .none }
            return request(.reconcile, safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .safariLaunched:
            safariRunning = true
            // A run already going reads Safari's list itself, so a second
            // launch notice adds nothing to it.
            guard !running else { return .none }
            return request(.safariLaunched, safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .listChanged(added: true), .retryRequested:
            // With Safari closed there's nothing to add to; its next launch
            // runs against the whole list anyway.
            guard safariRunning else { return .none }
            return request(.reconcile, safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .listChanged(added: false):
            return .none
        case .safariActivated:
            return startPending(safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .screenUnlocked:
            return startPending(safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .safariTerminated:
            safariRunning = false
            pending = nil
            return .none
        case .runFinished:
            running = false
            return startPending(safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        }
    }

    private mutating func request(_ trigger: RestoreTrigger, safariFrontmost: Bool, screenLocked: Bool) -> AgentAction {
        // A launch that's still waiting stays a launch: reconcile asks for
        // nothing more than it does.
        if pending != .safariLaunched { pending = trigger }
        if running { return .none }
        return startPending(safariFrontmost: safariFrontmost, screenLocked: screenLocked)
    }

    private mutating func startPending(safariFrontmost: Bool, screenLocked: Bool) -> AgentAction {
        guard !running, let trigger = pending else { return .none }
        if screenLocked { return .none }
        if !safariFrontmost { return .waitForActivation }
        pending = nil
        running = true
        return .start(trigger)
    }
}
