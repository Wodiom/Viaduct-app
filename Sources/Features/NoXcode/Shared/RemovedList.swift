import CryptoKit
import Foundation

/// Tells the user uninstalling an extension in Safari apart from Safari
/// dropping it on its own.
enum RemovalRule {
    /// Safari drops a temporary extension 24 hours after it's added. Whether
    /// it marks that as a removal isn't known, so a removal this close to a
    /// day after the last add counts as the expiry.
    static let expiry: TimeInterval = 24 * 60 * 60
    static let expiryMargin: TimeInterval = 15 * 60

    /// `removedDate` is Safari's `RemovedDate`, `lastAdded` the last time the
    /// extension was added. Adding clears `RemovedDate`, so one from before
    /// the last add is left over from an uninstall that add undid.
    static func isUserRemoval(removedDate: Date, lastAdded: Date) -> Bool {
        let sinceAdd = removedDate.timeIntervalSince(lastAdded)
        return sinceAdd > 0 && abs(sinceAdd - expiry) > expiryMargin
    }
}

/// One extension the user uninstalled in Safari.
struct RemovedEntry: Codable, Equatable {
    let id: UUID
    /// The agent's clock when it noticed. The app deletes the extension a
    /// week after this.
    let removedAt: Date
}

/// An uninstall already recorded, by the `RemovedDate` Safari gave it.
struct SafariUninstall: Codable, Equatable {
    let id: UUID
    let removedDate: Date

    /// The file keeps whole seconds; Safari's date has fractions.
    func matches(_ date: Date) -> Bool {
        abs(removedDate.timeIntervalSince(date)) < 1
    }
}

/// `removed.json`: the extensions the user uninstalled in Safari, which the
/// agent no longer adds back and the app deletes after a week. The agent
/// records them; the app clears them when the user restores one.
///
/// Signed with the same key as `temporary.json`, so editing the file can't
/// fake a removal or move one's week. Deleting it only gets the extensions
/// added back.
struct RemovedList: Codable, Equatable {
    /// How long an extension removed in Safari is kept for the user to
    /// restore, counted from `removedAt`. After that its files are deleted.
    static let keptFor: TimeInterval = 7 * 24 * 60 * 60

    var version = 1
    var entries: [RemovedEntry]
    /// Safari's date for every uninstall recorded, kept when a restore drops
    /// the entry. Safari keeps `RemovedDate` until the agent adds the
    /// extension back, and this stops that same uninstall being recorded
    /// again in between.
    var uninstalls: [SafariUninstall] = []
    /// HMAC-SHA256 of `signedBytes()`, in hex.
    var signature: String?

    var ids: Set<UUID> { Set(entries.map(\.id)) }

    /// The saved list, or an empty one when the file is missing or unreadable.
    static func load(from url: URL) -> RemovedList {
        NoXcodeFile.read(RemovedList.self, from: url) ?? RemovedList(entries: [])
    }

    /// The saved list if it was signed with `key`. An empty list loads
    /// anyway: it removes nothing.
    static func loadVerified(from url: URL, key: Data?) -> RemovedList? {
        let list = load(from: url)
        if list.entries.isEmpty, list.uninstalls.isEmpty { return list }
        guard let key, list.verified(with: key) else { return nil }
        return list
    }

    /// The extensions recorded as removed in the list at `url`, if it checks
    /// out against the key; none if it doesn't. The key is read only when
    /// the list has something in it.
    static func verifiedIDs(at url: URL, key: () -> Data?) -> Set<UUID> {
        let list = load(from: url)
        guard !list.entries.isEmpty, let key = key(), list.verified(with: key) else { return [] }
        return list.ids
    }

    /// Entries whose week is up at `now`.
    func expired(now: Date) -> [RemovedEntry] {
        entries.filter { $0.removedAt.addingTimeInterval(Self.keptFor) <= now }
    }

    func save(to url: URL) throws {
        try NoXcodeFile.write(self, to: url)
    }

    func signed(with key: Data) -> RemovedList {
        var list = self
        let code = HMAC<SHA256>.authenticationCode(for: signedBytes(), using: SymmetricKey(data: key))
        list.signature = Data(code).hexString
        return list
    }

    func verified(with key: Data) -> Bool {
        guard let signature, let code = Data(hexString: signature) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: signedBytes(),
                                                       using: SymmetricKey(data: key))
    }

    /// Sorted keys and entries, and dates as the file stores them, so a list
    /// signed before saving still checks out once it's been read back.
    private func signedBytes() -> Data {
        struct Signed: Encodable {
            let version: Int
            let entries: [RemovedEntry]
            let uninstalls: [SafariUninstall]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let signed = Signed(version: version,
                            entries: entries.sorted { $0.id.uuidString < $1.id.uuidString },
                            uninstalls: uninstalls.sorted { $0.id.uuidString < $1.id.uuidString })
        // UUIDs and dates always encode.
        return try! encoder.encode(signed)
    }

    /// This list brought up to date with Safari's state: the listed
    /// extensions the user uninstalled are added, and the ones they added
    /// back in Safari themselves come off. Unchanged when the state can't be
    /// read, since then nothing can be told.
    ///
    /// `lastAdded` is when the agent last added each one this Safari session.
    /// One it has no add for is left alone: Safari's `AddedDate` is the first
    /// add ever, which can't tell an uninstall from Safari's 24-hour expiry.
    func recording(uninstallsOf ids: Set<UUID>, in root: URL, state: SafariExtensionState?,
                   lastAdded: [UUID: Date], now: Date) -> RemovedList {
        guard let state else { return self }
        func safari(_ id: UUID) -> SafariExtensionEntry? {
            state.entry(for: NoXcodePaths.staged(for: id, in: root))
        }

        var list = self
        // Only adding the folder clears RemovedDate, and the agent never adds
        // a removed extension.
        list.entries.removeAll { safari($0.id).map { $0.removedDate == nil } ?? false }
        // An uninstall Safari no longer shows was undone by an add.
        list.uninstalls.removeAll { uninstall in
            safari(uninstall.id)?.removedDate.map { !uninstall.matches($0) } ?? true
        }

        let recorded = list.ids
        for id in ids where !recorded.contains(id) {
            guard let added = lastAdded[id], let removedDate = safari(id)?.removedDate,
                  !list.uninstalls.contains(where: { $0.id == id }),
                  RemovalRule.isUserRemoval(removedDate: removedDate, lastAdded: added)
            else { continue }
            list.entries.append(RemovedEntry(id: id, removedAt: now))
            list.uninstalls.append(SafariUninstall(id: id, removedDate: removedDate))
        }
        return list
    }

    /// Brings `removed.json` up to date (see `recording`) and returns it.
    /// Without a key or Safari's state nothing is recorded: without a key
    /// nothing could be listed in the first place.
    static func record(uninstallsOf ids: Set<UUID>, in root: URL, state: SafariExtensionState?,
                       lastAdded: [UUID: Date], key: Data?, now: Date) throws -> RemovedList {
        let url = NoXcodePaths.removed(in: root)
        guard let key, let state else { return loadVerified(from: url, key: key) ?? RemovedList(entries: []) }
        return try update(at: url, key: key) {
            $0 = $0.recording(uninstallsOf: ids, in: root, state: state, lastAdded: lastAdded, now: now)
        }
    }

    /// Reads the list at `url`, lets `body` change it, and saves it signed
    /// with `key` if anything changed; returns the result. A list that
    /// doesn't check out is started over.
    ///
    /// The app and the agent both change the file, so the whole read and
    /// write holds an advisory lock on `removed.json.lock` next to it, and
    /// neither can lose the other's change.
    @discardableResult
    static func update(at url: URL, key: Data, _ body: (inout RemovedList) -> Void) throws -> RemovedList {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        // Closing the file releases the lock.
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw Self.posixError() }
        }

        let current = loadVerified(from: url, key: key) ?? RemovedList(entries: [])
        var updated = current
        body(&updated)
        if updated == current { return current }
        let signed = updated.signed(with: key)
        try signed.save(to: url)
        return signed
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
