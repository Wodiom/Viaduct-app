import XCTest
@testable import Viaduct

@MainActor
final class IssueReportTests: XCTestCase {
    /// The issue form's fields, by query parameter.
    private func items(_ url: URL) -> [String: String] {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
    }

    private func section(_ report: ProblemReport, _ heading: String) -> String? {
        report.sections.first { $0.heading == heading }?.text
    }

    func test_failureReportCarriesTheCLIAndXcodeAndNoBrowserPicker() {
        let report = IssueReport.conversionFailure(extensionName: "Dark Reader", version: "4.9", storeId: nil, summary: nil,
                                                   log: ["✗ boom"], cliVersion: "3.0.0")
        XCTAssertEqual(report.kind, .conversionFailure)
        XCTAssertEqual(report.log, ["✗ boom"])
        XCTAssertTrue(section(report, "Versions")!.hasSuffix(" · CLI 3.0.0"))
        let os = section(report, "OS & Xcode version")!
        XCTAssertTrue(os.hasPrefix("macOS ")); XCTAssertTrue(os.contains("Xcode"))
        XCTAssertFalse(report.preview.contains("Firefox"))
        XCTAssertFalse(report.preview.contains("persist"))
    }

    func test_whatViaductSaidIsItsOwnSection() {
        let report = IssueReport.conversionFailure(extensionName: "Nope", version: nil, storeId: "abc", summary: "Couldn't download it.",
                                                   log: [], cliVersion: "3.0.0")
        XCTAssertEqual(section(report, "Viaduct said"), "Couldn't download it.")
        XCTAssertFalse(section(report, "Versions")!.contains("Couldn't download"))
        XCTAssertEqual(report.sections.map(\.heading), ["Extension", "Viaduct said", "Versions", "OS & Xcode version"])
    }

    func test_reportNamesTheExtensionEvenBeforeAnythingWasDownloaded() {
        XCTAssertEqual(IssueReport.extensionName(manifestName: "Dark Reader", appName: "dark", inputPath: "/x/y.crx"), "Dark Reader")
        XCTAssertEqual(IssueReport.extensionName(manifestName: nil, appName: "Nope", inputPath: ""), "Nope")
        XCTAssertEqual(IssueReport.extensionName(manifestName: nil, appName: "", inputPath: "/tmp/JSON Formatter.crx"), "JSON Formatter")
        XCTAssertEqual(IssueReport.extensionName(manifestName: nil, appName: "", inputPath: ""), "Unknown extension")
    }

    func test_fallbackLinkOpensAViaductAppIssueThatFitsGitHub() {
        let log = (0..<500).map { "line \($0) " + String(repeating: "x", count: 100) }
        let report = IssueReport.conversionFailure(extensionName: "Dark Reader", version: nil, storeId: nil, summary: nil,
                                                   log: log, cliVersion: "3.0.0")
        let url = report.fallbackURL(description: "It hangs at signing")
        XCTAssertTrue(url.absoluteString.hasPrefix("https://github.com/magicelk235/viaduct-app/issues/new?"))
        XCTAssertLessThanOrEqual(url.absoluteString.count, ProblemReport.urlBudget)
        let q = items(url)
        XCTAssertEqual(q["title"], "Conversion failed: Dark Reader")
        XCTAssertTrue(q["body"]!.hasPrefix("### What happened\n\nIt hangs at signing\n\n### Extension"))
        XCTAssertTrue(q["body"]!.hasSuffix(log.last! + "\n```"))
    }

    func test_fallbackLinkKeepsPlusSigns() {
        let report = IssueReport.general(cliVersion: "3.0.0", lastError: nil)
        XCTAssertEqual(items(report.fallbackURL(description: "C++ page"))["title"], "C++ page")
    }

    func test_brokenExtensionReport() {
        let report = IssueReport.convertedButBroken(extensionName: "Dark Reader", version: "4.9", storeId: nil, cliVersion: "3.0.0")
        XCTAssertEqual(report.title, "Dark Reader doesn't work in Safari")
        XCTAssertEqual(report.sections.map(\.heading), ["Extension", "Steps to reproduce", "Safari & OS version"])
        XCTAssertTrue(section(report, "Steps to reproduce")!.contains("(CLI 3.0.0)\n2. Turned it on in Safari"))
        XCTAssertTrue(section(report, "Safari & OS version")!.hasPrefix("Safari "))
    }

    func test_generalReportIsTitledByWhatTheUserWrote() {
        let report = IssueReport.general(cliVersion: "3.0.0", lastError: "Signing failed")
        XCTAssertEqual(report.title(describing: "  Settings won't open\nmore detail"), "Settings won't open")
        XCTAssertEqual(report.title(describing: ""), "Problem report")
        XCTAssertEqual(section(report, "Last error"), "Signing failed")
        XCTAssertTrue(items(report.fallbackURL(description: "Settings won't open"))["body"]!
            .hasPrefix("### What happened\n\nSettings won't open\n\n"))
    }

    func test_generalReportCarriesTheVersions() {
        let report = IssueReport.general(cliVersion: "3.0.0", lastError: nil)
        XCTAssertEqual(report.sections.map(\.heading), ["Versions"])
        XCTAssertTrue(section(report, "Versions")!.contains(" · CLI 3.0.0\nmacOS "))
        XCTAssertTrue(section(report, "Versions")!.contains(", Safari "))
    }

    // MARK: - Privacy and size

    func test_homeFolderNeverReachesThePublicReport() {
        let home = NSHomeDirectory()
        let report = IssueReport.conversionFailure(
            extensionName: "Dark Reader", version: nil, storeId: nil, summary: "Couldn't read \(home)/Downloads/x.zip",
            log: ["✗ \(home)/Library/Viaduct/out failed", "other user /Users/alice/x", "shared /Users/Shared/y"],
            cliVersion: "3.0.0")
        let everything = report.preview + items(report.fallbackURL(description: "")).values.joined()
        XCTAssertFalse(everything.contains(home))
        XCTAssertFalse(everything.contains("alice"))
        XCTAssertTrue(report.log[0].contains("~/Library/Viaduct/out"))
        XCTAssertTrue(report.log[2].contains("/Users/Shared/y"))
    }

    func test_longLogsKeepTheNewestLinesWithinTheRelayLimits() {
        let log = (0..<3_000).map { "line \($0) " + String(repeating: "é", count: 2_000) }
        let report = ProblemReport(kind: .conversionFailure, title: "t", sections: [], log: log)
        XCTAssertEqual(report.log.last?.hasPrefix("line 2999 "), true)
        XCTAssertTrue(report.log.allSatisfy { $0.utf16.count <= ProblemReport.maxLogLine })
        XCTAssertLessThanOrEqual(report.log.reduce(0) { $0 + $1.utf8.count + 1 }, ProblemReport.logBudget)
    }

    func test_clipNeverSplitsACharacter() {
        XCTAssertEqual(ProblemReport.clip("ab👍🏽c", 3), "ab")
        XCTAssertEqual(ProblemReport.clip("short", 10), "short")
    }

    // MARK: - Relay answers

    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    func test_relayAnswers() throws {
        XCTAssertNoThrow(try ReportClient.outcome(status: 201, body: json(["number": 3])))
        XCTAssertThrowsError(try ReportClient.outcome(status: 429, body: json(["error": "Too many reports."]))) {
            XCTAssertEqual($0 as? ReportError, .rejected("Too many reports."))
        }
        XCTAssertThrowsError(try ReportClient.outcome(status: 503, body: json(["error": "Off."]))) {
            XCTAssertEqual($0 as? ReportError, .rejected("Off."))
        }
        // GitHub down behind the relay, or a proxy's HTML page: the user gets the GitHub link.
        XCTAssertThrowsError(try ReportClient.outcome(status: 502, body: json(["error": "Couldn't reach GitHub."]))) {
            XCTAssertEqual($0 as? ReportError, .unreachable)
        }
        XCTAssertThrowsError(try ReportClient.outcome(status: 200, body: Data("<html>".utf8))) {
            XCTAssertEqual($0 as? ReportError, .unreachable)
        }
        // An old relay's answer, a link with no number, isn't a filed report.
        XCTAssertThrowsError(try ReportClient.outcome(status: 201, body: json(["url": "https://github.com/o/r/issues/3"]))) {
            XCTAssertEqual($0 as? ReportError, .unreachable)
        }
    }

    func test_sendPostsTheWodiomRelayPayload() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RelayStub.self]
        let report = IssueReport.conversionFailure(extensionName: "Dark Reader", version: nil, storeId: nil, summary: nil,
                                                   log: ["✗ boom"], cliVersion: "3.0.0")
        try await ReportClient(session: URLSession(configuration: config))
            .send(report, description: "  It hangs  ", email: " a@b.co ")

        let request = try XCTUnwrap(RelayStub.lastRequest)
        XCTAssertEqual(request.url, URL(string: "https://report.wodiom.com/"))
        XCTAssertEqual(request.httpMethod, "POST")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(RelayStub.lastBody)) as? [String: Any])
        XCTAssertEqual(body["product"] as? String, "viaduct")
        XCTAssertEqual(body["productVersion"] as? String,
                       Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        XCTAssertTrue((body["macos"] as? String)?.hasPrefix("macOS ") == true)
        XCTAssertEqual(body["kind"] as? String, "conversion-failure")
        XCTAssertEqual(body["title"] as? String, "Conversion failed: Dark Reader")
        XCTAssertEqual(body["description"] as? String, "It hangs")
        XCTAssertEqual(body["email"] as? String, "a@b.co")
        XCTAssertEqual(body["log"] as? [String], ["✗ boom"])
        let first = try XCTUnwrap((body["sections"] as? [[String: Any]])?.first)
        XCTAssertEqual(first["heading"] as? String, "Extension")
        XCTAssertEqual(first["code"] as? Bool, false)
    }
}

/// Answers every request the way the relay files a report, keeping the last one.
private final class RelayStub: URLProtocol {
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var lastBody: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        // URLSession hands a protocol the body as a stream, not httpBody.
        Self.lastBody = request.httpBody ?? request.httpBodyStream.map { stream in
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"number":7}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
