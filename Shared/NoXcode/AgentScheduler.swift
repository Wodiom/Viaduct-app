import Foundation

/// What ViaductAgent hears about: its own start, Safari coming and going,
/// changes to `temporary.json`, a retry from the app, the screen unlocking,
/// and extensions it added reaching the age Safari drops them at.
enum AgentEvent {
    case started(safariRunning: Bool)
    case safariLaunched
    case safariActivated
    case safariTerminated
    case listChanged(added: Bool)
    case retryRequested
    case screenUnlocked
    case expiryDue
    case runFinished
    /// The run ended "busy": Safari never stayed free for its click.
    case runBusy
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

    /// Safari drops temporary extensions after 24 hours; the extra two minutes
    /// make sure it already has by the time the agent looks.
    static let expiryCheckDelay: TimeInterval = 24 * 60 * 60 + 120

    /// When to check again for extensions Safari has dropped, given when the
    /// agent added each one. Nil when it added none this Safari session.
    static func nextExpiryCheck(addedAt: [UUID: Date]) -> Date? {
        addedAt.values.min().map { $0.addingTimeInterval(expiryCheckDelay) }
    }

    /// The extensions that came due for the expiry check and that the run
    /// after it found still in Safari: it neither added them back nor skipped
    /// them. They need tracking again, or a Safari that drops one a little
    /// later than the check would never get it put back. Only a run that
    /// loaded everything has read Safari's list.
    static func stillLoaded(due: Set<UUID>, after status: AgentStatus) -> Set<UUID> {
        guard status.result == .loaded else { return [] }
        return due.subtracting(status.added).subtracting(status.missing)
    }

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
        case .listChanged(added: true), .retryRequested, .expiryDue:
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
        case .runBusy:
            running = false
            guard safariRunning else { return .none }
            // Safari can still be in front when the run gives up (the user
            // kept typing), and starting again now would only sit out the
            // same wait. The next time Safari comes forward, it runs.
            if pending != .safariLaunched { pending = .reconcile }
            return .waitForActivation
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
