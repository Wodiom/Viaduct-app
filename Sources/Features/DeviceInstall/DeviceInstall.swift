import Foundation

/// Why the last install on a device didn't go through, as the engine's
/// `--result` file names it.
enum DeviceErrorKind: String, Codable {
    case locked, unreachable, developerModeOff, appLimit, signing, build, other

    /// A newer engine may name a kind this version doesn't know; that reads as
    /// `other` rather than failing the whole record.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = DeviceErrorKind(rawValue: raw) ?? .other
    }
}

/// One extension installed on one iPhone or iPad. Kept on its
/// `ConversionRecord`, so `DeviceSync` can reinstall it when the extension
/// changes and re-sign it before the profile runs out.
struct DeviceInstall: Codable, Equatable {
    var udid: String
    var deviceName: String
    /// Manifest version on the device.
    var version: String
    var signedAt: Date
    /// When the provisioning profile the app was signed with runs out. A free
    /// team's lasts about 7 days, after which the app stops opening.
    var expiresAt: Date
    var account: SigningAccount
    var lastAttempt: Date?
    /// Why the last attempt failed; nil once an install goes through.
    var lastErrorKind: DeviceErrorKind?
    /// Waiting for its first install, queued because the device takes every
    /// extension. Nothing is on the device yet, so the version and dates
    /// above mean nothing until it goes through.
    var pending: Bool?
}
