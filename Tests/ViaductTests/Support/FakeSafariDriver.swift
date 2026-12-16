import Foundation
@testable import Viaduct

/// A SafariDriver that plays back what each test scripts and records every
/// call, with its arguments, in order.
final class FakeSafariDriver: SafariDriver {
    enum Call: Equatable {
        case waitForUsableSafari
        case open
        case dismissLeftoverSheet
        case names
        case add
        case choosePasswordEntry
        case fill(String)
        case submit(String)
        case unlockOutcome(TimeInterval)
        case choose([String])
        case close
    }

    private(set) var calls: [Call] = []

    var acceptsMultipleFolders = true
    /// False to have the picker refuse several folders at once, the way the
    /// real driver does when the selection doesn't read back.
    var multiSelectWorks = true
    /// Folders Safari refuses on their own: choosing one throws
    /// `timeout("add")`, as the real driver does once it dismissed the alert.
    var refused: Set<String> = []
    var safariUsable = true
    var settingsAlreadyOpen = false
    /// An unlock sheet is up on Settings before the run touches it. While it
    /// is, the Temporary list can't be read.
    var leftoverSheet = false
    /// One list per `temporaryExtensionNames()` call; the last one repeats.
    var nameLists: [[String]] = [[]]
    /// One sheet per Add; the last one repeats.
    var sheets: [UnlockSheet] = [.touchID]
    /// One result per Return; the last one repeats.
    var submitResults: [Bool] = [true]
    /// One outcome per `unlockOutcome` call; the last one repeats.
    var outcomes: [UnlockOutcome] = [.unlocked]
    /// One answer per read of `strayKeysSinceFill`; the last one repeats.
    var strayKeys: [Bool] = [false]
    /// Thrown by the named call: "open", "dismissLeftoverSheet", "names",
    /// "add", "choosePasswordEntry", "fill", "submit", "unlockOutcome",
    /// "choose" or "close".
    var errors: [String: DriverError] = [:]

    var chooseCalls: [[String]] {
        calls.compactMap { if case .choose(let paths) = $0 { return paths } else { return nil } }
    }

    func count(_ call: Call) -> Int {
        calls.filter { $0 == call }.count
    }

    var fillCount: Int {
        calls.filter { if case .fill = $0 { return true } else { return false } }.count
    }

    private func next<T>(_ queue: inout [T]) -> T {
        queue.count > 1 ? queue.removeFirst() : queue[0]
    }

    private func record(_ call: Call, _ name: String) throws {
        calls.append(call)
        if let error = errors[name] { throw error }
    }

    func waitForUsableSafari() async -> Bool {
        calls.append(.waitForUsableSafari)
        return safariUsable
    }

    func openDeveloperSettings() async throws -> Bool {
        try record(.open, "open")
        return settingsAlreadyOpen
    }

    func dismissLeftoverUnlockSheet() async throws {
        try record(.dismissLeftoverSheet, "dismissLeftoverSheet")
        leftoverSheet = false
    }

    func temporaryExtensionNames() async throws -> [String] {
        try record(.names, "names")
        if leftoverSheet { throw DriverError.timeout("temporaryExtensionNames") }
        return next(&nameLists)
    }

    func pressAddTemporaryExtension() async throws -> UnlockSheet {
        try record(.add, "add")
        return next(&sheets)
    }

    func choosePasswordEntry() async throws {
        try record(.choosePasswordEntry, "choosePasswordEntry")
    }

    func fillPassword(_ password: String) async throws {
        try record(.fill(password), "fill")
    }

    func submitPassword(_ password: String) async throws -> Bool {
        try record(.submit(password), "submit")
        return next(&submitResults)
    }

    var strayKeysSinceFill: Bool {
        next(&strayKeys)
    }

    func unlockOutcome(waitingUpTo seconds: TimeInterval) async throws -> UnlockOutcome {
        try record(.unlockOutcome(seconds), "unlockOutcome")
        return next(&outcomes)
    }

    func chooseFolders(_ paths: [String]) async throws {
        try record(.choose(paths), "choose")
        if paths.count > 1, !multiSelectWorks { throw DriverError.controlNotFound("multiSelect") }
        if paths.count == 1, refused.contains(paths[0]) { throw DriverError.timeout("add") }
    }

    func closeSettings() async throws {
        try record(.close, "close")
    }
}
