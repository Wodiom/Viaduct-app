import Foundation

enum RestoreTrigger {
    /// Safari just launched, so its temporary extensions are gone (though
    /// Safari may have restored some itself).
    case safariLaunched
    /// The agent started while Safari was already open.
    case reconcile
}

/// One pass of adding the extensions in `temporary.json` back to Safari as
/// temporary extensions, through Settings → Developer.
///
/// Only what Safari doesn't have loaded is added, and afterwards each one is
/// confirmed by its ID in Safari's extension state. The saved password is
/// entered once per run, and a password Safari rejects is deleted straight
/// away so it's never sent again. The one exception is someone typing while
/// it went in: their keys land in the field too, so a rejection then says
/// nothing about the password, and it's entered one more time.
struct RestoreRun {
    /// How long the user gets to approve the unlock sheet themselves.
    static let userWait: TimeInterval = 120
    /// How long Safari gets to accept or reject the saved password.
    static let unlockWait: TimeInterval = 5
    /// Safari writes its state a moment after the picker closes, so the
    /// check after adding reads it again, this far apart and this many more
    /// times: up to a second.
    static let statePoll: TimeInterval = 0.05
    static let stateRereads = 20

    let driver: SafariDriver
    let passwords: PasswordStore
    /// Where the app keeps the staged folders; nothing outside it is loaded.
    let root: URL
    /// The list, or nil when it didn't pass `TemporaryList.loadVerified`.
    let list: () -> TemporaryList?
    let folderExists: (String) -> Bool
    let treeHash: (String) -> String?
    let now: () -> Date
    /// Safari's extension state, or nil when it can't be read (without Full
    /// Disk Access). Then the run goes by the names in Settings → Extensions.
    let safariState: () -> SafariExtensionState?
    /// The records the agent added during this Safari session, empty when
    /// Safari has just launched. Nil when the agent has no record of the
    /// session, having started while Safari was already open.
    let sessionAdded: Set<UUID>?
    /// Records added 24 hours ago, which Safari may have dropped since.
    /// Its state may not show that, so these are looked up in Settings →
    /// Extensions.
    let expiring: Set<UUID>
    let pause: (TimeInterval) async -> Void
    /// Gets how long each step took, `step=add 412 ms`, and the whole run,
    /// `total=2301 ms`.
    let log: (String) -> Void

    /// What the run has done so far, kept across a failure so the run knows
    /// what to clean up and report.
    private struct Progress {
        var openedSettings = false
        var passwordSent = false
        var passwordRejected = false
        var missing: [UUID] = []
        var added: [UUID] = []
    }

    private enum Ending {
        case loaded
        case needsUser
        case failed(String)
        /// A step timed out or couldn't find its control.
        case failedTransient(String)
    }

    struct Outcome {
        let status: AgentStatus
        /// The run failed at a step that timed out or couldn't find its
        /// control, so trying again soon may well work.
        var transient = false
    }

    func run(_ trigger: RestoreTrigger) async -> Outcome {
        let start = DispatchTime.now()
        defer { log("total=\(Self.milliseconds(since: start)) ms") }
        var progress = Progress()
        // A list the app didn't sign could name any folder on the Mac. Safari
        // isn't touched, and the password isn't read.
        guard let entries = list()?.extensions else {
            return Outcome(status: status(.failed, error: "list", progress))
        }
        // Every extension was uninstalled in Safari: nothing to add, so
        // Safari is left alone.
        if entries.isEmpty { return Outcome(status: status(.loaded, error: nil, progress)) }
        let ending: Ending
        do {
            ending = try await restore(entries, &progress)
        } catch DriverError.safariQuit {
            // Nothing is left to clean up, and the next launch runs again.
            return Outcome(status: status(.failed, error: "safariQuit", progress))
        } catch DriverError.notReady {
            // Safari was fine; the user just never left it free for a click.
            // The agent tries again when Safari next comes forward.
            ending = .failed("busy")
        } catch DriverError.controlNotFound(let step), DriverError.timeout(let step) {
            ending = .failedTransient(step)
        } catch {
            ending = .failed(String(describing: error))
        }

        if progress.openedSettings {
            // Everything that matters is done or already failed; a Settings
            // window left open doesn't change the outcome.
            try? await timed("close") { try await driver.closeSettings() }
        }

        switch ending {
        case .loaded:
            // A rejected password means the app has to ask for the new one,
            // even when the user approved the sheet and every folder loaded.
            return Outcome(status: status(progress.passwordRejected ? .needsUser : .loaded, error: nil, progress))
        case .needsUser:
            return Outcome(status: status(.needsUser, error: nil, progress))
        case .failed(let step):
            return Outcome(status: status(.failed, error: step, progress))
        case .failedTransient(let step):
            return Outcome(status: status(.failed, error: step, progress), transient: true)
        }
    }

    private func restore(_ entries: [TemporaryEntry], _ progress: inout Progress) async throws -> Ending {
        guard await timed("waitForSafari", { await driver.waitForUsableSafari() }) else { throw DriverError.safariQuit }

        var present: [TemporaryEntry] = []
        for entry in entries {
            // Only the folder the app stages for this id, wherever the list
            // says it is.
            if entry.path == NoXcodePaths.staged(for: entry.id, in: root).path, folderExists(entry.path) {
                present.append(entry)
            } else {
                progress.missing.append(entry.id)
            }
        }

        let wasOpen = try await timed("open") { try await driver.openDeveloperSettings() }
        progress.openedSettings = !wasOpen
        // A sheet from an earlier run blocks the switch to Extensions, and
        // every press on Settings with it. The Add press below brings up a
        // fresh one if it's still needed.
        try await timed("dismissLeftoverSheet") { try await driver.dismissLeftoverUnlockSheet() }

        let before = try await alreadyLoaded(present)
        var toAdd: [TemporaryEntry] = []
        // Hashed as late as possible: a folder whose files changed since the
        // app listed it stays out.
        for entry in present where !before.contains(entry.id) {
            if let expected = entry.treeHash, treeHash(entry.path) == expected {
                toAdd.append(entry)
            } else {
                progress.missing.append(entry.id)
            }
        }
        if toAdd.isEmpty { return .loaded }

        // Each Add opens one folder picker. When the picker can't take several
        // folders at once, every extension needs its own Add.
        var batches = driver.acceptsMultipleFolders ? [toAdd.map(\.path)] : toAdd.map { [$0.path] }
        // The ones Safari took. When the run stops partway, these are still
        // loaded, and the next run mustn't add them again.
        var chosen: [TemporaryEntry] = []
        do {
            while !batches.isEmpty {
                let paths = batches.removeFirst()
                let sheet = try await timed("add") { try await driver.pressAddTemporaryExtension() }
                guard try await unlock(sheet, &progress) else {
                    progress.added = (try? await confirmAdded(chosen)) ?? []
                    return .needsUser
                }
                do {
                    try await timed("choose") { try await driver.chooseFolders(paths) }
                    chosen += toAdd.filter { paths.contains($0.path) }
                } catch DriverError.controlNotFound("multiSelect") where paths.count > 1 {
                    // The picker was closed without choosing anything. One folder
                    // at a time still works, for this batch and the rest of the run.
                    batches = (paths + batches.joined()).map { [$0] }
                }
            }
        } catch {
            progress.added = (try? await confirmAdded(chosen)) ?? []
            throw error
        }

        progress.added = try await confirmAdded(toAdd)
        guard progress.added.count == toAdd.count else { return .failed("verify") }
        return .loaded
    }

    /// The records Safari has loaded this session. Its state can't tell that
    /// alone, since entries outlive a quit, so it only vouches for the ones
    /// the agent added this session. Without that record, or without the
    /// state, Settings → Extensions is read by name, as it is for the
    /// expiring ones.
    private func alreadyLoaded(_ entries: [TemporaryEntry]) async throws -> Set<UUID> {
        var loaded: Set<UUID> = []
        var byName = entries.filter { expiring.contains($0.id) }
        if let sessionAdded {
            // Nothing added this session means nothing else to look for,
            // which is every fresh launch.
            if !sessionAdded.isEmpty {
                if let state = safariState() {
                    loaded = Set(entries.filter { sessionAdded.contains($0.id) && state.isInstalled(Self.folder($0)) }
                        .map(\.id))
                } else {
                    byName = entries
                }
            }
        } else {
            byName = entries
        }
        if byName.isEmpty { return loaded }
        let names = Set(try await timed("names") { try await driver.temporaryExtensionNames() })
        return loaded.union(byName.filter { names.contains($0.name) }.map(\.id))
    }

    /// Which of the records just added Safari now has, in the order given.
    /// Falls back to the names in Settings → Extensions when the state can't
    /// be read.
    private func confirmAdded(_ entries: [TemporaryEntry]) async throws -> [UUID] {
        if entries.isEmpty { return [] }
        var rereads = Self.stateRereads
        while let state = safariState() {
            let installed = entries.filter { state.isInstalled(Self.folder($0)) }
            if installed.count == entries.count || rereads == 0 { return installed.map(\.id) }
            rereads -= 1
            await pause(Self.statePoll)
        }
        let names = Set(try await timed("names") { try await driver.temporaryExtensionNames() })
        return entries.filter { names.contains($0.name) }.map(\.id)
    }

    private static func folder(_ entry: TemporaryEntry) -> URL {
        URL(fileURLWithPath: entry.path, isDirectory: true)
    }

    /// Gets past whatever pressing Add showed. True once the folder picker is
    /// open, false if the sheet is still waiting on the user.
    private func unlock(_ sheet: UnlockSheet, _ progress: inout Progress) async throws -> Bool {
        switch sheet {
        case .alreadyUnlocked:
            return true
        case .confirmOnly:
            return try await waitForUser()
        case .touchID, .password:
            guard !progress.passwordSent, let password = passwords.read() else {
                return try await waitForUser()
            }
            progress.passwordSent = true
            if sheet == .touchID {
                try await timed("choosePasswordEntry") { try await driver.choosePasswordEntry() }
            }
            var triedAgain = false
            while true {
                try await timed("fill") { try await driver.fillPassword(password) }
                guard try await timed("submit", { try await driver.submitPassword(password) }) else {
                    // The Return couldn't be sent safely; the password is in the
                    // field, so the user only has to confirm.
                    return try await waitForUser()
                }
                let outcome = try await timed("unlockOutcome") {
                    try await driver.unlockOutcome(waitingUpTo: Self.unlockWait)
                }
                switch outcome {
                case .unlocked:
                    return true
                case .cancelled:
                    // The user said no to this run; the password wasn't the
                    // problem, so it stays.
                    return false
                case .rejected, .stillOpen, .spoiled:
                    if outcome == .spoiled || driver.strayKeysSinceFill {
                        // Someone typed while the password went in, so it went
                        // in spoiled, or typed over Safari's answer to it.
                        // Filling again replaces the field, once.
                        // Spoiled twice, the sheet is the user's, and the
                        // password, which Safari never judged, stays.
                        log("strayKeys outcome=\(outcome) retried=\(triedAgain)")
                        if triedAgain { return try await waitForUser() }
                        triedAgain = true
                        continue
                    }
                    if outcome == .rejected {
                        passwords.delete()
                        progress.passwordRejected = true
                    }
                    return try await waitForUser()
                }
            }
        }
    }

    /// False once the user cancels the sheet, or leaves it up too long.
    private func waitForUser() async throws -> Bool {
        try await timed("waitForUser") { try await driver.unlockOutcome(waitingUpTo: Self.userWait) } == .unlocked
    }

    /// Runs one driver step and logs how long it took, whether it worked or not.
    private func timed<T>(_ step: String, _ body: () async throws -> T) async rethrows -> T {
        let start = DispatchTime.now()
        defer { log("step=\(step) \(Self.milliseconds(since: start)) ms") }
        return try await body()
    }

    private static func milliseconds(since start: DispatchTime) -> UInt64 {
        (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private func status(_ result: AgentStatus.Result, error: String?, _ progress: Progress) -> AgentStatus {
        AgentStatus(lastRun: now(), result: result, error: error, missing: progress.missing,
                    added: progress.added)
    }
}
