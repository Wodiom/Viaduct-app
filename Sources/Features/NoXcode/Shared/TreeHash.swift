import CryptoKit
import Foundation

/// A fingerprint of everything in an extension's `staged_extension` folder.
/// The app writes it into `temporary.json`, and the agent hashes the folder
/// again right before adding it, so a folder whose files changed since the
/// app listed it isn't loaded into Safari.
enum TreeHash {
    /// SHA-256 over every file, in order of relative path: the path, a zero
    /// byte, the file's length as 8 bytes, then the file. Folders only count
    /// through the files in them. Nil when the folder is missing or holds a
    /// symlink anywhere, since a link could point the extension at files the
    /// hash never saw.
    static func of(_ folder: String) -> String? {
        let fileManager = FileManager.default
        guard (try? fileManager.attributesOfItem(atPath: folder)[.type] as? FileAttributeType) == .typeDirectory,
              let paths = try? fileManager.subpathsOfDirectory(atPath: folder) else { return nil }

        var hasher = SHA256()
        let base = URL(fileURLWithPath: folder, isDirectory: true)
        for path in paths.sorted() {
            let url = base.appendingPathComponent(path)
            // Finder adds these to any folder the user opens; Safari ignores them.
            if url.lastPathComponent == ".DS_Store" { continue }
            // attributesOfItem doesn't follow a symlink, so this sees the link itself.
            guard let type = try? fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else {
                return nil
            }
            switch type {
            case .typeDirectory:
                continue
            case .typeRegular:
                guard let contents = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                hasher.update(data: Data(path.utf8))
                hasher.update(data: Data([0]))
                withUnsafeBytes(of: UInt64(contents.count).bigEndian) { hasher.update(bufferPointer: $0) }
                hasher.update(data: contents)
            default:
                return nil
            }
        }
        return Data(hasher.finalize()).hexString
    }
}
