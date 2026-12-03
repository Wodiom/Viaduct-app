@testable import Viaduct
import XCTest

@MainActor
final class LicenseManagerTests: XCTestCase {
    private let now = LicenseFixtures.now
    private let day: TimeInterval = 86_400

    func testGumroadKeyAloneUnlocks() async {
        let m = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.pro, provider: .gumroad)])
        XCTAssertTrue(m.isUnlimited)
    }

    func testProKeyUnlocks() async {
        let m = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.pro)])
        XCTAssertTrue(m.isUnlimited)
    }

    /// The bundle that covered both apps isn't sold anymore. Its keys still
    /// add, and keep checking out, as Pro keys.
    func testABothAppsBundleKeyCountsAsPro() async throws {
        let polar = FakePolar()
        polar.activateResult = .success(PolarActivation(activationId: "act-both", benefitId: LicenseFixtures.bothAppsBenefit))
        polar.validateResults["BUNDLE-KEY"] = .success(LicenseFixtures.bothAppsBenefit)
        let m = await LicenseFixtures.manager(polar: polar)
        try await m.addKey("BUNDLE-KEY")
        await m.validateStoredKeys()
        XCTAssertEqual(m.keys, [StoredKey(provider: .polar, key: "BUNDLE-KEY", activationId: "act-both", tier: .pro,
                                          lastValidated: now)])
        XCTAssertTrue(m.isUnlimited)
        XCTAssertNil(m.problem)
    }

    func testFreeQuotaRunsOut() async {
        let m = await LicenseFixtures.manager()
        m.recordFreeConversion()
        XCTAssertEqual(m.freeConversionsRemaining, 1)
        XCTAssertTrue(m.canConvert)
        m.recordFreeConversion()
        XCTAssertFalse(m.canConvert)
    }

    func testUnlimitedSpendsNothing() async {
        let m = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.pro)], freeUsed: 2)
        XCTAssertTrue(m.canConvert)
        m.recordFreeConversion()
        XCTAssertEqual(m.freeConversionsUsed, 2, "unlimited spends nothing")
        XCTAssertNil(FreePlan.removalDate(unlimited: m.isUnlimited, now: now))
    }

    /// An upgrade from 1.5 with only a Lavaduct key lands on the free plan.
    /// The key stays on this Mac, unchecked: Viaduct asks no store about it
    /// and never drops it.
    func testALavaductKeyFrom15LeavesViaductOnTheFreePlanAndStays() async {
        let lavaduct = LicenseFixtures.key(.lavaduct, validated: now.addingTimeInterval(-30 * day))
        let polar = FakePolar()
        polar.validateResults[lavaduct.key] = .failure(.rejected("License key is no longer active."))
        let m = await LicenseFixtures.manager(keys: [lavaduct], freeUsed: 1, polar: polar)
        XCTAssertFalse(m.isUnlimited)
        XCTAssertEqual(m.keys, [lavaduct])
        XCTAssertNil(m.problem, "neither the store's answer nor its age is Viaduct's problem")
        m.recordFreeConversion()
        XCTAssertFalse(m.canConvert)
        XCTAssertEqual(FreePlan.removalDate(unlimited: m.isUnlimited, now: now), now.addingTimeInterval(7 * day))
    }

    /// A Lavaduct key beside a Pro key costs that key nothing.
    func testALavaductKeyNextToAProKeyKeepsViaductUnlimited() async {
        let pro = LicenseFixtures.key(.pro)
        let lavaduct = LicenseFixtures.key(.lavaduct)
        let polar = FakePolar()
        polar.validateResults[pro.key] = .success(LicenseFixtures.proBenefit)
        let m = await LicenseFixtures.manager(keys: [lavaduct, pro], polar: polar)
        XCTAssertTrue(m.isUnlimited)
        XCTAssertEqual(m.keys.map(\.tier), [.lavaduct, .pro])
    }

    func testPastingALavaductKeyFrom15AgainSaysItsForLavaduct() async {
        let lavaduct = LicenseFixtures.key(.lavaduct)
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [lavaduct], polar: polar)
        await assertThrows(.forLavaduct) { try await m.addKey(lavaduct.key) }
        XCTAssertTrue(polar.activatedLabels.isEmpty)
    }

    func testOfflineLaunchKeepsKeysForFourteenDays() async {
        let fresh = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-13 * day))
        let stale = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-15 * day))
        let m = await LicenseFixtures.manager(keys: [fresh, stale])   // no check can connect
        XCTAssertTrue(m.hasLaunchAnswer)
        XCTAssertTrue(m.isUnlimited)
        XCTAssertEqual(m.keys.map(\.key), [fresh.key, stale.key], "nothing is deleted while offline")
        XCTAssertEqual(m.problem, "Couldn't check your license key for 14 days. Viaduct checks again the next time it opens with an internet connection.")
    }

    func testRejectedKeyIsDroppedAndTheRestStay() async {
        let pro = LicenseFixtures.key(.pro)
        let legacy = LicenseFixtures.key(.pro, provider: .gumroad)
        let polar = FakePolar()
        polar.validateResults[pro.key] = .failure(.rejected("License key is no longer active."))
        let gumroad = FakeGumroad()
        gumroad.results[legacy.key] = .success(())
        let m = await LicenseFixtures.manager(keys: [pro, legacy], polar: polar, gumroad: gumroad)
        XCTAssertEqual(m.keys.map(\.key), [legacy.key])
        XCTAssertTrue(m.isUnlimited)
        XCTAssertEqual(m.problem, "Your Pro license key no longer works on this Mac. License key is no longer active.")
    }

    func testTheFirstFailingKeyInTheListIsTheProblemShown() async {
        let first = LicenseFixtures.key(.pro)
        let second = LicenseFixtures.key(.pro)
        let polar = FakePolar()
        polar.validateResults[first.key] = .failure(.rejected("License key is no longer active."))
        polar.validateResults[second.key] = .failure(.unknownKey)
        polar.slowKeys = [first.key]
        let m = await LicenseFixtures.manager(keys: [first, second], polar: polar)
        XCTAssertEqual(m.problem, "Your Pro license key no longer works on this Mac. License key is no longer active.")
    }

    func testGoodCheckRestartsTheGraceAndIsSaved() async {
        let key = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-10 * day))
        let defaults = TestDefaults.make()
        let store = LicenseStore(file: TempDir.make().appendingPathComponent("licenses.json"), defaults: defaults,
                                 legacyKeychainKey: { nil })
        store.save([key])
        let polar = FakePolar()
        polar.validateResults[key.key] = .success(LicenseFixtures.proBenefit)
        let t = now
        let m = LicenseManager(store: store, polar: polar, gumroad: FakeGumroad(), benefitTiers: LicenseFixtures.benefitTiers,
                               defaults: defaults, now: { t }, macName: { "Test Mac" })
        await m.validateStoredKeys()
        XCTAssertEqual(store.load().first?.lastValidated, now)
    }

    func testUnknownBenefitOnLaunchKeepsTheKeyAsItWas() async {
        let key = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-10 * day))
        let polar = FakePolar()
        polar.validateResults[key.key] = .success("benefit-nobody-configured")
        let m = await LicenseFixtures.manager(keys: [key], polar: polar)
        XCTAssertEqual(m.keys, [key], "kept, with its last good check unchanged")
        XCTAssertTrue(m.isUnlimited)
        XCTAssertNil(m.problem)
    }

    func testKeyAddedDuringTheLaunchCheckIsKept() async throws {
        let slow = LicenseFixtures.key(.pro)
        let defaults = TestDefaults.make()
        let store = LicenseStore(file: TempDir.make().appendingPathComponent("licenses.json"), defaults: defaults,
                                 legacyKeychainKey: { nil })
        store.save([slow])
        let polar = FakePolar()
        polar.slowKeys = [slow.key]
        polar.validateResults[slow.key] = .success(LicenseFixtures.proBenefit)
        polar.activateResult = .success(PolarActivation(activationId: "act-new", benefitId: LicenseFixtures.bothAppsBenefit))
        let t = now
        let m = LicenseManager(store: store, polar: polar, gumroad: FakeGumroad(), benefitTiers: LicenseFixtures.benefitTiers,
                               defaults: defaults, now: { t }, macName: { "Test Mac" })

        let check = Task { await m.validateStoredKeys() }
        await Task.yield()
        try await m.addKey("NEW-KEY")
        XCTAssertFalse(m.hasLaunchAnswer, "the key went in while the launch check was still running")
        await check.value

        XCTAssertEqual(m.keys.map(\.key), [slow.key, "NEW-KEY"])
        XCTAssertEqual(store.load().map(\.key), [slow.key, "NEW-KEY"])
        XCTAssertTrue(m.isUnlimited)
    }

    func testAddingAPolarKeyActivatesThisMac() async throws {
        let polar = FakePolar()
        polar.activateResult = .success(PolarActivation(activationId: "act-9", benefitId: LicenseFixtures.proBenefit))
        let m = await LicenseFixtures.manager(polar: polar)
        try await m.addKey("  NEW-KEY\n")
        XCTAssertEqual(polar.activatedLabels, ["Test Mac"])
        XCTAssertEqual(m.keys, [StoredKey(provider: .polar, key: "NEW-KEY", activationId: "act-9", tier: .pro, lastValidated: now)])
        XCTAssertTrue(m.isUnlimited)
    }

    /// A new Lavaduct key is Lavaduct's: it gives its activation straight
    /// back, so it's free for Lavaduct, and nothing is stored.
    func testALavaductKeyIsTurnedAwayAndItsActivationGivenBack() async {
        let polar = FakePolar()
        polar.activateResult = .success(PolarActivation(activationId: "act-ff", benefitId: LicenseFixtures.lavaductBenefit))
        let m = await LicenseFixtures.manager(polar: polar)
        await assertThrows(.forLavaduct) { try await m.addKey("LAVADUCT-KEY") }
        XCTAssertEqual(polar.deactivatedActivationIds, ["act-ff"])
        XCTAssertTrue(m.keys.isEmpty)
        XCTAssertFalse(m.isUnlimited)
    }

    func testKeyForAnotherProductGivesItsActivationBack() async {
        let polar = FakePolar()
        polar.activateResult = .success(PolarActivation(activationId: "act-x", benefitId: "another-apps-benefit"))
        let m = await LicenseFixtures.manager(polar: polar)
        await assertThrows(.notForViaduct) { try await m.addKey("OTHER-APP-KEY") }
        XCTAssertEqual(polar.deactivatedActivationIds, ["act-x"])
        XCTAssertTrue(m.keys.isEmpty)
    }

    func testGumroadKeyStillAddsAsPro() async throws {
        let polar = FakePolar()
        polar.activateResult = .failure(.unknownKey)
        let gumroad = FakeGumroad()
        gumroad.results["ABCD1234-EF567890-12345678-9ABCDEF0"] = .success(())
        let m = await LicenseFixtures.manager(polar: polar, gumroad: gumroad)
        try await m.addKey("ABCD1234-EF567890-12345678-9ABCDEF0")
        XCTAssertEqual(m.keys, [StoredKey(provider: .gumroad, key: "ABCD1234-EF567890-12345678-9ABCDEF0",
                                          activationId: nil, tier: .pro, lastValidated: now)])
    }

    func testKeyNobodyKnowsIsReportedAsNotFound() async {
        let polar = FakePolar()
        polar.activateResult = .failure(.unknownKey)
        let gumroad = FakeGumroad()
        gumroad.results["TYPO"] = .failure(.rejected("That license does not exist for the provided product."))
        let m = await LicenseFixtures.manager(polar: polar, gumroad: gumroad)
        await assertThrows(.unknownKey) { try await m.addKey("TYPO") }
    }

    func testActivationLimitStopsWithPolarsMessage() async {
        let polar = FakePolar()
        polar.activateResult = .failure(.activationLimitReached("License key activation limit already reached"))
        let gumroad = FakeGumroad()
        let m = await LicenseFixtures.manager(polar: polar, gumroad: gumroad)
        await assertThrows(.activationLimitReached("License key activation limit already reached")) {
            try await m.addKey("FULL-KEY")
        }
        XCTAssertTrue(gumroad.verifiedKeys.isEmpty)
        XCTAssertTrue(m.keys.isEmpty)
    }

    func testSameKeyTwiceUsesNoSecondActivation() async {
        let key = LicenseFixtures.key(.pro)
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [key], polar: polar)
        await assertThrows(.alreadyAdded) { try await m.addKey(key.key) }
        XCTAssertTrue(polar.activatedLabels.isEmpty)
    }

    func testPastedKeyPastItsGraceIsCheckedAgain() async throws {
        let stale = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-15 * day))
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [stale], polar: polar)   // offline launch
        XCTAssertFalse(m.isUnlimited)
        polar.validateResults[stale.key] = .success(LicenseFixtures.proBenefit)
        try await m.addKey(stale.key)
        var checked = stale
        checked.lastValidated = now
        XCTAssertEqual(m.keys, [checked])
        XCTAssertTrue(m.isUnlimited)
        XCTAssertNil(m.problem)
        XCTAssertTrue(polar.activatedLabels.isEmpty, "a check, not a second activation")
    }

    func testPastedKeyPastItsGraceIsDroppedWhenTheStoreSaysNo() async {
        let stale = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-15 * day))
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [stale], polar: polar)
        polar.validateResults[stale.key] = .failure(.rejected("License key is no longer active."))
        await assertThrows(.rejected("License key is no longer active.")) { try await m.addKey(stale.key) }
        XCTAssertTrue(m.keys.isEmpty)
    }

    func testPastedKeyPastItsGraceStaysWhenStillOffline() async {
        let stale = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-15 * day))
        let m = await LicenseFixtures.manager(keys: [stale])
        await assertThrows(.unreachable) { try await m.addKey(stale.key) }
        XCTAssertEqual(m.keys, [stale])
    }

    func testRemovingAKeyOfflineDropsItAndSaysTheActivationWasntFreed() async {
        let key = LicenseFixtures.key(.pro)
        let polar = FakePolar()
        polar.deactivateResult = .failure(.unreachable)
        let m = await LicenseFixtures.manager(keys: [key], polar: polar)
        await m.removeKey(key)
        XCTAssertEqual(polar.deactivatedActivationIds, [key.activationId!])
        XCTAssertTrue(m.keys.isEmpty)
        XCTAssertFalse(m.isUnlimited)
        XCTAssertEqual(m.problem, LicenseManager.activationNotFreed)
    }

    func testRemovingTheStaleKeyClearsItsProblem() async {
        let stale = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-15 * day))
        let m = await LicenseFixtures.manager(keys: [stale])
        XCTAssertNotNil(m.problem)
        await m.removeKey(stale)
        XCTAssertNil(m.problem)
    }

    func testRemovingAnotherKeyKeepsTheStaleKeysProblem() async {
        let stale = LicenseFixtures.key(.pro, validated: now.addingTimeInterval(-15 * day))
        let other = LicenseFixtures.key(.pro)
        let m = await LicenseFixtures.manager(keys: [stale, other])
        let problem = m.problem
        XCTAssertNotNil(problem)
        await m.removeKey(other)
        XCTAssertEqual(m.problem, problem)
    }

    func testRemovingAGumroadKeyCallsNoServer() async {
        let key = LicenseFixtures.key(.pro, provider: .gumroad)
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [key], polar: polar)
        await m.removeKey(key)
        XCTAssertTrue(polar.deactivatedActivationIds.isEmpty)
        XCTAssertFalse(m.isUnlimited)
    }
}
