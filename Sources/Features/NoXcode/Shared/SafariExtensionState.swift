import CryptoKit
import Foundation

/// The key Safari files a temporary extension under: the uppercase hex
/// SHA-256 of the folder's `file://` URL. Safari resolves symlinks first
/// (`/tmp` becomes `/private/tmp`) and keeps the directory's trailing slash.
enum SafariExtensionID {
    static func of(folder: URL) -> String {
        var url = URL(fileURLWithPath: resolved(folder.standardizedFileURL.path), isDirectory: true).absoluteString
        if !url.hasSuffix("/") { url += "/" }
        return SHA256.hash(data: Data(url.utf8)).map { String(format: "%02X", $0) }.joined()
    }

    /// realpath(3) on the deepest part of `path` that exists, with the rest
    /// appended as is. URL.resolvingSymlinksInPath() won't do: it strips a
    /// leading /private again whenever the shorter path also exists.
    private static func resolved(_ path: String) -> String {
        var head = path
        var tail: [String] = []
        while head != "/" {
            if let real = realpath(head, nil) {
                defer { free(real) }
                return ([String(cString: real)] + tail.reversed()).joined(separator: "/")
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return path
    }
}

struct SafariExtensionEntry: Equatable {
    let addedDate: Date?
    /// Set once the user uninstalls the extension in Safari; the entry itself stays.
    let removedDate: Date?
}

/// What Safari's Extensions.plist says about the temporary extensions it has
/// seen, keyed by `SafariExtensionID`. Signed extensions are left out.
struct SafariExtensionState {
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari/WebExtensions/Extensions.plist")
    }

    private static let keyPrefix = "com.apple.Safari.UnpackedExtensions."
    private static let keySuffix = " (UNSIGNED)"

    let entries: [String: SafariExtensionEntry]

    init(entries: [String: SafariExtensionEntry]) {
        self.entries = entries
    }

    /// Nil when the file can't be read or isn't a dictionary plist. Without
    /// Full Disk Access the container is off limits, which lands here too.
    static func load(from url: URL) -> SafariExtensionState? {
        guard let data = try? Data(contentsOf: url),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }

        var entries: [String: SafariExtensionEntry] = [:]
        for (key, value) in root where key.hasPrefix(keyPrefix) && key.hasSuffix(keySuffix) {
            guard let fields = value as? [String: Any] else { continue }
            let id = String(key.dropFirst(keyPrefix.count).dropLast(keySuffix.count))
            entries[id] = SafariExtensionEntry(addedDate: fields["AddedDate"] as? Date,
                                               removedDate: fields["RemovedDate"] as? Date)
        }
        return SafariExtensionState(entries: entries)
    }

    func entry(for folder: URL) -> SafariExtensionEntry? {
        entries[SafariExtensionID.of(folder: folder)]
    }

    /// Whether Safari has the folder and the user hasn't uninstalled it.
    /// Entries outlive a Safari quit, so this alone doesn't mean the
    /// extension is loaded right now.
    func isInstalled(_ folder: URL) -> Bool {
        entry(for: folder).map { $0.removedDate == nil } ?? false
    }

    /// True once every folder is installed here and wasn't in `earlier`, so
    /// Safari has just taken all of them. A folder it already had can't show
    /// that: adding it again leaves its entry as it was.
    func newlyInstalled(_ folders: [URL], since earlier: SafariExtensionState) -> Bool {
        folders.allSatisfy { isInstalled($0) && !earlier.isInstalled($0) }
    }
}
