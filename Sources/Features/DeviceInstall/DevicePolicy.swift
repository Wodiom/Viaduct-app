import Foundation

/// When an extension on an iPhone or iPad needs reinstalling, when to tell the
/// user about it, and how its state reads in Settings. Dates and values in,
/// decisions out, the same as `UpdatePolicy`.
///
/// DevicePolicyTests in the ViaductTests target covers these.
enum DevicePolicy {
    /// Re-sign this long before the profile runs out, so a device that's away
    /// for a day or two still gets it in time.
    static let resignWindow: TimeInterval = 48 * 3600
    /// How soon to try again after the device was locked or out of reach.
    static let retryGap: TimeInterval = 3600
    /// Any other failure is tried again at most this often, so a broken
    /// signing setup doesn't rebuild every hour.
    static let failureGap: TimeInterval = 24 * 3600
    /// A paid team's profile lasts a year; its expiry only shows when it's
    /// closer than this.
    static let paidExpiryShown: TimeInterval = 30 * 24 * 3600

    /// Failures that clear up by themselves once the device is back.
    static func isRetryable(_ kind: DeviceErrorKind?) -> Bool {
        kind == .locked || kind == .unreachable
    }

    /// True when the install should be built and installed again: the Mac
    /// has a newer version of the extension, or the profile is close to
    /// running out, or the device was away and it's time to look again.
    /// `recordVersion` is nil for an extension whose version isn't known,
    /// which never counts as a change.
    static func isDue(_ install: DeviceInstall, recordVersion: String?, now: Date) -> Bool {
        let wanted = (recordVersion.map { $0 != install.version } ?? false)
            || install.expiresAt.timeIntervalSince(now) < resignWindow
        guard let kind = install.lastErrorKind, let last = install.lastAttempt else { return wanted }
        let since = now.timeIntervalSince(last)
        if isRetryable(kind) { return since >= retryGap }
        return wanted && since >= failureGap
    }

    /// True when the user has to do something: the last attempt failed in a
    /// way only they can fix, or the device has been away and the app stops
    /// opening within a day. At most once a day per install.
    static func shouldNotify(_ install: DeviceInstall, lastNotified: Date?, now: Date) -> Bool {
        guard let kind = install.lastErrorKind else { return false }
        if let lastNotified, now.timeIntervalSince(lastNotified) < failureGap { return false }
        if isRetryable(kind) {
            // Nothing on the device yet, so nothing stops working.
            return install.pending != true && install.expiresAt.timeIntervalSince(now) < failureGap
        }
        return true
    }

    /// How long until the next background pass: hourly while something is
    /// waiting on a device or about to run out, daily otherwise.
    static func nextTickInterval(_ installs: [DeviceInstall], now: Date) -> TimeInterval {
        let soon = installs.contains {
            isRetryable($0.lastErrorKind) || $0.expiresAt.timeIntervalSince(now) < resignWindow
        }
        return soon ? retryGap : failureGap
    }

    /// The install's state, shown after the device name in Settings, for
    /// example "v4.9.125 · renews in 4 days".
    static func statusLine(_ install: DeviceInstall, now: Date) -> String {
        if install.pending == true {
            return install.lastErrorKind.map(problem) ?? "waiting to install"
        }
        var parts = ["v" + install.version]
        let left = install.expiresAt.timeIntervalSince(now)
        if left <= 0 {
            parts.append("expired")
        } else if install.lastErrorKind != nil {
            if left < resignWindow { parts.append("expires in \(duration(left))") }
        } else if install.account == .free || left < paidExpiryShown {
            let resign = left - resignWindow
            parts.append(resign > 0 ? "renews in \(duration(resign))" : "renews soon")
        }
        if let kind = install.lastErrorKind { parts.append(problem(kind)) }
        return parts.joined(separator: " · ")
    }

    private static func problem(_ kind: DeviceErrorKind) -> String {
        switch kind {
        case .locked: return "waiting for it to unlock"
        case .unreachable: return "waiting for it to connect"
        case .developerModeOff: return "Developer Mode is off"
        case .appLimit: return "app limit reached"
        case .signing: return "couldn't sign"
        case .build, .other: return "couldn't update"
        }
    }

    static func duration(_ t: TimeInterval) -> String {
        let hours = Int(t / 3600)
        switch hours {
        case 48...: return "\(hours / 24) days"
        case 24...: return "1 day"
        case 2...: return "\(hours) hours"
        case 1: return "1 hour"
        default: return "under an hour"
        }
    }
}
