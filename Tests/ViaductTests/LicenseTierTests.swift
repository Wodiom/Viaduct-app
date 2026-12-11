@testable import Viaduct
import XCTest

final class LicenseTierTests: XCTestCase {
    func testKeysUnlockViaductOnlyThroughAProKey() {
        let now = LicenseFixtures.now
        func key(_ tier: LicenseTier, checkedDaysAgo days: Double = 0) -> StoredKey {
            StoredKey(provider: .polar, key: "\(tier)", activationId: "a", tier: tier,
                      lastValidated: now.addingTimeInterval(-days * 86_400))
        }
        XCTAssertFalse(LicenseManager.unlocked(by: [], at: now))
        XCTAssertFalse(LicenseManager.unlocked(by: [key(.lavaduct)], at: now))
        XCTAssertTrue(LicenseManager.unlocked(by: [key(.lavaduct), key(.pro)], at: now))
        XCTAssertFalse(LicenseManager.unlocked(by: [key(.pro, checkedDaysAgo: 15)], at: now))
    }

    /// Keys from the bundle that covered both apps, no longer sold, still
    /// count as Pro.
    func testBenefitIdsFromInfoPlistPickTheTier() {
        let plist = ["PolarBenefitSafari": "b-pro", "PolarBenefitMixed": "b-both", "PolarBenefitFirefox": "b-lava"]
        let tiers = PolarConfig.benefitTiers(reading: { plist[$0] })
        XCTAssertEqual(tiers, ["b-pro": .pro, "b-both": .pro, "b-lava": .lavaduct])
        XCTAssertNil(tiers["another-apps-benefit"])
    }

    /// licenses.json keeps the names earlier versions wrote, and keys they
    /// saved for both apps load as Pro.
    func testStoredTierNamesLoad() throws {
        let json = #"""
        [{"provider":"gumroad","key":"G","tier":"mixed","lastValidated":0},
         {"provider":"polar","key":"P","activationId":"a","tier":"safari","lastValidated":0},
         {"provider":"polar","key":"L","activationId":"b","tier":"firefox","lastValidated":0}]
        """#
        let keys = try JSONDecoder().decode([StoredKey].self, from: Data(json.utf8))
        XCTAssertEqual(keys.map(\.tier), [.pro, .pro, .lavaduct])
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(keys)) as? [[String: Any]]
        XCTAssertEqual(saved?.compactMap { $0["tier"] as? String }, ["safari", "safari", "firefox"])
    }

    func testOfflineGraceEndsAtFourteenDays() {
        let checked = Date(timeIntervalSince1970: 1_793_664_000)
        let key = StoredKey(provider: .polar, key: "K", activationId: "a", tier: .pro, lastValidated: checked)
        XCTAssertTrue(key.isUsable(at: checked.addingTimeInterval(14 * 86_400 - 60)))
        XCTAssertFalse(key.isUsable(at: checked.addingTimeInterval(14 * 86_400)))
    }
}
