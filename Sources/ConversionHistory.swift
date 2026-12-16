import Foundation

/// One converted extension, persisted across launches.
struct ConversionRecord: Codable, Identifiable {
    var id = UUID()
    var name: String
    var sourcePath: String
    /// The --app-name used, so a rebuild lands on the exact same .app.
    /// Optional so old records still decode; falls back to `name` when absent.
    var appName: String?
    var installedPath: String?
    var date: Date

    /// True when the build that produced this record came out ad-hoc signed —
    /// the CLI falls back to it when the team it detected can't sign, and Safari
    /// then disables the extension every time it quits. Optional so records
    /// written before the fallback existed still decode (nil → not known to be
    /// ad-hoc, which is what every team-signed record is).
    var adHoc: Bool?
    /// Whether the last Chrome Web Store update failed to rebuild. Shown in
    /// Settings; the installed version keeps working either way.
    var lastUpdateFailed: Bool?
    /// PNG of the extension's own icon, captured at conversion time. Optional
    /// so old records (and icon-less extensions) still decode.
    var iconData: Data?
    /// Chrome Web Store id for store-flow installs. Lets auto-update re-download
    /// the .crx when the store ships a new version.
    var storeId: String?
    /// Chrome extension id, whatever the source (store, a browser profile, a
    /// zip with a manifest key). `storeId` only covers store installs and also
    /// drives store auto-update, so it can't double as this. Lets Import from
    /// Chrome see an extension is already in Safari. Optional for old records.
    var chromeId: String?

    /// Upstream extension version (manifest "version") at build time. Auto-update
    /// compares the latest CWS manifest against this to decide whether to rebuild.
    /// Optional so old records still decode (nil → "unknown", adopt live version).
    var version: String?

    /// Last time auto-update polled the CWS for this record. Gates the weekly
    /// cadence: skip records checked within the last 7 days. Optional so old
    /// records decode (nil → check on next pass).
    var lastUpdateCheck: Date?

    /// When Viaduct removes this extension, for one converted on the free plan.
    /// Nil for conversions a license covers, and for anything converted before
    /// the free plan had this limit, so those stay. Adding a license clears it
    /// on every record the license covers.
    var freeRemovesAt: Date?

    /// The iPhones and iPads this extension is installed on. Optional so
    /// records saved before device installs existed still decode.
    var deviceInstalls: [DeviceInstall]?

    /// True when the extension is installed as a Safari temporary extension,
    /// which the agent adds back whenever Safari opens. Optional so records
    /// saved before temporary installs existed still decode (nil → a regular,
    /// Xcode-built install).
    var temporary: Bool?

    /// Effective app name for rebuilds.
    var resolvedAppName: String { appName ?? name }
}

// Decoding lives in an extension so the struct keeps its memberwise initializer.
extension ConversionRecord {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        sourcePath = try container.decode(String.self, forKey: .sourcePath)
        appName = try container.decodeIfPresent(String.self, forKey: .appName)
        installedPath = try container.decodeIfPresent(String.self, forKey: .installedPath)
        date = try container.decode(Date.self, forKey: .date)
        adHoc = try container.decodeIfPresent(Bool.self, forKey: .adHoc)
        lastUpdateFailed = try container.decodeIfPresent(Bool.self, forKey: .lastUpdateFailed)
        iconData = try container.decodeIfPresent(Data.self, forKey: .iconData)
        storeId = try container.decodeIfPresent(String.self, forKey: .storeId)
        chromeId = try container.decodeIfPresent(String.self, forKey: .chromeId)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        lastUpdateCheck = try container.decodeIfPresent(Date.self, forKey: .lastUpdateCheck)
        freeRemovesAt = try container.decodeIfPresent(Date.self, forKey: .freeRemovesAt)
        deviceInstalls = try container.decodeIfPresent([DeviceInstall].self, forKey: .deviceInstalls)
        temporary = try container.decodeIfPresent(Bool.self, forKey: .temporary)
    }
}

/// One saved entry of the history. Viaduct 1.5 also converted for Firefox and
/// saved those with `"browser": "firefox"`. Those add-ons live with Lavaduct
/// now: Viaduct can neither update nor remove them, so they're read as
/// nothing and left out of the list. Before the next save drops them, `load`
/// moves them to `firefoxHistoryKey`, where Lavaduct picks them up.
/// Records from before 1.5 have no browser, and all went to Safari.
private struct SavedEntry: Decodable {
    let record: ConversionRecord?

    private enum Keys: String, CodingKey { case browser }

    init(from decoder: Decoder) throws {
        let browser = try decoder.container(keyedBy: Keys.self).decodeIfPresent(String.self, forKey: .browser)
        record = browser == nil || browser == "safari" ? try ConversionRecord(from: decoder) : nil
    }
}

/// Append-only history of converted extensions, backed by UserDefaults.
/// UserDefaults JSON, fine for a list of conversions; move to a file/db only if it grows huge.
@MainActor
final class ConversionHistory: ObservableObject {
    @Published private(set) var records: [ConversionRecord] = []

    private let key = "conversionHistory"
    private let defaults: UserDefaults
    private let temporaryExtensions: TemporaryExtensions

    init(defaults: UserDefaults = .standard, temporaryExtensions: TemporaryExtensions = .shared) {
        self.defaults = defaults
        self.temporaryExtensions = temporaryExtensions
        load()
    }

    func add(name: String, sourcePath: String, appName: String, installedPath: String?,
             adHoc: Bool?, iconData: Data?, storeId: String? = nil, chromeId: String? = nil, version: String? = nil,
             freeRemovesAt: Date? = nil, id: UUID = UUID(), temporary: Bool? = nil) {
        let now = Date()
        var record = ConversionRecord(id: id, name: name, sourcePath: sourcePath,
                                      appName: appName, installedPath: installedPath,
                                      date: now, adHoc: adHoc,
                                      iconData: iconData,
                                      storeId: storeId, chromeId: chromeId ?? storeId,
                                      version: version)
        record.freeRemovesAt = freeRemovesAt
        record.temporary = temporary
        // Re-converting the same app replaces its record instead of stacking
        // duplicates. The app keeps its bundle id, so the devices it's on stay
        // with it.
        let replaced = records.filter { $0.resolvedAppName == appName }
        record.deviceInstalls = replaced.first?.deviceInstalls
        records.removeAll { $0.resolvedAppName == appName }
        records.insert(record, at: 0)
        if records.count > 200 { records.removeLast(records.count - 200) }
        save()
        // A temporary extension converted again with Xcode leaves its folder
        // and its place on the agent's list behind.
        for old in replaced where old.temporary == true && old.id != record.id {
            temporaryExtensions.rebuildSucceeded(recordID: old.id, newRecord: record, records: records)
        }
    }

    /// Free-plan extensions still waiting to be removed.
    var pendingFreeRemovals: [ConversionRecord] {
        records.filter { $0.freeRemovesAt != nil }
    }

    /// A license keeps everything: forget the free-plan removal dates.
    func keepFreeExtensions() {
        var kept = records
        var changed = false
        for i in kept.indices where kept[i].freeRemovesAt != nil {
            kept[i].freeRemovesAt = nil
            changed = true
        }
        guard changed else { return }
        records = kept
        save()
    }

    /// Remove the free-plan extensions whose time is up, and return them.
    func removeExpiredFreeExtensions(now: Date) -> [ConversionRecord] {
        let due = records.filter { ($0.freeRemovesAt ?? .distantFuture) <= now }
        due.forEach(remove)
        return due
    }

    /// Remove the extensions the user uninstalled in Safari a week ago or
    /// more, and return them. They go like any other removal; nothing about
    /// the free plan changes.
    @discardableResult
    func removeExpiredRemovals(now: Date) -> [ConversionRecord] {
        let expired = temporaryExtensions.expiredRemovals(now: now)
        guard !expired.isEmpty else { return [] }
        let due = records.filter { expired.contains($0.id) }
        // Removing the records takes them off temporary.json; only then can
        // their removal be forgotten.
        due.forEach(remove)
        temporaryExtensions.forgetRemovals(expired)
        return due
    }

    /// Put back an extension the user uninstalled in Safari: the agent adds
    /// the same record's folder again. Not a conversion.
    func restore(_ record: ConversionRecord) {
        temporaryExtensions.restore(id: record.id, records: records)
    }

    /// The store page's Add for an extension the user uninstalled in Safari
    /// restores it rather than converting it again. True if there was one.
    func restoreRemoved(storeId: String) -> Bool {
        let candidates = records.filter { $0.storeId == storeId && $0.temporary == true && isPresent($0) }
        guard !candidates.isEmpty else { return false }
        let removed = temporaryExtensions.removedIDs()
        guard let record = candidates.first(where: { removed.contains($0.id) }) else { return false }
        restore(record)
        return true
    }

    /// Stamp a record after a successful auto-update: new upstream version built.
    /// Also stamps the update-check timestamp.
    /// `build` is nil for an extension converted without Xcode, which isn't
    /// signed at all.
    func markUpdated(id: ConversionRecord.ID, version: String, installedPath: String?,
                     build: SigningAccount.Build?) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].version = version
        if let build { records[i].adHoc = build.adHoc }
        records[i].lastUpdateCheck = Date()
        records[i].lastUpdateFailed = false
        if let p = installedPath { records[i].installedPath = p }
        save()
    }

    /// Record that we polled the CWS for this extension (whether or not the
    /// version changed). Drives the weekly poll cadence.
    func stampUpdateCheck(id: ConversionRecord.ID) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].lastUpdateCheck = Date()
        save()
    }

    /// The store had a new version but rebuilding it failed.
    func markUpdateFailed(id: ConversionRecord.ID) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].lastUpdateFailed = true
        save()
    }

    /// Point a record at a fresh source copy (an update re-downloaded it).
    func updateSource(id: ConversionRecord.ID, path: String) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].sourcePath = path
        save()
    }

    /// Save an install that went through on a device, replacing the earlier
    /// one there.
    func upsertDeviceInstall(id: ConversionRecord.ID, _ install: DeviceInstall) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        var installs = records[i].deviceInstalls ?? []
        if let j = installs.firstIndex(where: { $0.udid == install.udid }) {
            installs[j] = install
        } else {
            installs.append(install)
        }
        records[i].deviceInstalls = installs
        save()
    }

    /// An install on a device that didn't go through. What's on the device
    /// stays as it was.
    func markDeviceAttempt(id: ConversionRecord.ID, udid: String, errorKind: DeviceErrorKind, at date: Date) {
        guard let i = records.firstIndex(where: { $0.id == id }),
              let j = records[i].deviceInstalls?.firstIndex(where: { $0.udid == udid }) else { return }
        records[i].deviceInstalls?[j].lastAttempt = date
        records[i].deviceInstalls?[j].lastErrorKind = errorKind
        save()
    }

    /// Stop keeping the extension current on a device. The app on the device
    /// is left alone.
    func forgetDevice(id: ConversionRecord.ID, udid: String) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].deviceInstalls?.removeAll { $0.udid == udid }
        if records[i].deviceInstalls?.isEmpty == true { records[i].deviceInstalls = nil }
        save()
    }

    func clear() { records.removeAll(); save() }

    /// Drop records whose .app the user deleted in Finder, and clean their
    /// archived sources, so auto-update won't rebuild them.
    func pruneDeleted() {
        drop(records.filter { !isPresent($0) && $0.installedPath != nil })
    }

    /// Remove an extension for good: delete its .app, then drop the record
    /// and its archived source, so auto-update can't rebuild it.
    func remove(_ record: ConversionRecord) {
        // Best-effort: a stale .app left on disk is harmless.
        if let p = record.installedPath { try? FileManager.default.removeItem(atPath: p) }
        drop([record])
    }

    /// Drop records and delete their archived sources, except a source another
    /// record still uses. A temporary extension's folder goes too, and the
    /// agent stops adding it back once it's off the list.
    private func drop(_ gone: [ConversionRecord]) {
        guard !gone.isEmpty else { return }
        let ids = Set(gone.map(\.id))
        records.removeAll { ids.contains($0.id) }
        let inUse = Set(records.map(\.sourcePath))
        for path in Set(gone.map(\.sourcePath)) where !inUse.contains(path) {
            try? FileManager.default.removeItem(atPath: path)
        }
        save()
        let temporary = gone.filter { $0.temporary == true }
        guard !temporary.isEmpty else { return }
        for record in temporary { temporaryExtensions.removeFolder(for: record.id) }
        temporaryExtensions.sync(records: records)
        // Off the list now, so a removal recorded for them can go too.
        temporaryExtensions.forgetRemovals(Set(temporary.map(\.id)))
    }

    /// Whether a record's .app is still on disk.
    func isPresent(_ rec: ConversionRecord) -> Bool {
        rec.installedPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
    }

    /// True if a store extension (by CWS id) is installed. Drives the store
    /// page's Remove-vs-Add button. One the user uninstalled in Safari isn't.
    func isInstalled(storeId: String) -> Bool {
        isInstalled { $0.storeId == storeId }
    }

    /// The name of a conversion of this CWS id: what `removeByStoreId` would
    /// remove, named for asking first. Nil when it would remove nothing.
    func installedName(storeId: String) -> String? {
        records.first { $0.storeId == storeId }?.name
    }

    /// Same check keyed on the Chrome id, for sources that didn't come from
    /// the store (Edge/Opera profiles, unpacked folders).
    func isInstalled(chromeId: String) -> Bool {
        isInstalled { ($0.chromeId ?? $0.storeId) == chromeId }
    }

    /// Whether a record `matches` picks is on disk and, if it's a temporary
    /// extension, not uninstalled in Safari. The removal list is read only
    /// when a temporary record is in question.
    private func isInstalled(where matches: (ConversionRecord) -> Bool) -> Bool {
        let present = records.filter { matches($0) && isPresent($0) }
        guard present.contains(where: { $0.temporary == true }) else { return !present.isEmpty }
        let removed = temporaryExtensions.removedIDs()
        return present.contains { !removed.contains($0.id) }
    }

    /// Remove every install of a CWS store id (the store-page Remove).
    @discardableResult
    func removeByStoreId(_ storeId: String) -> Bool {
        let matches = records.filter { $0.storeId == storeId }
        for rec in matches { remove(rec) }
        return !matches.isEmpty
    }

    /// Where the Firefox records 1.5 saved go, as the raw JSON 1.5 wrote, for
    /// Lavaduct to bring over with the add-ons persist keeps.
    static let firefoxHistoryKey = "firefoxHistory"

    private func load() {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([SavedEntry].self, from: data)
        else { return }
        records = decoded.compactMap(\.record)
        if records.count < decoded.count { keepFirefoxRecords(from: data) }
    }

    /// Adds the Firefox entries in `data` to the ones already kept for Lavaduct.
    private func keepFirefoxRecords(from data: Data) {
        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        let firefox = entries.filter { $0["browser"] as? String == "firefox" }
        guard !firefox.isEmpty else { return }
        let kept = defaults.data(forKey: Self.firefoxHistoryKey)
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [[String: Any]] } ?? []
        let keptIds = Set(kept.compactMap { $0["id"] as? String })
        let merged = kept + firefox.filter { !keptIds.contains($0["id"] as? String ?? "") }
        if let out = try? JSONSerialization.data(withJSONObject: merged) {
            defaults.set(out, forKey: Self.firefoxHistoryKey)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: key)
        }
    }
}
