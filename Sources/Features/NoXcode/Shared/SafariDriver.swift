import Foundation

/// What Safari showed after "Add Temporary Extension…" was pressed.
enum UnlockSheet: Equatable {
    /// The "allow unsigned extensions" sheet, offering Touch ID and an
    /// "Enter Password…" button.
    case touchID
    /// The same sheet with the password field showing straight away.
    case password
    /// Unsigned extensions are already allowed: the folder picker opened.
    case alreadyUnlocked
    /// Safari's Touch-ID-only "an app or service interfered with clicking"
    /// prompt, which only the user can approve.
    case confirmOnly
}

/// How the unlock sheet ended up.
enum UnlockOutcome: Equatable {
    /// The sheet closed and the folder picker opened.
    case unlocked
    /// The sheet is still open with the field emptied: wrong password.
    case rejected
    /// The sheet is still open and nothing was decided.
    case stillOpen
    /// The sheet is still open and the user's typing is in the field after
    /// the Return: whatever Safari made of what it got, the password may not
    /// have gone in as it was, and Safari's answer is hidden under the keys.
    case spoiled
    /// The sheet closed without unlocking: the user cancelled it.
    case cancelled
}

enum DriverError: Error, Equatable {
    /// A control the step needs wasn't found. Carries the step's name.
    case controlNotFound(String)
    /// A step didn't get its result in time. Carries the step's name.
    case timeout(String)
    /// Real input couldn't be sent safely: the user stayed in another app or
    /// kept typing until the guard gave up. Carries the step's name.
    case notReady(String)
    case safariQuit
}

/// The steps of re-adding temporary extensions, each one a thing done to
/// Safari's windows. `RestoreRun` decides the order; a driver only acts.
protocol SafariDriver: AnyObject {
    /// Whether one folder picker selection can take several extension folders.
    var acceptsMultipleFolders: Bool { get }
    /// Waits until Safari is running, has a window and is frontmost. False if
    /// Safari quit first.
    func waitForUsableSafari() async -> Bool
    /// Opens Settings on the Developer pane. True if Settings was already open.
    func openDeveloperSettings() async throws -> Bool
    /// Cancels an unlock sheet left up on Settings by an earlier run or by
    /// the user. Does nothing when there isn't one. While a sheet is up the
    /// Settings toolbar ignores every press, so the Extensions list can't be
    /// read. Throws `notReady` if dismissing it needed real input and the
    /// guard gave up.
    func dismissLeftoverUnlockSheet() async throws
    /// The names in Settings → Extensions' Temporary list.
    func temporaryExtensionNames() async throws -> [String]
    /// Clicks "Add Temporary Extension…" with a real click. Throws
    /// `timeout("add")` if the input guard gives up.
    func pressAddTemporaryExtension() async throws -> UnlockSheet
    /// Presses "Enter Password…" on the Touch ID sheet.
    func choosePasswordEntry() async throws
    /// Puts the password in the unlock sheet's field, replacing whatever is
    /// there, once the keyboard has been quiet for a moment (or has stayed
    /// busy too long to wait for).
    func fillPassword(_ password: String) async throws
    /// Sends the real Return, first putting `password` back if typing got
    /// into the field since the fill. False if the input guard gave up, or
    /// the field never held just the password.
    func submitPassword(_ password: String) async throws -> Bool
    /// Whether keys other than the driver's own went down since the last
    /// `fillPassword`. Those can land in the field next to the password and
    /// spoil it.
    var strayKeysSinceFill: Bool { get }
    func unlockOutcome(waitingUpTo seconds: TimeInterval) async throws -> UnlockOutcome
    /// Picks these folders in the open folder picker.
    func chooseFolders(_ paths: [String]) async throws
    func closeSettings() async throws
}
