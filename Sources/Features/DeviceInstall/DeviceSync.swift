import Foundation
import UserNotifications

/// A device that takes every extension: each one converted on the Mac is
/// installed there too.
struct SyncedDevice: Codable, Equatable, Identifiable {
    var udid: String
    var name: String
    var id: String { udid }
}

/// Keeps extensions on iPhones and iPads current: reinstalls one when the Mac
/// has a newer version, re-signs it before a free team's profile runs out, and
/// installs every extension on the devices that take them all. Each pass lists
/// the devices once and builds only for the ones that are connected and
/// unlocked; the rest wait for the next pass.
@MainActor
final class DeviceSync: ObservableObject {
    /// Installs in flight, as `key(record:udid:)`, so Settings can show them.
    @Published private(set) var busy: Set<String> = []
    /// The devices every extension goes to.
    @Published private(set) var syncedDevices: [SyncedDevice] = []
    private static let syncedKey = "syncedDevices"

    private let history: ConversionHistory
    private let defaults: UserDefaults
    private let licensed: @MainActor () -> Bool
    private let notify: (_ title: String, _ body: String, _ id: String) -> Void
    var cli: DeviceCLI
    /// One engine call at a time: the pass and an install from the sheet
    /// would otherwise race for the CLI.
    private var cliBusy = false

    init(history: ConversionHistory,
         defaults: UserDefaults = .standard,
         cli: DeviceCLI = DeviceCLI.current,
         licensed: (@MainActor () -> Bool)? = nil,
         notify: @escaping (String, String, String) -> Void = DeviceSync.postNotification) {
        self.history = history
        self.defaults = defaults
        self.cli = cli
        self.licensed = licensed ?? { LicenseManager.shared.isUnlimited }
        self.notify = notify
        syncedDevices = defaults.data(forKey: Self.syncedKey)
            .flatMap { try? JSONDecoder().decode([SyncedDevice].self, from: $0) } ?? []
    }

    nonisolated static func key(record: ConversionRecord.ID, udid: String) -> String {
        "\(record.uuidString)|\(udid)"
    }

    var isRunning: Bool { cliBusy }

    func isSynced(_ udid: String) -> Bool {
        syncedDevices.contains { $0.udid == udid }
    }

    /// Turn "every extension goes here" on or off for a device. Off drops the
    /// installs still waiting for that device; ones already on it stay and
    /// keep being renewed.
    func setSynced(_ on: Bool, udid: String, name: String) {
        if on {
            guard !isSynced(udid) else { return }
            syncedDevices.append(SyncedDevice(udid: udid, name: name))
        } else {
            syncedDevices.removeAll { $0.udid == udid }
            for rec in history.records
            where rec.deviceInstalls?.contains(where: { $0.udid == udid && $0.pending == true }) == true {
                history.forgetDevice(id: rec.id, udid: udid)
            }
        }
        defaults.set(try? JSONEncoder().encode(syncedDevices), forKey: Self.syncedKey)
    }

    /// Queue every extension that isn't on a synced device yet. Extensions
    /// whose source is gone can't be built, so they're left out, and so are
    /// temporary ones: they were converted without Xcode, which a device
    /// build needs.
    func queueSyncedInstalls() {
        guard licensed(), !syncedDevices.isEmpty else { return }
        for rec in history.records
        where rec.temporary != true && FileManager.default.fileExists(atPath: rec.sourcePath) {
            for device in syncedDevices where rec.deviceInstalls?.contains(where: { $0.udid == device.udid }) != true {
                history.upsertDeviceInstall(id: rec.id, DeviceInstall(
                    udid: device.udid, deviceName: device.name, version: "",
                    signedAt: .distantPast, expiresAt: .distantPast, account: .free, pending: true))
            }
        }
    }

    /// Every install on every device, for scheduling the next pass.
    var allInstalls: [DeviceInstall] {
        history.records.flatMap { $0.deviceInstalls ?? [] }
    }

    /// One background pass: rebuild what's due on the devices that can take
    /// it, note why the others couldn't, and tell the user when only they can
    /// fix it. Without a license nothing is touched.
    func sync(now: Date = Date()) async {
        guard licensed(), !cliBusy else { return }
        queueSyncedInstalls()
        // Temporary extensions can't be built for a device; see `run`.
        let due = history.records.filter { $0.temporary != true }.flatMap { rec in
            (rec.deviceInstalls ?? [])
                .filter { DevicePolicy.isDue($0, recordVersion: rec.version, now: now) }
                .map { (rec, $0) }
        }
        guard !due.isEmpty else { return }
        // A failed listing says nothing about the devices; try again next pass.
        guard case .devices(let devices) = await exclusive({ await cli.listDevices() }) else { return }
        // Devices that just refused a new app for the free account's limit.
        // The other new apps for them would only fail the same way.
        var full: Set<String> = []
        for (rec, install) in due {
            let device = devices.first { $0.udid == install.udid }
            let blocker: DeviceErrorKind? = device == nil ? .unreachable : device?.blocker
            if let blocker {
                history.markDeviceAttempt(id: rec.id, udid: install.udid, errorKind: blocker, at: now)
            } else if install.pending == true, full.contains(install.udid) {
                history.markDeviceAttempt(id: rec.id, udid: install.udid, errorKind: .appLimit, at: now)
                continue
            } else if !FileManager.default.fileExists(atPath: rec.sourcePath) {
                history.markDeviceAttempt(id: rec.id, udid: install.udid, errorKind: .other, at: now)
            } else {
                let result = await run(rec, udid: install.udid, deviceName: device?.name ?? install.deviceName,
                                       onLine: { _ in }, now: now)
                if result.errorKind == .appLimit { full.insert(install.udid) }
            }
            notifyIfNeeded(recordId: rec.id, udid: install.udid, now: now)
        }
    }

    /// Install now, whether or not it's due: the sheet's Install button and
    /// Reinstall Now.
    func installNow(_ record: ConversionRecord, udid: String, deviceName: String,
                    onLine: @escaping (String) -> Void = { _ in }) async -> InstallResult {
        await run(record, udid: udid, deviceName: deviceName, onLine: onLine, now: Date())
    }

    /// The devices for the sheet.
    func listDevices() async -> DeviceList {
        await exclusive { await cli.listDevices() }
    }

    private func run(_ record: ConversionRecord, udid: String, deviceName: String,
                     onLine: @escaping (String) -> Void, now: Date) async -> InstallResult {
        // A device build needs Xcode, which a temporary extension was
        // converted without. What's on the device stays as it was.
        guard record.temporary != true else {
            return .failed(.build, "\(record.resolvedAppName) was converted without Xcode, and putting it on an iPhone or iPad needs Xcode.")
        }
        let key = Self.key(record: record.id, udid: udid)
        busy.insert(key)
        defer { busy.remove(key) }
        let result = await exclusive { await cli.install(record, udid, onLine) }
        if result.ok {
            history.upsertDeviceInstall(id: record.id, DeviceInstall(
                udid: udid,
                deviceName: result.device?.name ?? deviceName,
                version: result.version ?? record.version ?? "",
                signedAt: now,
                // An unreadable profile is treated as a free team's, so it's
                // re-signed too early rather than too late.
                expiresAt: result.profileExpires ?? now.addingTimeInterval(7 * 24 * 3600),
                account: result.account ?? .free,
                lastAttempt: now))
        } else {
            // A first install that failed leaves nothing to keep current.
            history.markDeviceAttempt(id: record.id, udid: udid, errorKind: result.errorKind ?? .other, at: now)
        }
        return result
    }

    private func exclusive<T>(_ op: () async -> T) async -> T {
        while cliBusy { try? await Task.sleep(nanoseconds: 500_000_000) }
        cliBusy = true
        defer { cliBusy = false }
        return await op()
    }

    // MARK: - Notifications

    private func notifiedKey(_ recordId: ConversionRecord.ID, _ udid: String) -> String {
        "deviceNotified.\(udid).\(recordId.uuidString)"
    }

    private func notifyIfNeeded(recordId: ConversionRecord.ID, udid: String, now: Date) {
        guard let rec = history.records.first(where: { $0.id == recordId }),
              let install = rec.deviceInstalls?.first(where: { $0.udid == udid }),
              let kind = install.lastErrorKind else { return }
        let key = notifiedKey(recordId, udid)
        guard DevicePolicy.shouldNotify(install, lastNotified: defaults.object(forKey: key) as? Date, now: now)
        else { return }
        defaults.set(now, forKey: key)
        let (title, body) = Self.message(kind, app: rec.resolvedAppName, device: install.deviceName,
                                         firstInstall: install.pending == true)
        notify(title, body, key)
    }

    static func message(_ kind: DeviceErrorKind, app: String, device: String,
                        firstInstall: Bool = false) -> (String, String) {
        let failed = firstInstall ? "Couldn't install \(app) on \(device)" : "Couldn't update \(app) on \(device)"
        switch kind {
        case .locked:
            return ("\(app) stops working on \(device) soon",
                    "Unlock \(device) so Viaduct can renew it.")
        case .unreachable:
            return ("\(app) stops working on \(device) soon",
                    "Connect \(device) to this Mac, or put it on the same Wi-Fi, so Viaduct can renew it.")
        case .developerModeOff:
            return (failed, "Turn on Developer Mode on \(device) in Settings › Privacy & Security.")
        case .appLimit:
            return (failed, "A free Apple account allows 3 of these apps on a device. Delete one from \(device), then try again.")
        case .signing:
            return (failed, "Sign in to your Apple account in Xcode › Settings › Accounts, then choose Reinstall Now in Viaduct.")
        case .build, .other:
            return (failed, "Open Viaduct and choose Reinstall Now to try again.")
        }
    }

    nonisolated static func postNotification(title: String, body: String, id: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}
