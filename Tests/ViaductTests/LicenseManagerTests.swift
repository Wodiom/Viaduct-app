@testable import Viaduct
import XCTest

@MainActor
final class LicenseManagerTests: XCTestCase {
    private let now = LicenseFixtures.now
    private let day: TimeInterval = 86_400

    func testGumroadKeyAloneUnlocks() async {
        let m = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.mixed, provider: .gumroad)])
        XCTAssertTrue(m.isUnlimited)
    }

    func testSafariAndMixedKeysUnlock() async {
        let safari = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.safari)])
        XCTAssertTrue(safari.isUnlimited)
        let mixed = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.mixed)])
        XCTAssertTrue(mixed.isUnlimited)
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
        let m = await LicenseFixtures.manager(keys: [LicenseFixtures.key(.safari)], freeUsed: 2)
        XCTAssertTrue(m.canConvert)
        m.recordFreeConversion()
        XCTAssertEqual(m.freeConversionsUsed, 2, "unlimited spends nothing")
        XCTAssertNil(FreePlan.removalDate(unlimited: m.isUnlimited, now: now))
    }

    /// An upgrade from 1.5 with only a Firefox key lands on the free plan.
    /// The key stays on this Mac, unchecked: Viaduct asks no store about it
    /// and never drops it.
    func testAFirefoxKeyFrom15LeavesViaductOnTheFreePlanAndStays() async {
        let firefox = LicenseFixtures.key(.firefox, validated: now.addingTimeInterval(-30 * day))
        let polar = FakePolar()
        polar.validateResults[firefox.key] = .failure(.rejected("License key is no longer active."))
        let m = await LicenseFixtures.manager(keys: [firefox], freeUsed: 1, polar: polar)
        XCTAssertFalse(m.isUnlimited)
        XCTAssertEqual(m.keys, [firefox])
        XCTAssertNil(m.problem, "neither the store's answer nor its age is Viaduct's problem")
        m.recordFreeConversion()
        XCTAssertFalse(m.canConvert)
        XCTAssertEqual(FreePlan.removalDate(unlimited: m.isUnlimited, now: now), now.addingTimeInterval(7 * day))
    }

    /// A Firefox key beside a Safari or Mixed key costs that key nothing.
    func testAFirefoxKeyNextToASafariKeyKeepsViaductUnlimited() async {
        let safari = LicenseFixtures.key(.safari)
        let firefox = LicenseFixtures.key(.firefox)
        let polar = FakePolar()
        polar.validateResults[safari.key] = .success(LicenseFixtures.benefitIds[.safari]!)
        let m = await LicenseFixtures.manager(keys: [firefox, safari], polar: polar)
        XCTAssertTrue(m.isUnlimited)
        XCTAssertEqual(m.keys.map(\.tier), [.firefox, .safari])
    }

    func testPastingAFirefoxKeyFrom15AgainSaysItsForLavaduct() async {
        let firefox = LicenseFixtures.key(.firefox)
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [firefox], polar: polar)
        await assertThrows(.forLavaduct) { try await m.addKey(firefox.key) }
        XCTAssertTrue(polar.activatedLabels.isEmpty)
    }

    func testOfflineLaunchKeepsKeysForFourteenDays() async {
        let fresh = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-13 * day))
        let stale = LicenseFixtures.key(.mixed, validated: now.addingTimeInterval(-15 * day))
        let m = await LicenseFixtures.manager(keys: [fresh, stale])   // no check can connect
        XCTAssertTrue(m.hasLaunchAnswer)
        XCTAssertTrue(m.isUnlimited)
        XCTAssertEqual(m.keys.map(\.key), [fresh.key, stale.key], "nothing is deleted while offline")
        XCTAssertEqual(m.problem, "Couldn't check your license key for 14 days. Viaduct checks again the next time it opens with an internet connection.")
    }

    func testRejectedKeyIsDroppedAndTheRestStay() async {
        let safari = LicenseFixtures.key(.safari)
        let legacy = LicenseFixtures.key(.mixed, provider: .gumroad)
        let polar = FakePolar()
        polar.validateResults[safari.key] = .failure(.rejected("License key is no longer active."))
        let gumroad = FakeGumroad()
        gumroad.results[legacy.key] = .success(())
        let m = await LicenseFixtures.manager(keys: [safari, legacy], polar: polar, gumroad: gumroad)
        XCTAssertEqual(m.keys.map(\.key), [legacy.key])
        XCTAssertTrue(m.isUnlimited)
        XCTAssertEqual(m.problem, "Your Safari license key no longer works on this Mac. License key is no longer active.")
    }

    func testTheFirstFailingKeyInTheListIsTheProblemShown() async {
        let first = LicenseFixtures.key(.safari)
        let second = LicenseFixtures.key(.mixed)
        let polar = FakePolar()
        polar.validateResults[first.key] = .failure(.rejected("License key is no longer active."))
        polar.validateResults[second.key] = .failure(.unknownKey)
        polar.slowKeys = [first.key]
        let m = await LicenseFixtures.manager(keys: [first, second], polar: polar)
        XCTAssertEqual(m.problem, "Your Safari license key no longer works on this Mac. License key is no longer active.")
    }

    func testGoodCheckRestartsTheGraceAndIsSaved() async {
        let key = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-10 * day))
        let defaults = TestDefaults.make()
        let store = LicenseStore(file: TempDir.make().appendingPathComponent("licenses.json"), defaults: defaults,
                                 legacyKeychainKey: { nil })
        store.save([key])
        let polar = FakePolar()
        polar.validateResults[key.key] = .success(LicenseFixtures.benefitIds[.safari]!)
        let t = now
        let m = LicenseManager(store: store, polar: polar, gumroad: FakeGumroad(), benefitIds: LicenseFixtures.benefitIds,
                               defaults: defaults, now: { t }, macName: { "Test Mac" })
        await m.validateStoredKeys()
        XCTAssertEqual(store.load().first?.lastValidated, now)
    }

    func testUnknownBenefitOnLaunchKeepsTheKeyAsItWas() async {
        let key = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-10 * day))
        let polar = FakePolar()
        polar.validateResults[key.key] = .success("benefit-nobody-configured")
        let m = await LicenseFixtures.manager(keys: [key], polar: polar)
        XCTAssertEqual(m.keys, [key], "kept, with its last good check unchanged")
        XCTAssertTrue(m.isUnlimited)
        XCTAssertNil(m.problem)
    }

    func testKeyAddedDuringTheLaunchCheckIsKept() async throws {
        let slow = LicenseFixtures.key(.safari)
        let defaults = TestDefaults.make()
        let store = LicenseStore(file: TempDir.make().appendingPathComponent("licenses.json"), defaults: defaults,
                                 legacyKeychainKey: { nil })
        store.save([slow])
        let polar = FakePolar()
        polar.slowKeys = [slow.key]
        polar.validateResults[slow.key] = .success(LicenseFixtures.benefitIds[.safari]!)
        polar.activateResult = .success(PolarActivation(activationId: "act-new", benefitId: LicenseFixtures.benefitIds[.mixed]!))
        let t = now
        let m = LicenseManager(store: store, polar: polar, gumroad: FakeGumroad(), benefitIds: LicenseFixtures.benefitIds,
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
        polar.activateResult = .success(PolarActivation(activationId: "act-9", benefitId: LicenseFixtures.benefitIds[.safari]!))
        let m = await LicenseFixtures.manager(polar: polar)
        try await m.addKey("  NEW-KEY\n")
        XCTAssertEqual(polar.activatedLabels, ["Test Mac"])
        XCTAssertEqual(m.keys, [StoredKey(provider: .polar, key: "NEW-KEY", activationId: "act-9", tier: .safari, lastValidated: now)])
        XCTAssertTrue(m.isUnlimited)
    }

    /// A new Firefox key is Lavaduct's: it gives its activation straight
    /// back, so it's free for Lavaduct, and nothing is stored.
    func testAFirefoxKeyIsTurnedAwayAndItsActivationGivenBack() async {
        let polar = FakePolar()
        polar.activateResult = .success(PolarActivation(activationId: "act-ff", benefitId: LicenseFixtures.benefitIds[.firefox]!))
        let m = await LicenseFixtures.manager(polar: polar)
        await assertThrows(.forLavaduct) { try await m.addKey("FIREFOX-KEY") }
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

    func testGumroadKeyStillAddsAsMixed() async throws {
        let polar = FakePolar()
        polar.activateResult = .failure(.unknownKey)
        let gumroad = FakeGumroad()
        gumroad.results["ABCD1234-EF567890-12345678-9ABCDEF0"] = .success(())
        let m = await LicenseFixtures.manager(polar: polar, gumroad: gumroad)
        try await m.addKey("ABCD1234-EF567890-12345678-9ABCDEF0")
        XCTAssertEqual(m.keys, [StoredKey(provider: .gumroad, key: "ABCD1234-EF567890-12345678-9ABCDEF0",
                                          activationId: nil, tier: .mixed, lastValidated: now)])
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
        let key = LicenseFixtures.key(.safari)
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [key], polar: polar)
        await assertThrows(.alreadyAdded) { try await m.addKey(key.key) }
        XCTAssertTrue(polar.activatedLabels.isEmpty)
    }

    func testPastedKeyPastItsGraceIsCheckedAgain() async throws {
        let stale = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-15 * day))
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [stale], polar: polar)   // offline launch
        XCTAssertFalse(m.isUnlimited)
        polar.validateResults[stale.key] = .success(LicenseFixtures.benefitIds[.safari]!)
        try await m.addKey(stale.key)
        var checked = stale
        checked.lastValidated = now
        XCTAssertEqual(m.keys, [checked])
        XCTAssertTrue(m.isUnlimited)
        XCTAssertNil(m.problem)
        XCTAssertTrue(polar.activatedLabels.isEmpty, "a check, not a second activation")
    }

    func testPastedKeyPastItsGraceIsDroppedWhenTheStoreSaysNo() async {
        let stale = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-15 * day))
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [stale], polar: polar)
        polar.validateResults[stale.key] = .failure(.rejected("License key is no longer active."))
        await assertThrows(.rejected("License key is no longer active.")) { try await m.addKey(stale.key) }
        XCTAssertTrue(m.keys.isEmpty)
    }

    func testPastedKeyPastItsGraceStaysWhenStillOffline() async {
        let stale = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-15 * day))
        let m = await LicenseFixtures.manager(keys: [stale])
        await assertThrows(.unreachable) { try await m.addKey(stale.key) }
        XCTAssertEqual(m.keys, [stale])
    }

    func testRemovingAKeyOfflineDropsItAndSaysTheActivationWasntFreed() async {
        let key = LicenseFixtures.key(.safari)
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
        let stale = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-15 * day))
        let m = await LicenseFixtures.manager(keys: [stale])
        XCTAssertNotNil(m.problem)
        await m.removeKey(stale)
        XCTAssertNil(m.problem)
    }

    func testRemovingAnotherKeyKeepsTheStaleKeysProblem() async {
        let stale = LicenseFixtures.key(.safari, validated: now.addingTimeInterval(-15 * day))
        let other = LicenseFixtures.key(.mixed)
        let m = await LicenseFixtures.manager(keys: [stale, other])
        let problem = m.problem
        XCTAssertNotNil(problem)
        await m.removeKey(other)
        XCTAssertEqual(m.problem, problem)
    }

    func testRemovingAGumroadKeyCallsNoServer() async {
        let key = LicenseFixtures.key(.mixed, provider: .gumroad)
        let polar = FakePolar()
        let m = await LicenseFixtures.manager(keys: [key], polar: polar)
        await m.removeKey(key)
        XCTAssertTrue(polar.deactivatedActivationIds.isEmpty)
        XCTAssertFalse(m.isUnlimited)
    }
}
