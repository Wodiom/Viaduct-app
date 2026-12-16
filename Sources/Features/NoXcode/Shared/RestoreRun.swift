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
/// Either trigger reads Safari's Temporary list first and adds only what's
/// missing. The saved password is entered at most once per run, and a
/// password Safari rejects is deleted straight away so it's never sent again.
struct RestoreRun {
    /// How long the user gets to approve the unlock sheet themselves.
    static let userWait: TimeInterval = 120
    /// How long Safari gets to accept or reject the saved password.
    static let unlockWait: TimeInterval = 5

    let driver: SafariDriver
    let passwords: PasswordStore
    /// Where the app keeps the staged folders; nothing outside it is loaded.
    let root: URL
    /// The list, or nil when it didn't pass `TemporaryList.loadVerified`.
    let list: () -> TemporaryList?
    let folderExists: (String) -> Bool
    let treeHash: (String) -> String?
    let now: () -> Date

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
    }

    func run(_ trigger: RestoreTrigger) async -> AgentStatus {
        var progress = Progress()
        // A list the app didn't sign could name any folder on the Mac. Safari
        // isn't touched, and the password isn't read.
        guard let entries = list()?.extensions else {
            return status(.failed, error: "list", progress)
        }
        let ending: Ending
        do {
            ending = try await restore(entries, &progress)
        } catch DriverError.safariQuit {
            // Nothing is left to clean up, and the next launch runs again.
            return status(.failed, error: "safariQuit", progress)
        } catch DriverError.notReady {
            // Safari was fine; the user just never left it free for a click.
            // The agent tries again when Safari next comes forward.
            ending = .failed("busy")
        } catch DriverError.controlNotFound(let step), DriverError.timeout(let step) {
            ending = .failed(step)
        } catch {
            ending = .failed(String(describing: error))
        }

        if progress.openedSettings {
            // Everything that matters is done or already failed; a Settings
            // window left open doesn't change the outcome.
            try? await driver.closeSettings()
        }

        switch ending {
        case .loaded:
            // A rejected password means the app has to ask for the new one,
            // even when the user approved the sheet and every folder loaded.
            return status(progress.passwordRejected ? .needsUser : .loaded, error: nil, progress)
        case .needsUser:
            return status(.needsUser, error: nil, progress)
        case .failed(let step):
            return status(.failed, error: step, progress)
        }
    }

    private func restore(_ entries: [TemporaryEntry], _ progress: inout Progress) async throws -> Ending {
        guard await driver.waitForUsableSafari() else { throw DriverError.safariQuit }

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

        let wasOpen = try await driver.openDeveloperSettings()
        progress.openedSettings = !wasOpen
        // A sheet from an earlier run blocks the switch to Extensions. The
        // Add press below brings up a fresh one if it's still needed.
        try await driver.dismissLeftoverUnlockSheet()

        let before = Set(try await driver.temporaryExtensionNames())
        var toAdd: [TemporaryEntry] = []
        // Hashed as late as possible: a folder whose files changed since the
        // app listed it stays out.
        for entry in present where !before.contains(entry.name) {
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
        while !batches.isEmpty {
            let paths = batches.removeFirst()
            let sheet = try await driver.pressAddTemporaryExtension()
            guard try await unlock(sheet, &progress) else { return .needsUser }
            do {
                try await driver.chooseFolders(paths)
            } catch DriverError.controlNotFound("multiSelect") where paths.count > 1 {
                // The picker was closed without choosing anything. One folder
                // at a time still works, for this batch and the rest of the run.
                batches = (paths + batches.joined()).map { [$0] }
            }
        }

        let after = Set(try await driver.temporaryExtensionNames())
        progress.added = toAdd.filter { after.contains($0.name) }.map(\.id)
        guard progress.added.count == toAdd.count else { return .failed("verify") }
        return .loaded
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
                try await driver.choosePasswordEntry()
            }
            try await driver.fillPassword(password)
            guard try await driver.submitPassword() else {
                // The Return couldn't be sent safely; the password is in the
                // field, so the user only has to confirm.
                return try await waitForUser()
            }
            switch try await driver.unlockOutcome(waitingUpTo: Self.unlockWait) {
            case .unlocked:
                return true
            case .rejected:
                passwords.delete()
                progress.passwordRejected = true
                return try await waitForUser()
            case .stillOpen:
                return try await waitForUser()
            case .cancelled:
                // The user said no to this run; the password wasn't the
                // problem, so it stays.
                return false
            }
        }
    }

    /// False once the user cancels the sheet, or leaves it up too long.
    private func waitForUser() async throws -> Bool {
        try await driver.unlockOutcome(waitingUpTo: Self.userWait) == .unlocked
    }

    private func status(_ result: AgentStatus.Result, error: String?, _ progress: Progress) -> AgentStatus {
        AgentStatus(lastRun: now(), result: result, error: error, missing: progress.missing,
                    added: progress.added)
    }
}
