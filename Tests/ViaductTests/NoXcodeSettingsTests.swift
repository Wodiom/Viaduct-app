import XCTest
@testable import Viaduct

final class NoXcodeSettingsTests: XCTestCase {
    private let lastRun = Date(timeIntervalSince1970: 1_800_000_000)

    private func status(_ result: AgentStatus.Result, error: String? = nil) -> AgentStatus {
        AgentStatus(lastRun: lastRun, result: result, error: error, missing: [])
    }

    func testErrorTextReadsAsASentence() {
        XCTAssertEqual(NoXcodeSettings.errorText(step: "accessibility"),
                       "Viaduct needs Accessibility access to load your extensions.")
        XCTAssertEqual(NoXcodeSettings.errorText(step: "postEvents"),
                       "Viaduct can only control Safari. Remove Safari from its apps, then add Viaduct again and pick Override System Protections.")
        // Safari quitting mid-run isn't a failure; the next launch runs again.
        XCTAssertNil(NoXcodeSettings.errorText(step: "safariQuit"))
        XCTAssertEqual(NoXcodeSettings.errorText(step: "busy"),
                       "Safari went to the background before Viaduct finished. It tries again the next time Safari is in front.")
        XCTAssertEqual(NoXcodeSettings.errorText(step: "list"),
                       "Viaduct's list of extensions was changed outside the app. Convert them again to load them.")
        for step in ["closeSettings", "chooseFolders", "verify", nil] {
            XCTAssertEqual(NoXcodeSettings.errorText(step: step),
                           "Couldn't load your extensions: Safari didn't respond.")
        }
    }

    func testLoadState() {
        let earlier = lastRun.addingTimeInterval(-3600)
        XCTAssertEqual(NoXcodeSettings.loadState(status: status(.loaded), lastLoaded: earlier), .loaded(lastRun))
        XCTAssertEqual(NoXcodeSettings.loadState(status: status(.needsUser), lastLoaded: earlier), .needsPassword)
        XCTAssertEqual(NoXcodeSettings.loadState(status: status(.failed, error: "add"), lastLoaded: earlier),
                       .failed("Couldn't load your extensions: Safari didn't respond."))
        XCTAssertEqual(NoXcodeSettings.loadState(status: status(.failed, error: "safariQuit"), lastLoaded: earlier),
                       .loaded(earlier))
        XCTAssertEqual(NoXcodeSettings.loadState(status: status(.failed, error: "safariQuit"), lastLoaded: nil), .unknown)
        XCTAssertEqual(NoXcodeSettings.loadState(status: nil, lastLoaded: nil), .unknown)
    }

    func testLoadedTextIsRelativeForTodayAndYesterday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 12)))
        let morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 9, minute: 41)))
        let time = morning.formatted(date: .omitted, time: .shortened)

        XCTAssertEqual(NoXcodeSettings.loadedText(morning, now: now, calendar: calendar), "Loaded today at \(time)")
        XCTAssertEqual(NoXcodeSettings.loadedText(morning, now: now.addingTimeInterval(86_400), calendar: calendar),
                       "Loaded yesterday at \(time)")
        let older = now.addingTimeInterval(5 * 86_400)
        XCTAssertEqual(NoXcodeSettings.loadedText(morning, now: older, calendar: calendar),
                       "Loaded \(morning.formatted(date: .abbreviated, time: .shortened))")
    }

    func testReportCarriesTheAgentStatus() {
        let report = IssueReport.withoutXcode(status: status(.failed, error: "closeSettings"), cliVersion: "3.1.0")
        let section = report.sections.first { $0.heading == "Without Xcode" }
        XCTAssertNotNil(section)
        XCTAssertTrue(section?.text.contains("failed") == true)
        XCTAssertTrue(section?.text.contains("closeSettings") == true)
    }
}
