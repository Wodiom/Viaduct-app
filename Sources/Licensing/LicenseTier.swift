import Foundation

/// What a license key buys. The raw values are stored in licenses.json, so
/// they never change. The three tiers are the Polar products both apps sell:
/// Safari unlocks Viaduct, Firefox unlocks Lavaduct, and Mixed unlocks both.
enum LicenseTier: String, Codable, CaseIterable, Identifiable {
    case firefox, safari, mixed

    var id: Self { self }

    var displayName: String {
        switch self {
        case .firefox: return "Firefox"
        case .safari: return "Safari"
        case .mixed: return "Mixed"
        }
    }

    var priceLabel: String {
        switch self {
        case .firefox, .safari: return "$19"
        case .mixed: return "$29"
        }
    }

    /// Whether a key of this tier makes Viaduct unlimited. A Firefox key is
    /// Lavaduct's.
    var unlocksViaduct: Bool { self != .firefox }

    /// The one license Viaduct sells. Mixed also unlocks Lavaduct, which is
    /// sold with Lavaduct; here it would charge for an app this one isn't.
    static let forSale: LicenseTier = .safari

    /// Matches a Polar benefit ID to its tier. Keys from any other benefit
    /// (another product on the same organization) give nil.
    init?(benefitId: String, in benefitIds: [LicenseTier: String]) {
        guard let tier = benefitIds.first(where: { $0.value == benefitId })?.key else { return nil }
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
