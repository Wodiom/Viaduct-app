import Foundation

/// What the agent hears about: its own start, Safari coming and going,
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
    /// The run failed at a step that timed out or couldn't find its control,
    /// which a second try often gets past.
    case runFailedTransient
    /// The delay asked for by `retryAfter` is up.
    case retryDue
}

enum AgentAction: Equatable {
    case none
    case start(RestoreTrigger)
    /// A run is due but Safari is in the background. The agent clicks and
    /// types into Safari, so it waits until the user brings Safari forward.
    case waitForActivation
    /// The run that just failed gets another go: send `retryDue` after this
    /// many seconds.
    case retryAfter(TimeInterval)
}

/// Decides when a restore run starts. One run at a time; anything that asks
/// for a run meanwhile is remembered and started once the current run ends.
/// A run needs Safari frontmost and the screen unlocked, so a run that's due
/// while either isn't true waits for `safariActivated` or `screenUnlocked`.
///
/// A run that fails at a step that timed out or couldn't find its control is
/// tried once more, `retryDelay` later, if Safari is still in front. The
/// retry holds the place of a running run until then, so whatever asks for a
/// run meanwhile joins it. A retry that fails too is final.
struct AgentScheduler {
    private(set) var running = false
    private(set) var pending: RestoreTrigger?
    private(set) var safariRunning = false
    /// The retry is waiting out its delay.
    private var retryWaiting = false
    /// The run waiting, due or going is the retry, so its failure is final.
    private var retrying = false

    static let retryDelay: TimeInterval = 2

    /// Safari drops temporary extensions after 24 hours; the extra two minutes
    /// make sure it already has by the time the agent looks.
    static let expiryCheckDelay: TimeInterval = 24 * 60 * 60 + 120

    /// When to check again for extensions Safari has dropped, given when the
    /// agent added each one. Nil when it added none this Safari session.
    static func nextExpiryCheck(addedAt: [UUID: Date]) -> Date? {
        addedAt.values.min().map { $0.addingTimeInterval(expiryCheckDelay) }
    }

    /// Of the listed extensions, the ones the run found already in Safari: it
    /// neither added them nor skipped them. Only a run that loaded everything
    /// has looked at all of them.
    static func alreadyLoaded(_ listed: Set<UUID>, after status: AgentStatus) -> Set<UUID> {
        guard status.result == .loaded else { return [] }
        return listed.subtracting(status.added).subtracting(status.missing)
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
            retrying = false
            if retryWaiting {
                retryWaiting = false
                running = false
            }
            return .none
        case .runFinished:
            running = false
            retrying = false
            return startPending(safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .runFailedTransient:
            running = false
            if !retrying, safariRunning, safariFrontmost, !screenLocked {
                running = true
                retryWaiting = true
                retrying = true
                return .retryAfter(Self.retryDelay)
            }
            retrying = false
            return startPending(safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .retryDue:
            guard retryWaiting else { return .none }
            retryWaiting = false
            running = false
            // The failed run may have added some before it stopped, and a
            // launch run would add those again; a reconcile looks first.
            if pending != .safariLaunched { pending = .reconcile }
            return startPending(safariFrontmost: safariFrontmost, screenLocked: screenLocked)
        case .runBusy:
            running = false
            retrying = false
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
