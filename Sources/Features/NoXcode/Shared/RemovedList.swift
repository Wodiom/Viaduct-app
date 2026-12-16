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
    /// `lastAdded` is when the agent last added each one. Without that,
    /// Safari's own `AddedDate` stands in, and with neither nothing is
    /// recorded.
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
            guard let entry = safari(id), let removedDate = entry.removedDate,
                  !list.uninstalls.contains(where: { $0.id == id }),
                  let added = lastAdded[id] ?? entry.addedDate,
                  RemovalRule.isUserRemoval(removedDate: removedDate, lastAdded: added)
            else { continue }
            list.entries.append(RemovedEntry(id: id, removedAt: now))
            list.uninstalls.append(SafariUninstall(id: id, removedDate: removedDate))
        }
        return list
    }

    /// Brings `removed.json` up to date (see `recording`) and returns it. The
    /// file is written, signed with `key`, only when something changed. A
    /// list that doesn't check out is started over. Without a key nothing is
    /// recorded: nothing could be listed in the first place.
    static func record(uninstallsOf ids: Set<UUID>, in root: URL, state: SafariExtensionState?,
                       lastAdded: [UUID: Date], key: Data?, now: Date) throws -> RemovedList {
        let url = NoXcodePaths.removed(in: root)
        let current = loadVerified(from: url, key: key) ?? RemovedList(entries: [])
        guard let key else { return current }
        let updated = current.recording(uninstallsOf: ids, in: root, state: state, lastAdded: lastAdded, now: now)
        if updated == current { return current }
        let signed = updated.signed(with: key)
        try signed.save(to: url)
        return signed
    }
}
