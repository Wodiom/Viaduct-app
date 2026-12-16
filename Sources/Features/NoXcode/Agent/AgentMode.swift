import AppKit
import UserNotifications

/// The agent: the same Viaduct executable, started by launchd with `--agent`
/// to add the temporary extensions back whenever Safari opens.
///
/// It never creates `NSApplication`. An app object would check this process in
/// with LaunchServices as Viaduct itself, and opening Viaduct.app would then
/// find it "running" and show no window. Being Viaduct's own executable is
/// also what lets it use the Accessibility access the user gave Viaduct.
enum AgentMode {
    static let flag = "--agent"

    static func run() -> Never {
        let controller = AgentController()
        controller.start()
        // Workspace and distributed notifications, the folder watch and the
        // main queue are all served by the main run loop. Its observers hold
        // the controller weakly, so keep it alive for as long as that runs.
        withExtendedLifetime(controller) { RunLoop.main.run() }
        exit(0)
    }
}

#if DEBUG
/// `Viaduct --probe <step> [path]` runs one `AXSafariDriver` step on the
/// live Safari, prints what happened and exits. Debug builds only. Like the
/// agent, it runs without an app object.
///
/// Unlike the agent, the probe brings Safari's Settings window forward before
/// the steps that send real input, so the input guard can pass, and gives the
/// previous app its focus back when it exits.
enum Probe {
    static let flag = "--probe"
    static let steps = ["open", "names", "add", "enterPassword", "fill-fake", "submit", "outcome", "choose", "close", "notify"]

    static func run(_ arguments: [String]) -> Never {
        guard let step = arguments.first, steps.contains(step), step != "choose" || arguments.count > 1 else {
            print("usage: Viaduct --probe \(steps.joined(separator: "|")) [path]")
            exit(2)
        }
        guard AXIsProcessTrusted() else {
            print("Viaduct needs Accessibility access. Add this binary in System Settings → Privacy & Security → Accessibility:")
            print(Bundle.main.executablePath ?? CommandLine.arguments[0])
            exit(3)
        }
        let path = arguments.count > 1 ? arguments[1] : nil
        Task { @MainActor in
            exit(await run(step, path: path))
        }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor
    private static func run(_ step: String, path: String?) async -> Int32 {
        let driver = AXSafariDriver.live()
        let previous = NSWorkspace.shared.frontmostApplication
        var broughtSafariForward = false
        var status: Int32 = 0
        do {
            switch step {
            case "open":
                let wasOpen = try await driver.openDeveloperSettings()
                print("open: Settings \(wasOpen ? "was already open" : "opened"), now on Developer")
            case "names":
                print("names: \(try await driver.temporaryExtensionNames())")
            case "add":
                broughtSafariForward = await bringSettingsForward()
                print("add: \(try await driver.pressAddTemporaryExtension())")
            case "enterPassword":
                try await driver.choosePasswordEntry()
                print("enterPassword: the password field is showing")
            case "fill-fake":
                try await driver.fillPassword("aaaa")
                print("fill-fake: the password field holds the fake password")
            case "submit":
                broughtSafariForward = await bringSettingsForward()
                print("submit: Return sent: \(try await driver.submitPassword("aaaa"))")
            case "outcome":
                // In a run, fill, submit and outcome share one driver. Here
                // fill-fake ran in an earlier process, so say it happened.
                driver.passwordFilled = true
                print("outcome: \(try await driver.unlockOutcome(waitingUpTo: 5))")
            case "choose":
                try await driver.chooseFolders([path!])
                print("choose: picked \(path!)")
            case "close":
                try await driver.closeSettings()
                print("close: no Settings window open")
            case "notify":
                let center = UNUserNotificationCenter.current()
                do {
                    let granted = try await center.requestAuthorization(options: [.alert])
                    print("notify: permission \(granted ? "granted" : "not granted")")
                } catch {
                    print("notify: permission request failed: \(error)")
                }
                let settings = await center.notificationSettings()
                print("notify: authorization status \(settings.authorizationStatus.rawValue)")
            default:
                status = 2
            }
        } catch {
            print("\(step): threw \(error)")
            status = 1
        }
        if broughtSafariForward, let previous, previous.bundleIdentifier != AXSafariDriver.safariBundleID {
            // Posted events are delivered asynchronously. Switching apps
            // straight away can hand the Return to the previous app instead.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await bringForward(previous)
        }
        return status
    }

    /// Activates Safari and raises its Settings window. True if Safari wasn't
    /// frontmost before.
    @MainActor
    private static func bringSettingsForward() async -> Bool {
        guard let safari = AXSafariDriver.runningSafari() else { return false }
        let wasFrontmost = NSWorkspace.shared.frontmostApplication == safari
        if !wasFrontmost { await bringForward(safari) }
        let element = AXSafariDriver.element(for: safari)
        if let window = AXSafariDriver.settingsWindow(in: element) {
            window.perform("AXRaise")
            window.set("AXMain", to: true as CFBoolean)
        }
        return !wasFrontmost
    }

    /// `activate` is only a request on macOS 14 and later, so fall back to
    /// making the app frontmost through accessibility.
    @MainActor
    private static func bringForward(_ app: NSRunningApplication) async {
        app.activate(options: [])
        for _ in 0..<10 where NSWorkspace.shared.frontmostApplication != app {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if NSWorkspace.shared.frontmostApplication != app {
            AXSafariDriver.element(for: app).set("AXFrontmost", to: true as CFBoolean)
        }
    }
}
#endif
