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
    let list: () -> TemporaryList
    let folderExists: (String) -> Bool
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
        let ending: Ending
        do {
            ending = try await restore(&progress)
        } catch DriverError.safariQuit {
            // Nothing is left to clean up, and the next launch runs again.
            return status(.failed, error: "safariQuit", progress)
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

    private func restore(_ progress: inout Progress) async throws -> Ending {
        guard await driver.waitForUsableSafari() else { throw DriverError.safariQuit }

        var present: [TemporaryEntry] = []
        for entry in list().extensions {
            if folderExists(entry.path) {
                present.append(entry)
            } else {
                progress.missing.append(entry.id)
            }
        }

        let wasOpen = try await driver.openDeveloperSettings()
        progress.openedSettings = !wasOpen

        let before = Set(try await driver.temporaryExtensionNames())
        let toAdd = present.filter { !before.contains($0.name) }
        if toAdd.isEmpty { return .loaded }

        // Each Add opens one folder picker. When the picker can't take several
        // folders at once, every extension needs its own Add.
        let batches = driver.acceptsMultipleFolders ? [toAdd.map(\.path)] : toAdd.map { [$0.path] }
        for paths in batches {
            let sheet = try await driver.pressAddTemporaryExtension()
            guard try await unlock(sheet, &progress) else { return .needsUser }
            try await driver.chooseFolders(paths)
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
            }
        }
    }

    private func waitForUser() async throws -> Bool {
        try await driver.unlockOutcome(waitingUpTo: Self.userWait) == .unlocked
    }

    private func status(_ result: AgentStatus.Result, error: String?, _ progress: Progress) -> AgentStatus {
        AgentStatus(lastRun: now(), result: result, error: error, missing: progress.missing,
                    added: progress.added)
    }
}
