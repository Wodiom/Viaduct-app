import Foundation

/// Decides what became of a submitted password from repeated looks at the
/// unlock sheet.
///
/// Safari empties or selects the field for a moment even when the password
/// was right, before it takes the sheet down, so one sighting of that look
/// proves nothing. Only a look that holds for `settle` seconds, with the sheet
/// up the whole time, counts as a rejection.
struct UnlockWatch {
    /// Longer than the flicker Safari shows on a correct password, short
    /// enough that a wrong one is still reported within the unlock wait.
    static let settle: TimeInterval = 1.5

    enum Sight {
        /// The folder picker is up, or unsigned extensions are now allowed.
        case unlocked
        /// The sheet is up and its field is empty or fully selected.
        case rejectedLook
        /// Anything else: the field still holds the password, or the sheet
        /// is between states.
        case undecided
    }

    private var rejectedLookSince: Date?

    /// True while a rejected look is being timed. The caller keeps watching
    /// past its own deadline until this settles one way or the other.
    var judging: Bool { rejectedLookSince != nil }

    mutating func observe(_ sight: Sight, at time: Date) -> UnlockOutcome? {
        switch sight {
        case .unlocked:
            rejectedLookSince = nil
            return .unlocked
        case .undecided:
            rejectedLookSince = nil
            return nil
        case .rejectedLook:
            guard let since = rejectedLookSince else {
                rejectedLookSince = time
                return nil
            }
            return time.timeIntervalSince(since) >= Self.settle ? .rejected : nil
        }
    }
}
