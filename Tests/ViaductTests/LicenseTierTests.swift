@testable import Viaduct
import XCTest

final class LicenseTierTests: XCTestCase {
    /// Safari and Mixed keys unlock Viaduct; a Firefox key is Lavaduct's.
    func testSafariAndMixedUnlockViaductAndFirefoxDoesNot() {
        XCTAssertTrue(LicenseTier.safari.unlocksViaduct)
        XCTAssertTrue(LicenseTier.mixed.unlocksViaduct)
        XCTAssertFalse(LicenseTier.firefox.unlocksViaduct)
        XCTAssertEqual(LicenseTier.forSale, .safari)
    }

    func testKeysUnlockViaductOnlyThroughATierThatDoes() {
        let now = LicenseFixtures.now
        func key(_ tier: LicenseTier, checkedDaysAgo days: Double = 0) -> StoredKey {
            StoredKey(provider: .polar, key: "\(tier)", activationId: "a", tier: tier,
                      lastValidated: now.addingTimeInterval(-days * 86_400))
        }
        XCTAssertFalse(LicenseManager.unlocked(by: [], at: now))
        XCTAssertFalse(LicenseManager.unlocked(by: [key(.firefox)], at: now))
        XCTAssertTrue(LicenseManager.unlocked(by: [key(.firefox), key(.safari)], at: now))
        XCTAssertTrue(LicenseManager.unlocked(by: [key(.mixed)], at: now))
        XCTAssertFalse(LicenseManager.unlocked(by: [key(.safari, checkedDaysAgo: 15)], at: now))
    }

    func testBenefitIdPicksTheTier() {
        let ids: [LicenseTier: String] = [.firefox: "b-ff", .safari: "b-sa", .mixed: "b-mx"]
        XCTAssertEqual(LicenseTier(benefitId: "b-sa", in: ids), .safari)
        XCTAssertEqual(LicenseTier(benefitId: "b-mx", in: ids), .mixed)
        XCTAssertEqual(LicenseTier(benefitId: "b-ff", in: ids), .firefox)
        XCTAssertNil(LicenseTier(benefitId: "another-apps-benefit", in: ids))
    }

    func testOfflineGraceEndsAtFourteenDays() {
        let checked = Date(timeIntervalSince1970: 1_793_664_000)
        let key = StoredKey(provider: .polar, key: "K", activationId: "a", tier: .safari, lastValidated: checked)
        XCTAssertTrue(key.isUsable(at: checked.addingTimeInterval(14 * 86_400 - 60)))
        XCTAssertFalse(key.isUsable(at: checked.addingTimeInterval(14 * 86_400)))
    }
}
