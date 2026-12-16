import Foundation

/// Makes sure the unlock sheet's field holds the password and nothing else
/// right before the Return goes out.
///
/// Keys the user types while the field has focus land in it, and nothing can
/// hold them back there: a secure field turns on secure input. A secure field
/// reads back as one bullet per character, so its length is the one thing
/// that can be checked, and anything typed since the fill shows as a length
/// that isn't the password's.
struct PasswordFieldCheck {
    /// Long enough to outlast someone typing, short enough that the run
    /// doesn't stall on a field that has gone.
    static let giveUp: TimeInterval = 2
    static let poll: TimeInterval = 0.05

    let password: String
    /// The field's value, nil when it's gone.
    let read: () throws -> String?
    /// Puts the password in the field, replacing whatever it holds.
    let write: () throws -> Void
    let sleep: (TimeInterval) async -> Void
    let now: () -> Date

    /// Whether a secure field reading back `value` holds as many characters
    /// as `password`. Which count the field shows a bullet for doesn't matter
    /// to an ASCII password; for others any of them is taken.
    static func holdsPassword(_ value: String?, _ password: String) -> Bool {
        guard let value, !value.isEmpty else { return false }
        let length = value.count
        return length == password.count || length == password.utf16.count
            || length == password.unicodeScalars.count
    }

    /// Writes the password again until the field holds just that, looking
    /// once more straight after each write so the Return can follow at once.
    /// False if it still didn't after `giveUp`.
    func ensure() async throws -> Bool {
        let deadline = now().addingTimeInterval(Self.giveUp)
        while true {
            if Self.holdsPassword(try read(), password) { return true }
            if now() >= deadline { return false }
            try write()
            if Self.holdsPassword(try read(), password) { return true }
            await sleep(Self.poll)
        }
    }
}
