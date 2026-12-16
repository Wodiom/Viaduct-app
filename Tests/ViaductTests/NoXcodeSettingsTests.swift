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

    /// A temporary extension from the store page isn't in Safari until the
    /// agent adds it, so the page's bar stays on the install step until the
    /// agent's status or its session record has it.
    @MainActor
    func testNewTemporaryStoreExtensionReportsInstallingUntilAgentAddsIt() throws {
        let root = TempDir.make()
        let state = NoXcodeState(root: root, passwords: InMemoryPasswordStore(), defaults: TestDefaults.make(),
                                 listKeys: InMemoryListKeyStore())
        let id = UUID()
        let converted = Date(timeIntervalSince1970: 1_800_000_000)
        func reply(_ base: [String: Any], answer: InstallProgressBridge.Answer = .snapshot) -> [String: Any] {
            state.refreshStatus()
            return ViaductApp.storeReply(base, answer: answer, waitingForAgent: state.waitsForAgent(id, since: converted))
        }
        func status(_ lastRun: Date, added: [UUID]) throws {
            try AgentStatus(lastRun: lastRun, result: .loaded, error: nil, missing: [], added: added)
                .save(to: NoXcodePaths.status(in: root))
        }

        let installing = reply(["state": "done"])
        XCTAssertEqual(installing["state"] as? String, "active")
        XCTAssertEqual(installing["title"] as? String, "Installing to Safari")
        // The page asked for its own install after the app moved on.
        XCTAssertEqual(reply(["state": "idle"], answer: .idle)["state"] as? String, "active")
        // The run converting it is still going.
        XCTAssertEqual(reply(["state": "active", "title": "Unpacking extension"])["title"] as? String,
                       "Unpacking extension")

        // A run from before it was converted, and a later one that added others.
        try status(converted.addingTimeInterval(-60), added: [id])
        XCTAssertEqual(reply(["state": "done"])["state"] as? String, "active")
        try status(converted.addingTimeInterval(60), added: [UUID()])
        XCTAssertEqual(reply(["state": "done"])["state"] as? String, "active")

        try status(converted.addingTimeInterval(90), added: [id])
        XCTAssertEqual(reply(["state": "done"])["state"] as? String, "done")
        XCTAssertEqual(reply(["state": "idle"], answer: .idle)["state"] as? String, "done")

        // Restored later: the old add doesn't count, Safari's session does.
        let restored = converted.addingTimeInterval(3600)
        XCTAssertTrue(state.waitsForAgent(id, since: restored))
        try AgentSession(safariPID: 1, safariStarted: converted, addedAt: [id: restored.addingTimeInterval(5)],
                         lastAdded: [:]).save(to: NoXcodePaths.session(in: root))
        state.refreshStatus()
        XCTAssertFalse(state.waitsForAgent(id, since: restored))

        // Not a temporary extension Safari should have: the reply is the app's own.
        XCTAssertEqual(ViaductApp.storeReply(["state": "idle"], answer: .idle, waitingForAgent: nil)["state"] as? String,
                       "idle")
    }

    /// Full Disk Access comes right after Accessibility, and before the password.
    @MainActor
    func testSetupAsksForDiskAccessAfterAccessibility() {
        var accessibility = AccessibilityAccess.Grant.none
        var canReadSafari = false
        let setup = NoXcodeSetup(accessibility: { accessibility }, canReadSafariState: { canReadSafari },
                                 hasPassword: { false }, chooseNoXcode: {})
        var finished = false
        setup.begin(getXcode: {}, finished: { finished = true })
        setup.continueWithoutXcode()
        XCTAssertEqual(setup.page, .accessibility)

        accessibility = .full
        setup.accessibilityGranted()
        XCTAssertEqual(setup.page, .diskAccess)

        canReadSafari = true
        setup.diskAccessGranted()
        XCTAssertEqual(setup.page, .password)
        setup.passwordDone()
        XCTAssertTrue(finished)
        XCTAssertNil(setup.page)
    }

    @MainActor
    func testSetupSkipsDiskAccessWhenGranted() {
        var accessibility = AccessibilityAccess.Grant.none
        let setup = NoXcodeSetup(accessibility: { accessibility }, canReadSafariState: { true },
                                 hasPassword: { false }, chooseNoXcode: {})
        setup.begin(getXcode: {}, finished: {})
        setup.continueWithoutXcode()
        XCTAssertEqual(setup.page, .accessibility)
        accessibility = .full
        setup.accessibilityGranted()
        XCTAssertEqual(setup.page, .password)

        // Both already on: straight to the password.
        let ready = NoXcodeSetup(accessibility: { .full }, canReadSafariState: { true },
                                 hasPassword: { false }, chooseNoXcode: {})
        ready.begin(getXcode: {}, finished: {})
        ready.continueWithoutXcode()
        XCTAssertEqual(ready.page, .password)
    }

    /// Access turned off since setup is asked for again at launch, and the
    /// popup closes once it's back.
    @MainActor
    func testLaunchAsksAgainForLostDiskAccess() {
        var canReadSafari = false
        let setup = NoXcodeSetup(accessibility: { .full }, canReadSafariState: { canReadSafari },
                                 hasPassword: { true }, chooseNoXcode: {})
        setup.askForAccessIfNeeded(runsWithoutXcode: false)
        XCTAssertNil(setup.page)
        setup.askForAccessIfNeeded(runsWithoutXcode: true)
        XCTAssertEqual(setup.page, .diskAccess)
        canReadSafari = true
        setup.diskAccessGranted()
        XCTAssertNil(setup.page)
        XCTAssertFalse(setup.isActive)

        // Both lost: Accessibility first, then Full Disk Access.
        var accessibility = AccessibilityAccess.Grant.scoped
        canReadSafari = false
        let both = NoXcodeSetup(accessibility: { accessibility }, canReadSafariState: { canReadSafari },
                                hasPassword: { true }, chooseNoXcode: {})
        both.askForAccessIfNeeded(runsWithoutXcode: true)
        XCTAssertEqual(both.page, .accessibility)
        accessibility = .full
        both.accessibilityGranted()
        XCTAssertEqual(both.page, .diskAccess)
    }

    @MainActor
    func testSettingsShowsLostDiskAccess() {
        var canReadSafari = true
        let state = NoXcodeState(root: TempDir.make(), passwords: InMemoryPasswordStore(), defaults: TestDefaults.make(),
                                 listKeys: InMemoryListKeyStore(), canReadSafariState: { canReadSafari })
        state.refresh()
        XCTAssertFalse(state.lostDiskAccess)
        canReadSafari = false
        state.refresh()
        XCTAssertTrue(state.lostDiskAccess)
        canReadSafari = true
        state.refresh()
        XCTAssertFalse(state.lostDiskAccess)
    }

    /// Safari hasn't written its plist yet: nothing is hidden, so setup
    /// mustn't wait for a file that may never appear.
    func testMissingSafariPlistCountsAsReadable() throws {
        let root = TempDir.make()
        XCTAssertTrue(DiskAccess.canRead(root.appendingPathComponent("WebExtensions/Extensions.plist")))

        let folder = root.appendingPathComponent("Safari")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plist = folder.appendingPathComponent("Extensions.plist")
        let data = try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)
        try data.write(to: plist)
        XCTAssertTrue(DiskAccess.canRead(plist))

        // A folder Viaduct can't enter, the way Safari's container is without access.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        XCTAssertFalse(DiskAccess.canRead(plist))
        XCTAssertFalse(DiskAccess.canRead(folder.appendingPathComponent("Missing.plist")))
    }

    func testReportCarriesTheAgentStatus() {
        let report = IssueReport.withoutXcode(status: status(.failed, error: "closeSettings"), cliVersion: "3.1.0")
        let section = report.sections.first { $0.heading == "Without Xcode" }
        XCTAssertNotNil(section)
        XCTAssertTrue(section?.text.contains("failed") == true)
        XCTAssertTrue(section?.text.contains("closeSettings") == true)
    }
}
