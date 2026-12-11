import Foundation

/// What a license key unlocks. Viaduct sells one license, Pro. A Lavaduct
/// key is the other app's: 1.5 converted for Firefox too, so one it activated
/// can still be on this Mac. The raw values are stored in licenses.json under
/// the names 1.5 gave them, so they never change.
enum LicenseTier: String, Codable {
    case pro = "safari"
    case lavaduct = "firefox"

    var displayName: String {
        switch self {
        case .pro: return "Pro"
        case .lavaduct: return "Lavaduct"
        }
    }

    /// Whether a key of this tier makes Viaduct unlimited.
    var unlocksViaduct: Bool { self == .pro }

    /// Keys that unlocked both apps (the no-longer-sold bundle and the old
    /// Gumroad keys) were stored as "mixed". Here they're Pro keys.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let tier = raw == "mixed" ? .pro : LicenseTier(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown license tier \(raw)")
        }
        self = tier
    }
}

/// One key in licenses.json, with the tier it unlocks and when it last
/// checked out with its store.
struct StoredKey: Codable, Equatable, Identifiable {
    enum Provider: String, Codable { case polar, gumroad }

    var provider: Provider
    var key: String
    /// Polar's activation for this Mac. Gumroad keys don't have one.
    var activationId: String?
    var tier: LicenseTier
    var lastValidated: Date

    var id: String { key }

    /// How long a key keeps working without reaching its store.
    static let offlineGrace: TimeInterval = 14 * 86_400

    func isUsable(at now: Date) -> Bool {
        now.timeIntervalSince(lastValidated) < Self.offlineGrace
    }

    /// Enough of the key to tell it apart in Settings.
    var maskedKey: String {
        "••••" + key.suffix(6)
    }
}
