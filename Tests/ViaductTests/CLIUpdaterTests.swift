import CryptoKit
import XCTest
@testable import Viaduct

/// Serves canned registry documents and tarballs to the updater's session.
private final class StubRegistry: URLProtocol {
    static var responses: [String: (status: Int, body: Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let (status, body) = Self.responses[url.absoluteString] ?? (404, Data())
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class LogBox { var lines: [String] = [] }

final class CLIUpdaterTests: XCTestCase {
    private var root: URL!
    private var updater: CLIUpdater!
    private var cli: URL { root.appendingPathComponent("Viaduct/cli", isDirectory: true) }

    override func setUp() {
        root = TempDir.make()
        StubRegistry.responses = [:]
        updater = makeUpdater()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        StubRegistry.responses = [:]
    }

    private func makeUpdater(pack: URL? = nil) -> CLIUpdater {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubRegistry.self]
        return CLIUpdater(cliDir: cli, session: URLSession(configuration: config), pack: pack)
    }

    func testOnlyThisPackageAtTheLatestVersionCountsAsCurrent() {
        XCTAssertFalse(CLIUpdater.needsInstall(installedPackage: "@wodiom/viaduct", installedVersion: "3.0.0", latest: "3.0.0"))
        XCTAssertFalse(CLIUpdater.needsInstall(installedPackage: "@wodiom/viaduct", installedVersion: "3.1.0", latest: "3.0.0"))
        XCTAssertTrue(CLIUpdater.needsInstall(installedPackage: "@wodiom/viaduct", installedVersion: "3.0.0", latest: "3.0.1"))
        // 1.5's package, whatever its version.
        XCTAssertTrue(CLIUpdater.needsInstall(installedPackage: "@magicelk235/viaduct", installedVersion: "2.1.0", latest: "3.0.0"))
        XCTAssertTrue(CLIUpdater.needsInstall(installedPackage: "@magicelk235/viaduct", installedVersion: "9.0.0", latest: "3.0.0"))
        XCTAssertTrue(CLIUpdater.needsInstall(installedPackage: nil, installedVersion: "3.0.0", latest: "3.0.0"))
        XCTAssertTrue(CLIUpdater.needsInstall(installedPackage: "@wodiom/viaduct", installedVersion: nil, latest: "3.0.0"))
    }

    func testFirstInstallFetchesTheWodiomPackage() async throws {
        try publish("@wodiom/viaduct", latest: "3.0.0", ["3.0.0": viaduct("3.0.0")])
        let log = try await update()
        XCTAssertEqual(updater.installedVersion, "3.0.0")
        XCTAssertEqual(updater.installedPackage, "@wodiom/viaduct")
        XCTAssertTrue(exists(cli.appendingPathComponent("dist/cli.js")))
        XCTAssertTrue(log.contains("Installed 3.0.0."))
        XCTAssertFalse(exists(stagingDir))
    }

    /// What an update from 1.5 finds: `@magicelk235/viaduct` 2.x with its
    /// engines in node_modules. It's replaced whole, engines included.
    func testA15InstallWithItsEnginesIsReplaced() async throws {
        try write(cli, [
            "package.json": #"{"name":"@magicelk235/viaduct","version":"2.1.0","optionalDependencies":{"@magicelk235/aqueduct":"^1.18.2"}}"#,
            "version.txt": "2.1.0",
            "dist/cli.js": "old",
            "dist/engines/aqueduct/package.json": #"{"version":"1.18.2"}"#,
            "node_modules/@magicelk235/aqueduct/package.json": #"{"version":"1.18.5"}"#,
            "node_modules/@magicelk235/lavaduct/package.json": #"{"version":"0.1.6"}"#,
        ])
        try publish("@wodiom/viaduct", latest: "3.0.0", ["3.0.0": viaduct("3.0.0")])
        let available = try await updater.updateAvailable()
        XCTAssertTrue(available)
        let log = try await update()
        XCTAssertEqual(updater.installedVersion, "3.0.0")
        XCTAssertEqual(updater.installedPackage, "@wodiom/viaduct")
        XCTAssertFalse(exists(cli.appendingPathComponent("node_modules")))
        XCTAssertFalse(exists(cli.appendingPathComponent("dist/engines")))
        XCTAssertEqual(try String(contentsOf: cli.appendingPathComponent("dist/cli.js")), "new")
        XCTAssertTrue(log.contains("Updated to 3.0.0."))
        let stillAvailable = try await updater.updateAvailable()
        XCTAssertFalse(stillAvailable)
    }

    func testACurrentInstallDownloadsNothing() async throws {
        try write(cli, ["package.json": #"{"name":"@wodiom/viaduct","version":"3.0.0"}"#,
                        "version.txt": "3.0.0", "dist/cli.js": "current"])
        try publish("@wodiom/viaduct", latest: "3.0.0", ["3.0.0": viaduct("3.0.0")])
        StubRegistry.responses = StubRegistry.responses.filter { !$0.key.hasSuffix(".tgz") }   // a download would 404
        let available = try await updater.updateAvailable()
        XCTAssertFalse(available)
        let log = try await update()
        XCTAssertTrue(log.contains("Already up to date (3.0.0)."))
        XCTAssertEqual(try String(contentsOf: cli.appendingPathComponent("dist/cli.js")), "current")
    }

    func testATamperedTarballLeavesTheInstallAlone() async throws {
        try write(cli, ["package.json": #"{"name":"@magicelk235/viaduct","version":"2.1.0"}"#,
                        "version.txt": "2.1.0", "dist/cli.js": "old"])
        try publish("@wodiom/viaduct", latest: "3.0.0", ["3.0.0": viaduct("3.0.0")], corrupt: ["3.0.0"])
        do { _ = try await update(); XCTFail("installed a tarball that failed its integrity check") } catch {}
        XCTAssertEqual(updater.installedVersion, "2.1.0")
        XCTAssertEqual(try String(contentsOf: cli.appendingPathComponent("dist/cli.js")), "old")
    }

    func testATarballOfAnotherPackageIsRefused() async throws {
        try publish("@wodiom/viaduct", latest: "3.0.0", ["3.0.0": viaduct("3.0.0", name: "@magicelk235/viaduct")])
        do { _ = try await update(); XCTFail("installed another package") } catch {}
        XCTAssertFalse(updater.isInstalled)
    }

    /// VIADUCT_CLI_PACK: a local `npm pack` tarball, no registry involved.
    func testALocalPackInstallsWithoutTheRegistry() async throws {
        try write(cli, ["package.json": #"{"name":"@magicelk235/viaduct","version":"2.1.0"}"#,
                        "version.txt": "2.1.0", "dist/cli.js": "old",
                        "node_modules/@magicelk235/aqueduct/package.json": #"{"version":"1.18.5"}"#])
        let pack = root.appendingPathComponent("wodiom-viaduct-3.0.0.tgz")
        try viaduct("3.0.0").write(to: pack)
        updater = makeUpdater(pack: pack)
        let latest = try await updater.latestVersion()
        XCTAssertEqual(latest, "3.0.0")
        let available = try await updater.updateAvailable()
        XCTAssertTrue(available)
        _ = try await update()
        XCTAssertEqual(updater.installedVersion, "3.0.0")
        XCTAssertEqual(updater.installedPackage, "@wodiom/viaduct")
        XCTAssertFalse(exists(cli.appendingPathComponent("node_modules")))
    }

    func testIntegrityAndSemver() throws {
        XCTAssertTrue(CLIUpdater.semverLess("2.9.9", "3.0.0"))
        XCTAssertFalse(CLIUpdater.semverLess("3.0.0", "3.0.0"))
        XCTAssertTrue(CLIUpdater.semverLess("3.0.0-beta.1", "3.0.1"))
        let file = root.appendingPathComponent("x"); try Data("abc".utf8).write(to: file)
        let good = "sha512-" + Data(SHA512.hash(data: Data("abc".utf8))).base64EncodedString()
        XCTAssertNoThrow(try CLIUpdater.verifyIntegrity(fileAt: file, expected: good))
        XCTAssertThrowsError(try CLIUpdater.verifyIntegrity(fileAt: file, expected: "sha1-abc"))
    }

    // MARK: - Fixtures

    private var stagingDir: URL { cli.deletingLastPathComponent().appendingPathComponent("cli.new") }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Runs an update and returns its log lines once they've all reached main.
    private func update() async throws -> [String] {
        let box = LogBox()
        try await updater.update(rawLog: { box.lines.append($0) })
        await MainActor.run {}
        return box.lines
    }

    private func write(_ dir: URL, _ files: [String: String]) throws {
        for (path, contents) in files {
            let file = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }
    }

    /// An npm-style tarball: `files` under a top-level `package/`.
    private func tarball(_ files: [String: String]) throws -> Data {
        let dir = TempDir.make()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(dir.appendingPathComponent("package"), files)
        let out = dir.appendingPathComponent("pkg.tgz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["czf", out.path, "-C", dir.path, "package"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        return try Data(contentsOf: out)
    }

    private func viaduct(_ version: String, name: String = "@wodiom/viaduct") throws -> Data {
        try tarball([
            "package.json": #"{"name":"\#(name)","version":"\#(version)"}"#,
            "dist/cli.js": "new",
        ])
    }

    /// Puts `name` on the stub registry with these versions' tarballs. A
    /// version in `corrupt` gets an integrity that doesn't match its tarball.
    private func publish(_ name: String, latest: String, _ versions: [String: Data],
                         corrupt: Set<String> = []) throws {
        var records: [String: Any] = [:]
        for (version, tgz) in versions {
            let url = "https://registry.test/\(name)/-/\(version).tgz"
            StubRegistry.responses[url] = (200, tgz)
            let hashed = corrupt.contains(version) ? Data("tampered".utf8) : tgz
            records[version] = ["dist": ["tarball": url,
                                         "integrity": "sha512-" + Data(SHA512.hash(data: hashed)).base64EncodedString()]]
        }
        let doc: [String: Any] = ["dist-tags": ["latest": latest], "versions": records]
        let encoded = name.replacingOccurrences(of: "/", with: "%2F")
        StubRegistry.responses["https://registry.npmjs.org/\(encoded)"] =
            (200, try JSONSerialization.data(withJSONObject: doc))
    }
}
