import Foundation
import Combine
import SystemConfiguration

/// How a conversion counts against the free plan.
enum ConversionCharge: Equatable {
    /// Spends a free conversion and gets the free plan's removal date.
    case normal
    /// Rebuilds with Xcode an extension installed without it: no gate,
    /// nothing spent, and its removal date stays as it was.
    case rebuild(freeRemovesAt: Date?)
}

/// The license keys on this Mac and what they unlock.
///
/// Each key unlocks one tier. A Polar key's tier comes from the benefit it
/// was sold under; a key bought on Gumroad before Polar is a Pro key. A Pro
/// key makes Viaduct unlimited. A Lavaduct key is the other app's: one that
/// 1.5 activated stays on this Mac, unchecked and unlocking nothing here, and
/// a new one is turned away. Without a Pro key, the free plan applies: the
/// quota below, and removal after a week.
///
/// Every launch checks each Viaduct key with its store. A key the store turns
/// down is dropped. A key that can't be checked keeps working for 14 days from its
/// last good check, so a flaky network never locks a paying user out.
@MainActor
final class LicenseManager: ObservableObject {
    static let shared = LicenseManager()

    @Published private(set) var keys: [StoredKey]
    /// Whether a key makes Viaduct unlimited. Set from the saved keys at
    /// launch, so a paying user's menu and badges are right before the check
    /// answers; the check can only take keys away.
    @Published private(set) var isUnlimited: Bool
    /// Whether the launch check has an answer yet.
    @Published private(set) var hasLaunchAnswer = false
    @Published private(set) var isAddingKey = false
    /// What the launch check wants the user to know: a key it dropped, or one
    /// it couldn't check for too long.
    @Published private(set) var problem: String?

    /// The problem shown after an offline Remove: the key is gone from this
    /// Mac, but its Polar activation is still taken.
    static let activationNotFreed =
        "Viaduct couldn't reach Polar to free this Mac's activation. You can free it from Manage Activations."

    private let store: LicenseStore
    private let polar: PolarLicensing
    private let gumroad: GumroadLicensing
    private let benefitTiers: [String: LicenseTier]
    private let defaults: UserDefaults
    private let now: () -> Date
    private let macName: () -> String
    /// Keys on their way in, so pasting one twice can't use up a second
    /// activation.
    private var keysBeingAdded: Set<String> = []

    init(store: LicenseStore = .live, polar: PolarLicensing = PolarClient.live,
         gumroad: GumroadLicensing = GumroadClient(),
         benefitTiers: [String: LicenseTier] = PolarConfig.benefitTiers,
         defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         macName: @escaping () -> String = LicenseManager.computerName) {
        self.store = store
        self.polar = polar
        self.gumroad = gumroad
        self.benefitTiers = benefitTiers
        self.defaults = defaults
        self.now = now
        self.macName = macName
        let keys = store.load()
        self.keys = keys
        isUnlimited = Self.unlocked(by: keys, at: now())
    }

    /// Whether a key still within its grace unlocks Viaduct.
    nonisolated static func unlocked(by keys: [StoredKey], at date: Date) -> Bool {
        keys.contains { $0.tier.unlocksViaduct && $0.isUsable(at: date) }
    }

    // MARK: - Free plan

    /// Free conversions per Mac.
    let freeQuota = 2

    /// Monotonic count of conversions spent on the free plan. Soft
    /// (UserDefaults) — a prefs wipe resets it, but that only buys 2 more free
    /// conversions before the wall returns. Move it to a server only if
    /// free-plan abuse proves material.
    private(set) var freeConversionsUsed: Int {
        get { defaults.integer(forKey: "freeConversionsUsed") }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: "freeConversionsUsed")
        }
    }

    /// Free conversions left before the paywall (0 once exhausted).
    var freeConversionsRemaining: Int { max(0, freeQuota - freeConversionsUsed) }

    /// The gate a conversion checks: unlimited always passes, the free plan
    /// until its quota is spent.
    var canConvert: Bool {
        isUnlimited || freeConversionsRemaining > 0
    }

    /// Spend one free conversion. Does nothing once Viaduct is unlimited.
    func recordFreeConversion() {
        guard !isUnlimited else { return }
        freeConversionsUsed += 1
    }

    /// The gate for a conversion of this kind. A rebuild with Xcode of an
    /// extension already installed without it was paid for the first time.
    func allows(_ charge: ConversionCharge) -> Bool {
        switch charge {
        case .normal:  return canConvert
        case .rebuild: return true
        }
    }

    /// Counts a finished conversion against the free plan, and returns the
    /// free-plan removal date its record gets.
    func charge(_ charge: ConversionCharge, now: Date = Date()) -> Date? {
        switch charge {
        case .normal:
            let removesAt = FreePlan.removalDate(unlimited: isUnlimited, now: now)
            recordFreeConversion()
            return removesAt
        case .rebuild(let removesAt):
            // A free-plan extension stays one, on its first date.
            return removesAt
        }
    }

    // MARK: - Launch check

    /// Starts the launch check.
    func bootstrap() {
        Task { await validateStoredKeys() }
    }

    /// Checks every key that unlocks Viaduct with its store, all at once, so
    /// the launch waits for the slowest answer rather than the sum. Lavaduct
    /// keys are left as they are: they unlock nothing here, so a store
    /// turning one down is Lavaduct's news, not Viaduct's.
    func validateStoredKeys() async {
        problem = nil
        let checked = keys.filter(\.tier.unlocksViaduct)
        guard !checked.isEmpty else {
            hasLaunchAnswer = true
            return
        }
        let polar = self.polar, gumroad = self.gumroad, benefitTiers = self.benefitTiers
        let answers = await withTaskGroup(of: (String, Answer).self) { group -> [String: Answer] in
            for key in checked {
                group.addTask { (key.key, await Self.check(key, polar: polar, gumroad: gumroad, benefitTiers: benefitTiers)) }
            }
            var answers: [String: Answer] = [:]
            for await (key, answer) in group { answers[key] = answer }
            return answers
        }

        // By key string, so a key added or removed while the checks ran is
        // left alone. In list order, so the problem shown is the first
        // failing key's, whichever answer arrived first.
        let date = now()
        for key in checked {
            guard let answer = answers[key.key], let i = keys.firstIndex(where: { $0.key == key.key }) else { continue }
            switch answer {
            case .good(let tier):
                keys[i].tier = tier
                keys[i].lastValidated = date
            case .refused(let reason):
                let message = "Your \(keys[i].tier.displayName) license key no longer works on this Mac."
                keys.remove(at: i)
                problem = problem ?? reason.map { "\(message) \($0)" } ?? message
            case .unanswered:
                if !keys[i].isUsable(at: date) { problem = problem ?? Self.uncheckedTooLong }
            }
        }
        store.save(keys)
        isUnlimited = Self.unlocked(by: keys, at: date)
        hasLaunchAnswer = true
    }

    private static let uncheckedTooLong =
        "Couldn't check your license key for 14 days. Viaduct checks again the next time it opens with an internet connection."

    /// The problem left once the keys change outside the launch check: a
    /// Viaduct key past its grace, if one is still here.
    private func remainingProblem(at date: Date) -> String? {
        keys.contains { $0.tier.unlocksViaduct && !$0.isUsable(at: date) } ? Self.uncheckedTooLong : nil
    }

    /// What a store said about one key.
    private enum Answer {
        case good(LicenseTier)
        /// It turned the key down, in its own words when it gave some.
        case refused(String?)
        /// Nothing that settles it, so the key stays as it was.
        case unanswered
    }

    /// Asks the key's store about it. A Polar benefit that isn't in
    /// `benefitTiers` counts as no answer: drift in the settings mustn't cost
    /// a paying user their key.
    private nonisolated static func check(_ key: StoredKey, polar: PolarLicensing, gumroad: GumroadLicensing,
                                          benefitTiers: [String: LicenseTier]) async -> Answer {
        do {
            switch key.provider {
            case .polar:
                let benefitId = try await polar.validate(key: key.key, activationId: key.activationId)
                return benefitTiers[benefitId].map(Answer.good) ?? .unanswered
            case .gumroad:
                try await gumroad.verify(key: key.key)
                return .good(.pro)
            }
        } catch LicenseError.rejected(let message) {
            return .refused(message)
        } catch LicenseError.unknownKey {
            return .refused(nil)
        } catch {
            return .unanswered
        }
    }

    // MARK: - Adding and removing keys

    /// Adds a key the user typed or pasted. Polar activates it for this Mac.
    /// A key Polar has never heard of can still be a Pro key from Gumroad.
    /// A Lavaduct key gives its activation straight back and is turned away.
    /// A key already here that's past its grace is checked again instead,
    /// which needs no activation. Throws a `LicenseError`.
    func addKey(_ typed: String) async throws {
        let key = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw LicenseError.unknownKey }
        let stored = keys.first { $0.key == key }
        // One 1.5 activated: it stays, but it still isn't Viaduct's.
        if stored?.tier == .lavaduct { throw LicenseError.forLavaduct }
        if let stored, stored.isUsable(at: now()) { throw LicenseError.alreadyAdded }
        guard !keysBeingAdded.contains(key) else { throw LicenseError.alreadyAdded }
        keysBeingAdded.insert(key)
        isAddingKey = true
        defer {
            keysBeingAdded.remove(key)
            isAddingKey = !keysBeingAdded.isEmpty
        }
        if let stored { return try await checkAgain(stored) }

        let added: StoredKey
        do {
            let activation = try await polar.activate(key: key, label: macName())
            guard let tier = benefitTiers[activation.benefitId] else {
                // A key for another product on the same Polar account.
                try? await polar.deactivate(key: key, activationId: activation.activationId)
                throw LicenseError.notForViaduct
            }
            guard tier.unlocksViaduct else {
                // Lavaduct's. Its activation goes back so it's free for there.
                try? await polar.deactivate(key: key, activationId: activation.activationId)
                throw LicenseError.forLavaduct
            }
            added = StoredKey(provider: .polar, key: key, activationId: activation.activationId, tier: tier,
                              lastValidated: now())
        } catch LicenseError.unknownKey {
            do {
                try await gumroad.verify(key: key)
            } catch LicenseError.rejected {
                throw LicenseError.unknownKey
            }
            added = StoredKey(provider: .gumroad, key: key, activationId: nil, tier: .pro, lastValidated: now())
        }
        keys.append(added)
        store.save(keys)
        isUnlimited = Self.unlocked(by: keys, at: now())
        problem = nil
    }

    /// Checks a stored key past its grace with its store and keeps what it
    /// says, like the launch check does. Throws when the key isn't back.
    private func checkAgain(_ stored: StoredKey) async throws {
        let answer = await Self.check(stored, polar: polar, gumroad: gumroad, benefitTiers: benefitTiers)
        // Removed in Settings while the check ran.
        guard let i = keys.firstIndex(where: { $0.key == stored.key }) else { return }
        let date = now()
        switch answer {
        case .good(let tier):
            keys[i].tier = tier
            keys[i].lastValidated = date
        case .refused:
            keys.remove(at: i)
        case .unanswered:
            throw LicenseError.unreachable
        }
        store.save(keys)
        isUnlimited = Self.unlocked(by: keys, at: date)
        problem = remainingProblem(at: date)
        if case .refused(let reason) = answer {
            throw reason.map(LicenseError.rejected) ?? .unknownKey
        }
    }

    /// Forgets a key on this Mac. A Polar key gives its activation back
    /// first, so it can go on another Mac, and goes anyway when Polar can't
    /// be reached; `problem` then says the activation is still taken.
    /// Gumroad has nothing to give back.
    func removeKey(_ key: StoredKey) async {
        var freed = true
        if key.provider == .polar, let activationId = key.activationId {
            do {
                try await polar.deactivate(key: key.key, activationId: activationId)
            } catch LicenseError.unreachable {
                freed = false
            } catch {
                // Polar answered, so there's no activation left to free.
            }
        }
        keys.removeAll { $0.key == key.key }
        store.save(keys)
        let date = now()
        isUnlimited = Self.unlocked(by: keys, at: date)
        problem = freed ? remainingProblem(at: date) : Self.activationNotFreed
    }

    // MARK: - Checkout

    /// Where a Buy link was clicked, reported with the purchase.
    enum CheckoutSource: String {
        case paywall, settings
    }

    /// The Pro checkout on Polar, or nil when this build has none. The utm_*
    /// items are anonymous usage counts; Polar attaches them to the checkout's
    /// metadata, which carries over to the order. Keep this list in sync with
    /// the privacy page.
    func checkoutURL(source: CheckoutSource, extensionCount: Int) -> URL? {
        guard let link = PolarConfig.checkoutURL,
              var components = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return nil }
        let installed = try? LicenseStore.supportDir.resourceValues(forKeys: [.creationDateKey]).creationDate
        let days = installed.flatMap { Calendar.current.dateComponents([.day], from: $0, to: now()).day } ?? 0
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let os = ProcessInfo.processInfo.operatingSystemVersion
        components.queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "utm_source", value: "app"),
            URLQueryItem(name: "utm_medium", value: source.rawValue),
            URLQueryItem(name: "utm_content",
                         value: "conversions-\(freeConversionsUsed)_installed-\(extensionCount)_days-\(max(0, days))"),
            URLQueryItem(name: "utm_term", value: "app-\(version)_macos-\(os.majorVersion).\(os.minorVersion)"),
        ]
        return components.url
    }

    // MARK: - This Mac

    /// The Mac's name from Sharing settings, the label its Polar activation
    /// goes by. Not `Host.current().localizedName`, which can block on the
    /// network.
    nonisolated static func computerName() -> String {
        guard let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty else { return "Mac" }
        return name
    }
}

#if DEBUG
extension LicenseManager {
    /// Where the debug UI tour starts: a Mac on the free plan with the launch
    /// check answered. Only in memory, so the real keys stay on disk unread by
    /// any store and never show up in a screenshot.
    func useFreePlanForUITour() {
        keys = []
        isUnlimited = false
        problem = nil
        hasLaunchAnswer = true
    }

    /// Unlimited, for the tour's unlocked License tab. In memory only.
    func useEverythingUnlockedForUITour() {
        isUnlimited = true
    }

    /// A Lavaduct key that 1.5 activated, on the free plan. In memory only.
    func useLavaductKeyForUITour() {
        keys = [StoredKey(provider: .polar, key: "TOUR-LAVADUCT-KEY-4F2A9C", activationId: nil, tier: .lavaduct,
                          lastValidated: now())]
        isUnlimited = false
    }
}
#endif
