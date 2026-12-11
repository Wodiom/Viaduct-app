import Foundation
import CryptoKit

/// Installs and keeps the viaduct CLI current by pulling the published npm
/// package. npm ships a prebuilt `dist/`, so both the first install and every
/// later update are download + extract + atomic swap into Application Support
/// (where `CLIRunner` runs it from) — no build step.
///
/// The package is `@wodiom/viaduct`, which carries the Safari engine itself.
/// Viaduct 1.5 installed `@magicelk235/viaduct` 2.x there, with its engines
/// under `node_modules/`; a tree from any other package counts as out of date
/// whatever its version, and the swap replaces the whole folder.
///
/// `VIADUCT_CLI_PACK=<path to an npm pack .tgz>` in the app's environment
/// installs that tarball instead of asking npm, to try a CLI before it's
/// published.
final class CLIUpdater {
    static let shared = CLIUpdater()

    static let packageName = "@wodiom/viaduct"

    /// Where the CLI is installed: `CLIRunner.cliDir`, except in tests.
    let cliDir: URL
    private let session: URLSession
    /// A local `npm pack` tarball to install instead of npm's latest.
    private let pack: URL?

    init(cliDir: URL = CLIRunner.cliDir, session: URLSession = .shared, pack: URL? = CLIUpdater.packOverride) {
        self.cliDir = cliDir
        self.session = session
        self.pack = pack
    }

    /// The `VIADUCT_CLI_PACK` tarball, when it's set.
    static var packOverride: URL? {
        guard let path = ProcessInfo.processInfo.environment["VIADUCT_CLI_PACK"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    enum UpdateError: LocalizedError {
        case registry(String)
        case download(String)
        case extract(String)
        var errorDescription: String? {
            switch self {
            case .registry(let m): return "Registry error: \(m)"
            case .download(let m): return "Download failed: \(m)"
            case .extract(let m): return "Extract failed: \(m)"
            }
        }
    }

    /// Version of the installed CLI (the `version.txt` marker this writes), or
    /// nil when it hasn't been installed yet.
    var installedVersion: String? {
        guard let s = try? String(contentsOf: cliDir.appendingPathComponent("version.txt"),
                                  encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The npm package the installed CLI came from, read from the
    /// `package.json` the install copies in.
    var installedPackage: String? {
        Self.manifest(in: cliDir)?.name
    }

    /// Whether the CLI is on disk at all. False on a fresh install until the
    /// first fetch lands.
    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: cliDir.appendingPathComponent("dist/cli.js").path)
    }

    /// Whether the installed tree has to be replaced by `latest`: it's older,
    /// or it isn't this package at all (1.5's `@magicelk235/viaduct`).
    static func needsInstall(installedPackage: String?, installedVersion: String?, latest: String) -> Bool {
        guard let installedVersion, installedPackage == packageName else { return true }
        return semverLess(installedVersion, latest)
    }

    private struct DistTags: Decodable { let latest: String }
    private struct VersionDist: Decodable { let tarball: String; let integrity: String }
    private struct PackageDoc: Decodable {
        let distTags: DistTags
        let versions: [String: VersionRecord]
        enum CodingKeys: String, CodingKey { case distTags = "dist-tags", versions }
    }
    private struct VersionRecord: Decodable { let dist: VersionDist }

    private struct Manifest: Decodable {
        let name: String?
        let version: String?
    }

    private static func manifest(in dir: URL) -> Manifest? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("package.json")) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    /// Fetch the npm package document.
    private func fetchPackageDoc() async throws -> PackageDoc {
        // Scoped names need the "/" percent-encoded for the registry path.
        let encoded = Self.packageName.replacingOccurrences(of: "/", with: "%2F")
        let url = URL(string: "https://registry.npmjs.org/\(encoded)")!
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("ViaductApp", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.registry("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        do { return try JSONDecoder().decode(PackageDoc.self, from: data) }
        catch { throw UpdateError.registry("bad JSON: \(error.localizedDescription)") }
    }

    /// The version a local pack holds, read from its package.json.
    private func packVersion(_ pack: URL) throws -> String {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2s-pack-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let pkgDir = try unpack(pack, into: work, log: { _ in })
        guard let version = Self.manifest(in: pkgDir)?.version else {
            throw UpdateError.extract("\(pack.lastPathComponent) has no package.json version")
        }
        return version
    }

    /// Latest published CLI version string, or the local pack's.
    func latestVersion() async throws -> String {
        if let pack { return try packVersion(pack) }
        return try await fetchPackageDoc().distTags.latest
    }

    /// True if the installed CLI has to be replaced: a newer version is out,
    /// or the installed one is another package.
    func updateAvailable() async throws -> Bool {
        Self.needsInstall(installedPackage: installedPackage, installedVersion: installedVersion,
                          latest: try await latestVersion())
    }

    /// Download + extract the latest npm tarball (or the local pack) into
    /// Application Support, which is both the first install and every later
    /// update. `log` streams progress and is always invoked on the main thread
    /// so callers can mutate `@Published` state safely.
    func update(rawLog: @escaping (String) -> Void) async throws {
        // Hop every log call to main here so the inline calls below and
        // runProcess's handler share one main-thread guarantee.
        let log: (String) -> Void = { line in DispatchQueue.main.async { rawLog(line) } }
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("c2s-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let firstInstall = !isInstalled
        let current = { (latest: String) -> Bool in
            !Self.needsInstall(installedPackage: self.installedPackage,
                               installedVersion: firstInstall ? nil : self.installedVersion, latest: latest)
        }
        let pkgDir: URL
        let latest: String
        if let pack {
            log("Installing \(pack.lastPathComponent)")
            pkgDir = try unpack(pack, into: work.appendingPathComponent("viaduct"), log: log)
            guard let version = Self.manifest(in: pkgDir)?.version else {
                throw UpdateError.extract("\(pack.lastPathComponent) has no package.json version")
            }
            latest = version
            guard !current(latest) else {
                log("Already up to date (\(latest)).")
                return
            }
        } else {
            let doc = try await fetchPackageDoc()
            latest = doc.distTags.latest
            log("Latest published: \(latest)")
            guard !current(latest) else {
                log("Already up to date (\(latest)).")
                return
            }
            guard let rec = doc.versions[latest] else {
                throw UpdateError.registry("version \(latest) not in document")
            }
            pkgDir = try await fetchTarball(rec.dist, into: work.appendingPathComponent("viaduct"), log: log)
        }
        guard Self.manifest(in: pkgDir)?.name == Self.packageName else {
            throw UpdateError.extract("the tarball isn't \(Self.packageName)")
        }
        let builtDist = pkgDir.appendingPathComponent("dist")
        guard fm.fileExists(atPath: builtDist.appendingPathComponent("cli.js").path) else {
            throw UpdateError.extract("package/dist/cli.js missing in tarball")
        }

        // The tree that replaces cli/ in one swap. Gone after the swap; this
        // only clears it when something below threw.
        try fm.createDirectory(at: cliDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = cliDir.deletingLastPathComponent().appendingPathComponent("cli.new", isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try fm.copyItem(at: builtDist, to: staging.appendingPathComponent("dist"))
        try fm.copyItem(at: pkgDir.appendingPathComponent("package.json"),
                        to: staging.appendingPathComponent("package.json"))
        try latest.write(to: staging.appendingPathComponent("version.txt"), atomically: true, encoding: .utf8)

        // Atomically swap into Application Support. Whatever the old tree
        // held, 1.5's engines included, goes with it.
        log(firstInstall ? "Installing…" : "Installing update…")
        if fm.fileExists(atPath: cliDir.path) { try fm.removeItem(at: cliDir) }
        try fm.moveItem(at: staging, to: cliDir)
        log(firstInstall ? "Installed \(latest)." : "Updated to \(latest).")
    }

    /// Unpack an npm tarball into `work`. Returns its `package/` folder.
    private func unpack(_ tarball: URL, into work: URL, log: @escaping (String) -> Void) throws -> URL {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // npm tarballs unpack under a top-level `package/` dir.
        try runProcess("/usr/bin/tar", ["xzf", tarball.path, "-C", work.path], log: log)
        return work.appendingPathComponent("package")
    }

    /// Download `dist.tarball` into `work`, check it against the registry's
    /// integrity and unpack it. Returns the tarball's `package/` folder.
    private func fetchTarball(_ dist: VersionDist, into work: URL,
                              log: @escaping (String) -> Void) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        log("Downloading \(dist.tarball)…")
        guard let tarURL = URL(string: dist.tarball) else {
            throw UpdateError.download("bad tarball URL")
        }
        let (tmpFile, resp) = try await session.download(from: tarURL)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.download("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let tarball = work.appendingPathComponent("pkg.tgz")
        try fm.moveItem(at: tmpFile, to: tarball)

        // Verify the tarball against the registry's `integrity` (sha512-<base64>)
        // before touching it. npm serves package docs and tarballs from separate
        // paths; matching the hash closes tarball-swap / cache-poisoning where the
        // JSON doc is authentic but the .tgz is not. (Full-response MITM that also
        // rewrites `integrity` is out of scope — TLS is the defense there.)
        try Self.verifyIntegrity(fileAt: tarball, expected: dist.integrity)

        log("Extracting…")
        return try unpack(tarball, into: work, log: log)
    }

    // MARK: - Integrity check

    /// Throw unless the SHA-512 of `fileAt` matches npm's `sha512-<base64>` string.
    static func verifyIntegrity(fileAt url: URL, expected: String) throws {
        guard let b64 = expected.split(separator: "-", maxSplits: 1).last.map(String.init),
              expected.hasPrefix("sha512-"),
              let expectedDigest = Data(base64Encoded: b64) else {
            throw UpdateError.download("unrecognized integrity: \(expected)")
        }
        let data = try Data(contentsOf: url)   // tarball is a few hundred KB
        let actual = Data(SHA512.hash(data: data))
        guard actual == expectedDigest else {
            throw UpdateError.download("tarball integrity mismatch, refusing to install")
        }
    }

    // MARK: - Semver compare (a < b)

    static func semverLess(_ a: String, _ b: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.split(separator: "-")[0]          // drop prerelease
                .split(separator: ".")
                .map { Int($0) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    // MARK: - Process helper (synchronous, streams lines)

    private func runProcess(_ launchPath: String,
                            _ args: [String],
                            cwd: URL? = nil,
                            log: @escaping (String) -> Void) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { fh in
            let d = fh.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
                let t = String(line)
                if !t.isEmpty { log(t) }
            }
        }
        try p.run()
        p.waitUntilExit()
        handle.readabilityHandler = nil
        if p.terminationStatus != 0 {
            throw UpdateError.extract("`\(launchPath)` exited \(p.terminationStatus)")
        }
    }
}
