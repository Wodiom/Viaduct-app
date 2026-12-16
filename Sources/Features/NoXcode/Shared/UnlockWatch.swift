import Foundation

/// Decides what became of a submitted password from repeated looks at the
/// unlock sheet.
///
/// Safari empties or selects the field for a moment even when the password
/// was right, before it takes the sheet down, so one sighting of that look
/// proves nothing. Only a look that holds for `settle` seconds, with the sheet
/// up the whole time, counts as a rejection.
///
/// The sheet also goes away for a moment when it switches between its Touch ID
/// and password looks. Only a sheet that stays gone for `cancelSettle`
/// seconds, with no picker and unsigned extensions still not allowed, counts
/// as the user cancelling it.
///
/// Someone typing while the sheet is up puts their keys in the field. When
/// Safari rejects the password the next key replaces the selection, so the
/// rejected look never holds. A field that doesn't hold the password, with
/// such keys arriving, holding for `settle` counts as a spoiled try instead;
/// a rejected look in between doesn't restart that clock.
struct UnlockWatch {
    /// Longer than the flicker Safari shows on a correct password, short
    /// enough that a wrong one is still reported within the unlock wait.
    static let settle: TimeInterval = 1.5
    /// Longer than the gap between the sheet's Touch ID and password looks.
    static let cancelSettle: TimeInterval = 1

    enum Sight {
        /// The folder picker is up, or unsigned extensions are now allowed.
        case unlocked
        /// The sheet is up and its field is empty or fully selected.
        case rejectedLook
        /// The sheet is up, keys that weren't Viaduct's went down since the
        /// fill, and the field no longer holds the password.
        case spoiledLook
        /// No sheet and no picker, and unsigned extensions still aren't
        /// allowed.
        case gone
        /// Anything else: the field still holds the password, or the sheet
        /// is between states.
        case undecided
    }

    private var rejectedLookSince: Date?
    private var spoiledLookSince: Date?
    private var goneSince: Date?

    /// True while a rejected or spoiled look or a missing sheet is being
    /// timed. The caller keeps watching past its own deadline until this
    /// settles one way or the other.
    var judging: Bool { rejectedLookSince != nil || spoiledLookSince != nil || goneSince != nil }

    mutating func observe(_ sight: Sight, at time: Date) -> UnlockOutcome? {
        if sight != .rejectedLook { rejectedLookSince = nil }
        if sight != .spoiledLook, sight != .rejectedLook { spoiledLookSince = nil }
        if sight != .gone { goneSince = nil }
        switch sight {
        case .unlocked:
            return .unlocked
        case .undecided:
            return nil
        case .rejectedLook:
            return Self.held(since: &rejectedLookSince, at: time, for: Self.settle) ? .rejected : nil
        case .spoiledLook:
            return Self.held(since: &spoiledLookSince, at: time, for: Self.settle) ? .spoiled : nil
        case .gone:
            return Self.held(since: &goneSince, at: time, for: Self.cancelSettle) ? .cancelled : nil
        }
    }

    /// Starts the clock on the first sighting; true once it has run `settle`.
    private static func held(since: inout Date?, at time: Date, for settle: TimeInterval) -> Bool {
        guard let start = since else {
            since = time
            return false
        }
        return time.timeIntervalSince(start) >= settle
    }
}
