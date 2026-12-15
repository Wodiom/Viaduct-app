@testable import Viaduct
import XCTest

@MainActor
final class DeviceSyncTests: XCTestCase {
    private let udid = "00008130-001620AE218A001C"
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    // MARK: Engine output

    /// `viaduct --devices --json`, pretty-printed the way the engine prints it.
    func testReadsTheDeviceList() {
        let out = """
        [
          {
            "udid": "00008130-001620AE218A001C",
            "name": "iPhone 15 Pro",
            "model": "iPhone 15 Pro",
            "connection": "wifi",
            "locked": false,
            "developerMode": true
          },
          {
            "udid": "00008103-000A1C2E3E80801E",
            "name": "iPad Air",
            "model": "iPad Air (5th generation)",
            "connection": "unavailable",
            "locked": null,
            "developerMode": null
          }
        ]
        """
        guard case .devices(let devices) = DeviceCLI.parseDevices(out.components(separatedBy: "\n"), exitCode: 0)
        else { return XCTFail("not read") }
        XCTAssertEqual(devices.map(\.name), ["iPhone 15 Pro", "iPad Air"])
        XCTAssertNil(devices[0].blocker)
        XCTAssertEqual(devices[1].blocker, .unreachable)
        XCTAssertNil(devices[1].locked)
    }

    func testDeviceListFailureCarriesTheEnginesMessage() {
        let out = ["{", #"  "error": "devicectl not found. Install Xcode 15 or later.""#, "}"]
        XCTAssertEqual(DeviceCLI.parseDevices(out, exitCode: 1), .failed("devicectl not found. Install Xcode 15 or later."))
        XCTAssertEqual(DeviceCLI.parseDevices(["[]"], exitCode: 0), .devices([]))
        XCTAssertEqual(DeviceCLI.parseDevices([], exitCode: 1), .failed("Couldn't list the devices."))
    }

    func testReadsTheResultFile() throws {
        let ok = """
        {"ok": true, "bundleId": "com.magicelk235.dark-reader", "version": "4.9.125", "teamId": "V8K8L3ZSD5",
         "account": "free", "profileExpires": "2026-12-07T10:00:00.000Z",
         "device": {"udid": "00008130-001620AE218A001C", "name": "iPhone 15 Pro"}}
        """
        let result = try XCTUnwrap(DeviceCLI.decodeResult(Data(ok.utf8)))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.account, .free)
        XCTAssertEqual(result.profileExpires, ISO8601DateFormatter().date(from: "2026-12-07T10:00:00Z"))
        XCTAssertEqual(result.device?.name, "iPhone 15 Pro")

        let failed = #"{"ok": false, "errorKind": "locked", "error": "The device is locked.", "device": null}"#
        let failure = try XCTUnwrap(DeviceCLI.decodeResult(Data(failed.utf8)))
        XCTAssertEqual(failure.errorKind, .locked)
        XCTAssertNil(failure.device)

        let unreadableProfile = #"{"ok": true, "bundleId": "b", "version": "1", "teamId": null, "account": null, "profileExpires": null, "device": {"udid": "u", "name": "n"}}"#
        XCTAssertNil(try XCTUnwrap(DeviceCLI.decodeResult(Data(unreadableProfile.utf8))).profileExpires)
    }

    func testDeviceInstallArgsKeepTheMacAppNameAndTeam() {
        var opts = ConvertOptions()
        opts.inputPath = "/sources/Dark Reader.crx"
        opts.appName = "Dark Reader"
        opts.team = "V8K8L3ZSD5"
        opts.force = true
        XCTAssertEqual(opts.deviceInstallArgs(udid: udid, resultPath: "/tmp/r.json"),
                       ["/sources/Dark Reader.crx", "--platforms", "ios", "--install", "--device", udid, "--verify",
                        "--result", "/tmp/r.json", "--team", "V8K8L3ZSD5", "--app-name", "Dark Reader", "--force"])
    }

    // MARK: The pass

    private final class Calls {
        var installs: [String] = []
        var notes: [(String, String)] = []
    }

    private func makeSync(devices: [Device], result: InstallResult = InstallResult(ok: true),
                          licensed: Bool = true, calls: Calls) throws -> (DeviceSync, ConversionHistory, ConversionRecord.ID) {
        let defaults = TestDefaults.make(name)
        let history = ConversionHistory(defaults: defaults)
        let source = TempDir.make().appendingPathComponent("Dark Reader.crx")
        try Data("crx".utf8).write(to: source)
        history.add(name: "Dark Reader", sourcePath: source.path, appName: "Dark Reader", installedPath: nil,
                    adHoc: false, iconData: nil, version: "4.9.125")
        let id = history.records[0].id
        history.upsertDeviceInstall(id: id, DeviceInstall(
            udid: udid, deviceName: "iPhone 15 Pro", version: "4.9.125",
            signedAt: now.addingTimeInterval(-6 * 24 * 3600), expiresAt: now.addingTimeInterval(3600), account: .free))
        let cli = DeviceCLI(listDevices: { .devices(devices) },
                            install: { _, udid, _ in calls.installs.append(udid); return result })
        let sync = DeviceSync(history: history, defaults: defaults, cli: cli, licensed: { licensed },
                              notify: { title, body, _ in calls.notes.append((title, body)) })
        return (sync, history, id)
    }

    private func phone(connection: Device.Connection = .usb, locked: Bool? = false,
                       developerMode: Bool? = true) -> Device {
        Device(udid: udid, name: "iPhone 15 Pro", model: "iPhone 15 Pro", connection: connection,
               locked: locked, developerMode: developerMode)
    }

    func testRenewsAnExpiringInstallAndKeepsWhatTheEngineReports() async throws {
        let calls = Calls()
        let expires = now.addingTimeInterval(7 * 24 * 3600)
        let (sync, history, _) = try makeSync(
            devices: [phone()],
            result: InstallResult(ok: true, version: "4.9.125", account: .free, profileExpires: expires),
            calls: calls)
        await sync.sync(now: now)
        XCTAssertEqual(calls.installs, [udid])
        let install = try XCTUnwrap(history.records[0].deviceInstalls?.first)
        XCTAssertEqual(install.expiresAt, expires)
        XCTAssertEqual(install.signedAt, now)
        XCTAssertNil(install.lastErrorKind)
        XCTAssertTrue(calls.notes.isEmpty)
    }

    /// A locked phone isn't built for. With an hour left the user hears
    /// about it, once.
    func testALockedPhoneWaitsAndTheUserIsToldOnce() async throws {
        let calls = Calls()
        let (sync, history, _) = try makeSync(devices: [phone(locked: true)], calls: calls)
        await sync.sync(now: now)
        XCTAssertTrue(calls.installs.isEmpty)
        XCTAssertEqual(history.records[0].deviceInstalls?.first?.lastErrorKind, .locked)
        XCTAssertEqual(calls.notes.count, 1)
        XCTAssertTrue(calls.notes[0].1.hasPrefix("Unlock iPhone 15 Pro"))

        await sync.sync(now: now.addingTimeInterval(2 * 3600))   // due again, still locked
        XCTAssertTrue(calls.installs.isEmpty)
        XCTAssertEqual(calls.notes.count, 1, "once a day")
    }

    func testAPhoneThatIsNotListedCountsAsUnreachable() async throws {
        let calls = Calls()
        let (sync, history, _) = try makeSync(devices: [], calls: calls)
        await sync.sync(now: now)
        XCTAssertTrue(calls.installs.isEmpty)
        XCTAssertEqual(history.records[0].deviceInstalls?.first?.lastErrorKind, .unreachable)
    }

    func testAFailedInstallKeepsWhatIsOnTheDevice() async throws {
        let calls = Calls()
        let (sync, history, _) = try makeSync(devices: [phone()], result: .failed(.appLimit, "Too many apps."),
                                              calls: calls)
        await sync.sync(now: now)
        let install = try XCTUnwrap(history.records[0].deviceInstalls?.first)
        XCTAssertEqual(install.version, "4.9.125")
        XCTAssertEqual(install.expiresAt, now.addingTimeInterval(3600))
        XCTAssertEqual(install.lastErrorKind, .appLimit)
        XCTAssertEqual(calls.notes.map(\.0), ["Couldn't update Dark Reader on iPhone 15 Pro"])
    }

    func testWithoutALicenseNothingIsTouched() async throws {
        let calls = Calls()
        let (sync, history, _) = try makeSync(devices: [phone()], licensed: false, calls: calls)
        await sync.sync(now: now)
        XCTAssertTrue(calls.installs.isEmpty)
        XCTAssertNil(history.records[0].deviceInstalls?.first?.lastAttempt)
    }

    /// A device that takes every extension gets each one queued. When it
    /// refuses one for the free account's app limit, the other new ones
    /// aren't built that pass, and only the one that failed is reported.
    /// Turning the device off drops what's still queued.
    func testEveryExtensionGoesToASyncedDeviceUntilItIsFull() async throws {
        let calls = Calls()
        let ipad = "00008103-000A1C2E3E80801E"
        let (sync, history, _) = try makeSync(
            devices: [phone(), Device(udid: ipad, name: "iPad Air", model: "iPad Air", connection: .usb,
                                      locked: false, developerMode: true)],
            result: .failed(.appLimit, "Too many apps."), calls: calls)
        for name in ["A", "B"] {
            let source = TempDir.make().appendingPathComponent("\(name).crx")
            try Data("crx".utf8).write(to: source)
            history.add(name: name, sourcePath: source.path, appName: name, installedPath: nil,
                        adHoc: false, iconData: nil, version: "1")
        }
        sync.setSynced(true, udid: ipad, name: "iPad Air")
        await sync.sync(now: now)

        XCTAssertEqual(history.records.map { $0.deviceInstalls?.first { $0.udid == ipad }?.lastErrorKind },
                       [.appLimit, .appLimit, .appLimit], "every extension queued, and each one known to be refused")
        XCTAssertEqual(calls.installs, [ipad, udid], "one new app tried on the iPad, then the iPhone's renewal")
        XCTAssertEqual(calls.notes.map(\.0), ["Couldn't install B on iPad Air",
                                              "Couldn't update Dark Reader on iPhone 15 Pro"])

        sync.setSynced(false, udid: ipad, name: "iPad Air")
        XCTAssertFalse(history.records.contains { $0.deviceInstalls?.contains { $0.udid == ipad } == true })
        XCTAssertEqual(history.records.last?.deviceInstalls?.map(\.udid), [udid], "the iPhone install stays")
    }

    // MARK: Temporary extensions

    /// A temporary extension was converted without Xcode, and a device build
    /// needs Xcode. It's kept off devices whichever way the install is asked for.
    private func makeTemporary(calls: Calls) throws -> (DeviceSync, ConversionHistory) {
        let defaults = TestDefaults.make(name)
        let history = ConversionHistory(defaults: defaults)
        let source = TempDir.make().appendingPathComponent("Dark Reader.crx")
        try Data("crx".utf8).write(to: source)
        history.add(name: "Dark Reader", sourcePath: source.path, appName: "Dark Reader", installedPath: nil,
                    adHoc: nil, iconData: nil, version: "4.9.125", temporary: true)
        // An install it took over from the Xcode-built copy it replaced, now due.
        history.upsertDeviceInstall(id: history.records[0].id, DeviceInstall(
            udid: udid, deviceName: "iPhone 15 Pro", version: "4.9.124",
            signedAt: now.addingTimeInterval(-6 * 24 * 3600), expiresAt: now.addingTimeInterval(3600), account: .free))
        let cli = DeviceCLI(listDevices: { .devices([self.phone()]) },
                            install: { _, udid, _ in calls.installs.append(udid); return InstallResult(ok: true) })
        let sync = DeviceSync(history: history, defaults: defaults, cli: cli, licensed: { true },
                              notify: { title, body, _ in calls.notes.append((title, body)) })
        return (sync, history)
    }

    func testInstallNowRefusesATemporaryExtension() async throws {
        let calls = Calls()
        let (sync, history) = try makeTemporary(calls: calls)
        let before = history.records[0].deviceInstalls

        let result = await sync.installNow(history.records[0], udid: udid, deviceName: "iPhone 15 Pro")

        XCTAssertFalse(result.ok)
        XCTAssertTrue(calls.installs.isEmpty)
        XCTAssertEqual(history.records[0].deviceInstalls, before)
    }

    func testThePassSkipsATemporaryExtension() async throws {
        let calls = Calls()
        let (sync, history) = try makeTemporary(calls: calls)
        let before = history.records[0].deviceInstalls

        await sync.sync(now: now)

        XCTAssertTrue(calls.installs.isEmpty)
        XCTAssertEqual(history.records[0].deviceInstalls, before)
        XCTAssertTrue(calls.notes.isEmpty)
    }
}
