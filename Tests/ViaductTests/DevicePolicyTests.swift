@testable import Viaduct
import XCTest

final class DevicePolicyTests: XCTestCase {
    private let hour: TimeInterval = 3600
    private let day: TimeInterval = 24 * 3600
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func install(version: String = "4.9.125", expiresIn: TimeInterval = 6 * 24 * 3600,
                         account: SigningAccount = .free, error: DeviceErrorKind? = nil,
                         attemptedAgo: TimeInterval? = nil) -> DeviceInstall {
        DeviceInstall(udid: "00008130-001620AE218A001C", deviceName: "iPhone", version: version,
                      signedAt: now.addingTimeInterval(-day), expiresAt: now.addingTimeInterval(expiresIn),
                      account: account, lastAttempt: attemptedAgo.map { now.addingTimeInterval(-$0) },
                      lastErrorKind: error)
    }

    func testNewVersionOnTheMacIsDue() {
        XCTAssertTrue(DevicePolicy.isDue(install(), recordVersion: "4.9.126", now: now))
        XCTAssertFalse(DevicePolicy.isDue(install(), recordVersion: "4.9.125", now: now))
        XCTAssertFalse(DevicePolicy.isDue(install(), recordVersion: nil, now: now),
                       "an unknown version on the Mac isn't a change")
    }

    func testDueWithin48HoursOfExpiry() {
        XCTAssertTrue(DevicePolicy.isDue(install(expiresIn: 47 * hour), recordVersion: "4.9.125", now: now))
        XCTAssertFalse(DevicePolicy.isDue(install(expiresIn: 49 * hour), recordVersion: "4.9.125", now: now))
    }

    func testLockedOrUnreachableRetriesAfterAnHour() {
        for kind in [DeviceErrorKind.locked, .unreachable] {
            XCTAssertFalse(DevicePolicy.isDue(install(expiresIn: hour, error: kind, attemptedAgo: 59 * 60),
                                              recordVersion: "4.9.125", now: now))
            XCTAssertTrue(DevicePolicy.isDue(install(error: kind, attemptedAgo: 61 * 60),
                                             recordVersion: "4.9.125", now: now))
        }
    }

    func testOtherFailuresRetryOnceADayAndOnlyWhenStillWanted() {
        let failed = install(version: "1", error: .signing, attemptedAgo: 23 * hour)
        XCTAssertFalse(DevicePolicy.isDue(failed, recordVersion: "2", now: now))
        let dayLater = install(version: "1", error: .signing, attemptedAgo: 25 * hour)
        XCTAssertTrue(DevicePolicy.isDue(dayLater, recordVersion: "2", now: now))
        XCTAssertFalse(DevicePolicy.isDue(dayLater, recordVersion: "1", now: now),
                       "nothing new and not expiring: a failed manual reinstall isn't retried")
    }

    func testNotifiesOnlyWhenTheUserHasToActOnceADay() {
        XCTAssertFalse(DevicePolicy.shouldNotify(install(), lastNotified: nil, now: now))
        XCTAssertTrue(DevicePolicy.shouldNotify(install(error: .developerModeOff), lastNotified: nil, now: now))
        XCTAssertFalse(DevicePolicy.shouldNotify(install(error: .developerModeOff),
                                                 lastNotified: now.addingTimeInterval(-23 * hour), now: now))
        XCTAssertTrue(DevicePolicy.shouldNotify(install(error: .developerModeOff),
                                                lastNotified: now.addingTimeInterval(-25 * hour), now: now))
        XCTAssertFalse(DevicePolicy.shouldNotify(install(expiresIn: 2 * day, error: .locked), lastNotified: nil, now: now),
                       "a locked phone with days left sorts itself out")
        XCTAssertTrue(DevicePolicy.shouldNotify(install(expiresIn: 20 * hour, error: .unreachable), lastNotified: nil, now: now))
    }

    func testTicksHourlyOnlyWhileSomethingIsWaiting() {
        XCTAssertEqual(DevicePolicy.nextTickInterval([install()], now: now), day)
        XCTAssertEqual(DevicePolicy.nextTickInterval([install(), install(expiresIn: 40 * hour)], now: now), hour)
        XCTAssertEqual(DevicePolicy.nextTickInterval([install(error: .locked, attemptedAgo: 0)], now: now), hour)
        XCTAssertEqual(DevicePolicy.nextTickInterval([], now: now), day)
    }

    func testStatusLine() {
        XCTAssertEqual(DevicePolicy.statusLine(install(expiresIn: 6 * day), now: now), "v4.9.125 · renews in 4 days")
        XCTAssertEqual(DevicePolicy.statusLine(install(expiresIn: 40 * hour), now: now), "v4.9.125 · renews soon")
        XCTAssertEqual(DevicePolicy.statusLine(install(expiresIn: 300 * day, account: .paid), now: now), "v4.9.125")
        XCTAssertEqual(DevicePolicy.statusLine(install(expiresIn: 20 * day, account: .paid), now: now),
                       "v4.9.125 · renews in 18 days")
        XCTAssertEqual(DevicePolicy.statusLine(install(expiresIn: 5 * hour, error: .locked), now: now),
                       "v4.9.125 · expires in 5 hours · waiting for it to unlock")
        XCTAssertEqual(DevicePolicy.statusLine(install(expiresIn: -hour, error: .unreachable), now: now),
                       "v4.9.125 · expired · waiting for it to connect")
        XCTAssertEqual(DevicePolicy.statusLine(install(error: .developerModeOff), now: now),
                       "v4.9.125 · Developer Mode is off")
    }

    /// Queued for a device that takes every extension, not installed yet.
    private func pending(error: DeviceErrorKind? = nil, attemptedAgo: TimeInterval? = nil) -> DeviceInstall {
        var install = install(version: "", expiresIn: -.greatestFiniteMagnitude, error: error, attemptedAgo: attemptedAgo)
        install.expiresAt = .distantPast
        install.pending = true
        return install
    }

    func testAQueuedInstallIsDueAndOnlyNotifiesWhenTheUserHasToAct() {
        XCTAssertTrue(DevicePolicy.isDue(pending(), recordVersion: "4.9.125", now: now))
        XCTAssertFalse(DevicePolicy.isDue(pending(error: .unreachable, attemptedAgo: 10 * 60), recordVersion: nil, now: now))
        XCTAssertTrue(DevicePolicy.isDue(pending(error: .unreachable, attemptedAgo: 2 * hour), recordVersion: nil, now: now))
        XCTAssertFalse(DevicePolicy.shouldNotify(pending(error: .unreachable), lastNotified: nil, now: now),
                       "nothing is on the device to stop working")
        XCTAssertTrue(DevicePolicy.shouldNotify(pending(error: .appLimit), lastNotified: nil, now: now))
        XCTAssertEqual(DevicePolicy.statusLine(pending(), now: now), "waiting to install")
        XCTAssertEqual(DevicePolicy.statusLine(pending(error: .locked), now: now), "waiting for it to unlock")
    }
}
