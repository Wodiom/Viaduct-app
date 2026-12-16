import Foundation
import ServiceManagement

/// The agent's login item behind a protocol, so tests can stand in a fake.
protocol AgentService: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

/// The agent's login item: Viaduct's own executable, run by launchd with
/// `--agent`, that adds the temporary extensions back whenever Safari opens.
final class ViaductAgentService: AgentService {
    static let plistName = "com.magicelk235.viaduct.agent.plist"

    private let service = SMAppService.agent(plistName: plistName)

    var status: SMAppService.Status { service.status }

    /// launchd keeps the plist and the binary it loaded at registration, and
    /// registering a service that's already enabled can throw and leave that
    /// old copy running. Unregistering first means an updated app always
    /// loads its own agent.
    func register() throws {
        if service.status == .enabled { try service.unregister() }
        try service.register()
    }

    func unregister() throws { try service.unregister() }
}

/// Keeps what the agent works from in step with the history: the list of
/// extensions it adds back (`temporary.json`), the folders those extensions
/// load from, and its registration as a login item. The agent runs only while
/// there's something on the list.
@MainActor
final class TemporaryExtensions: ObservableObject {
    static let shared = TemporaryExtensions(
        root: NoXcodePaths.root,
        agent: ViaductAgentService(),
        passwords: KeychainPasswordStore.live(),
        listKeys: KeychainListKeyStore.live(),
        defaults: .standard,
        appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "")

    /// The app build the agent was last registered from. launchd keeps what it
    /// read at registration, so an updated app registers the agent again.
    static let registeredBuildKey = "agentRegisteredBuild"

    private let root: URL
    private let agent: AgentService
    private let passwords: PasswordStore
    private let listKeys: ListKeyStore
    private let defaults: UserDefaults
    private let appBuild: String

    /// When each extension was last restored in this launch. The store page
    /// waits for an add the agent made after this, not an older one.
    private(set) var restoredAt: [UUID: Date] = [:]

    init(root: URL, agent: AgentService, passwords: PasswordStore, listKeys: ListKeyStore, defaults: UserDefaults,
         appBuild: String) {
        self.root = root
        self.agent = agent
        self.passwords = passwords
        self.listKeys = listKeys
        self.defaults = defaults
        self.appBuild = appBuild
    }

    /// This record's temporary extension. Converting it again replaces what's
    /// inside but keeps the folder, so Safari keeps the extension's ID and data.
    func folder(for id: UUID) -> URL {
        NoXcodePaths.folder(for: id, in: root)
    }

    /// The folder Safari loads for this record, the same as `folder(for:)`.
    func staged(for id: UUID) -> URL {
        NoXcodePaths.staged(for: id, in: root)
    }

    /// The CLI's output folder for a conversion of this record, emptied of
    /// anything an interrupted run left there.
    func prepareStaging(for id: UUID) -> URL {
        let staging = NoXcodePaths.staging(for: id, in: root)
        try? FileManager.default.removeItem(at: staging)
        return staging
    }

    /// Ends a conversion `prepareStaging(for:)` started. When it worked, the
    /// `staged_extension` the CLI wrote replaces what's in `folder(for:)`, at
    /// the same path. Either way the staging folder goes, so nothing but the
    /// extensions themselves sits in `Temporary/`.
    func finishStaging(for id: UUID, succeeded: Bool) throws {
        let fileManager = FileManager.default
        let staging = NoXcodePaths.staging(for: id, in: root)
        defer { try? fileManager.removeItem(at: staging) }
        guard succeeded else { return }
        let output = staging.appendingPathComponent("staged_extension", isDirectory: true)
        let folder = folder(for: id)
        if fileManager.fileExists(atPath: folder.path) {
            // Swapped in one step, so the agent never finds the folder missing.
            _ = try fileManager.replaceItemAt(folder, withItemAt: output)
        } else {
            try fileManager.moveItem(at: output, to: folder)
        }
    }

    /// Clears the staging folder of a conversion that was cancelled.
    func discardStaging(for id: UUID) {
        try? FileManager.default.removeItem(at: NoXcodePaths.staging(for: id, in: root))
    }

    /// Lists every temporary record whose staged extension is on disk, then
    /// registers the agent when the list has something on it and unregisters
    /// it when it doesn't. Safe to call as often as the history changes: the
    /// file is written only when the list changed, since the agent watches it.
    ///
    /// Each entry carries a hash of its folder, and the list is signed with
    /// the key in the keychain, made here the first time there's something to
    /// sign. The agent won't load a list or folder that doesn't match.
    ///
    /// Extensions the user uninstalled in Safari (`removed.json`) stay off
    /// the list, so the agent doesn't add them back.
    func sync(records: [ConversionRecord]) {
        let temporary = records.filter { $0.temporary == true }
        let removed: Set<UUID> = temporary.isEmpty ? [] : removedIDs()
        let entries = temporary.compactMap { record -> TemporaryEntry? in
            guard !removed.contains(record.id) else { return nil }
            let staged = NoXcodePaths.staged(for: record.id, in: root).path
            guard FileManager.default.fileExists(atPath: staged) else { return nil }
            return TemporaryEntry(id: record.id, name: record.name, path: staged, treeHash: TreeHash.of(staged))
        }
        var list = TemporaryList(extensions: entries)
        if !entries.isEmpty {
            do {
                list = list.signed(with: try listKeys.readOrCreate())
            } catch {
                // Written unsigned, the agent reports the list as changed
                // instead of loading it.
                NSLog("Viaduct: couldn't save the extension list key: %@", error.localizedDescription)
            }
        }
        let url = NoXcodePaths.list(in: root)
        // A missing file loads as an empty list, so an empty history writes nothing.
        if TemporaryList.load(from: url) != list {
            do {
                try list.save(to: url)
            } catch {
                NSLog("Viaduct: couldn't write the temporary extension list: %@", error.localizedDescription)
            }
        }

        if entries.isEmpty {
            unregisterAgent()
        } else {
            registerAgent()
        }
    }

    /// At launch: puts the agent back if it was removed from Login Items, or
    /// registers it again for a new build. Skips the folder hashing `sync`
    /// does, which can take a while for big extensions.
    func registerAgentIfNeeded(records: [ConversionRecord]) {
        guard records.contains(where: { $0.temporary == true }) else { return }
        registerAgent()
    }

    /// Deletes the folder the CLI wrote for this record.
    func removeFolder(for id: UUID) {
        try? FileManager.default.removeItem(at: folder(for: id))
    }

    /// The records the user uninstalled in Safari. A removal list that
    /// doesn't check out removes nothing.
    func removedIDs() -> Set<UUID> {
        RemovedList.verifiedIDs(at: NoXcodePaths.removed(in: root), key: listKeys.read)
    }

    /// Puts an extension the user uninstalled in Safari back on the list, and
    /// asks the agent to add it now. Safari's record of the uninstall stays
    /// in `removed.json` (see `RemovedList.uninstalls`), so the agent doesn't
    /// take it for a new one before it has added the extension again.
    /// Nothing changes for one that isn't removed, apart from the sync.
    func restore(id: UUID, records: [ConversionRecord]) {
        let url = NoXcodePaths.removed(in: root)
        var restored = false
        if RemovedList.load(from: url).ids.contains(id), let key = listKeys.read() {
            do {
                try RemovedList.update(at: url, key: key) { list in
                    restored = list.ids.contains(id)
                    list.entries.removeAll { $0.id == id }
                }
            } catch {
                NSLog("Viaduct: couldn't restore the extension: %@", error.localizedDescription)
            }
        }
        sync(records: records)
        guard restored else { return }
        restoredAt[id] = Date()
        do {
            try Data().write(to: NoXcodePaths.retry(in: root))
        } catch {
            NSLog("Viaduct: couldn't ask the agent to run: %@", error.localizedDescription)
        }
    }

    /// The extensions removed in Safari a week ago or more. Only a list that
    /// checks out counts: one that doesn't deletes nothing.
    func expiredRemovals(now: Date) -> Set<UUID> {
        let url = NoXcodePaths.removed(in: root)
        // Nothing due, so no need for the key.
        guard !RemovedList.load(from: url).expired(now: now).isEmpty,
              let list = RemovedList.loadVerified(from: url, key: listKeys.read()) else { return [] }
        return Set(list.expired(now: now).map(\.id))
    }

    /// Deletes these extensions' folders and drops them from the removal
    /// list. They must be off `temporary.json` first: while one is still
    /// listed, the agent would take it for a fresh uninstall and record it
    /// again.
    func forgetRemovals(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids { removeFolder(for: id) }
        let url = NoXcodePaths.removed(in: root)
        let recorded = RemovedList.load(from: url)
        guard recorded.entries.contains(where: { ids.contains($0.id) })
                || recorded.uninstalls.contains(where: { ids.contains($0.id) }),
              let key = listKeys.read() else { return }
        do {
            try RemovedList.update(at: url, key: key) { list in
                list.entries.removeAll { ids.contains($0.id) }
                // The folder is gone for good, and the id with it.
                list.uninstalls.removeAll { ids.contains($0.id) }
            }
        } catch {
            NSLog("Viaduct: couldn't update the removed extensions: %@", error.localizedDescription)
        }
    }

    /// Records the agent skipped on its last run because their folder was
    /// gone, less any converted again since.
    func needsReconversion(_ status: AgentStatus) -> Set<UUID> {
        Set(status.missing.filter { !FileManager.default.fileExists(atPath: staged(for: $0).path) })
    }

    /// A temporary extension was converted again with Xcode, and `newRecord`
    /// replaced its record in `records`. Its folder goes, and once no
    /// temporary extension is left the Mac is done running without Xcode.
    func rebuildSucceeded(recordID: UUID, newRecord: ConversionRecord, records: [ConversionRecord]) {
        // Converting again without Xcode keeps the record and its folder.
        guard newRecord.temporary != true else { return }
        removeFolder(for: recordID)
        sync(records: records)
        if !records.contains(where: { $0.temporary == true }) {
            finishedWithoutXcode()
        }
    }

    /// The user has Xcode now and the extensions are rebuilt as regular ones:
    /// forget the Mac password, stop the agent, and convert with Xcode from
    /// now on.
    func finishedWithoutXcode() {
        passwords.delete()
        unregisterAgent()
        defaults.set(false, forKey: ConverterViewModel.noXcodeChosenKey)
    }

    private func registerAgent() {
        let registered = agent.status == .enabled || agent.status == .requiresApproval
        guard !registered || defaults.string(forKey: Self.registeredBuildKey) != appBuild else { return }
        do {
            try agent.register()
            defaults.set(appBuild, forKey: Self.registeredBuildKey)
        } catch {
            NSLog("Viaduct: couldn't register the agent: %@", error.localizedDescription)
        }
    }

    private func unregisterAgent() {
        defaults.removeObject(forKey: Self.registeredBuildKey)
        guard agent.status == .enabled || agent.status == .requiresApproval else { return }
        do {
            try agent.unregister()
        } catch {
            NSLog("Viaduct: couldn't unregister the agent: %@", error.localizedDescription)
        }
    }
}
