import SwiftUI
import AppKit
import ServiceManagement
import Combine
import UserNotifications

/// Turns on macOS native window tabbing so Cmd+T / the tab bar work. SwiftUI
/// leaves `allowsAutomaticWindowTabbing` off by default, which disables Cmd+T.
/// Also owns the quit policy: quitting a window retreats to the menu bar.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the menu-bar "Quit Viaduct" so terminate actually terminates.
    /// Static: SwiftUI wraps the adaptor delegate in its own NSApp.delegate,
    /// so instance access via `NSApp.delegate as? AppDelegate` can fail.
    static var allowRealQuit = false

    /// True when this process is only hosting the unit tests.
    static let isHostingTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
    }()

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
    }

    /// Launch work lives here, not on the window: the app often starts with no
    /// window at all (at login, or relaunched after quitting to the menu bar),
    /// and the background timers and store-page handler are needed either way.
    func applicationDidFinishLaunching(_ notification: Notification) {
        // A test run launches the app only to host the tests. Bootstrapping
        // would check the license, fetch from npm and register the login
        // item, reaching the network and changing the real app's settings.
        // With no launch answer the window just shows LaunchGateView.
        guard !Self.isHostingTests else { return }
        #if DEBUG
        // A screenshot tour (VIADUCT_UI_TOUR) stands in for the launch work.
        if UITour.start() { return }
        #endif
        ViaductApp.bootstrap()
    }

    /// Cmd+Q / Quit from a window doesn't kill the process — it closes the
    /// windows and drops the Dock icon, leaving the menu-bar item (and the
    /// background timers) alive. Real quit is in the menu-bar menu.
    /// Logout/shutdown/restart still terminate normally, or the app would
    /// block the whole logout.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.allowRealQuit { return .terminateNow }
        if let why = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue,
           [UInt32(kAELogOut), UInt32(kAEReallyLogOut),
            UInt32(kAERestart), UInt32(kAEShowRestartDialog),
            UInt32(kAEShutDown), UInt32(kAEShowShutdownDialog)].contains(why) {
            return .terminateNow
        }
        for w in sender.windows where w.styleMask.contains(.titled) { w.close() }
        sender.setActivationPolicy(.accessory)
        return .terminateCancel
    }

    /// Reopen (Dock-less app launched again from Finder/Spotlight): come back
    /// as a regular app; AppKit/SwiftUI restores the window on the default path.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        sender.setActivationPolicy(.regular)
        return true
    }

    /// viaduct:// URLs land here, NOT on SwiftUI's .onOpenURL: that modifier
    /// lives on the window's view, so after quit-to-menubar (window closed,
    /// process alive) it never fires and store installs would hang.
    /// URLs arriving before the app wires up `openURLHandler` are buffered.
    /// The handler also gets whether Viaduct's Safari extension sent the link.
    static var openURLHandler: ((URL, Bool) -> Void)? {
        didSet {
            guard openURLHandler != nil else { return }
            let queued = pendingURLs
            pendingURLs.removeAll()
            queued.forEach { openURLHandler?($0.url, $0.fromExtension) }
        }
    }
    private static var pendingURLs: [(url: URL, fromExtension: Bool)] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        // Checked now: the sender is still running only until it hears back.
        let fromExtension = LinkSender.currentEventIsFromExtension()
        for url in urls {
            DistributedNotificationCenter.default().postNotificationName(
                LinkSender.received, object: url.absoluteString, userInfo: nil, deliverImmediately: true)
            if let handler = Self.openURLHandler {
                handler(url, fromExtension)
            } else {
                Self.pendingURLs.append((url, fromExtension))
            }
        }
    }
}

/// Where the executable starts. launchd runs the agent from this same binary
/// with `--agent`; it has to branch off before SwiftUI creates the app object.
@main
@MainActor
enum Launch {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains(AgentMode.flag) { AgentMode.run() }
        #if DEBUG
        if let index = arguments.firstIndex(of: Probe.flag) { Probe.run(Array(arguments[(index + 1)...])) }
        #endif
        ViaductApp.main()
    }
}

struct ViaductApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var vm = ConverterViewModel.shared
    @StateObject private var license = LicenseManager.shared

    #if DEBUG
    init() {
        // A screenshot tour's made-up state has to be in place before the
        // view model above first reads its history from defaults.
        UITour.prepare()
    }
    #endif

    /// Menu-bar glyph: the bundled brand mark (icon.png), rendered as a template
    /// so macOS tints it to the menu-bar's adaptive light/dark color. Falls back
    /// to a system symbol if missing.
    static let menubarIcon: NSImage = {
        // icon.png is what's bundled (project.yml). The old code asked for
        // icon.svg — never bundled, and NSImage can't reliably render SVG — so
        // it always fell through to the arrows symbol. isTemplate below renders
        // it as an adaptive monochrome menu-bar mark.
        let img = Bundle.main.url(forResource: "icon", withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(systemSymbolName: "arrow.triangle.2.circlepath",
                       accessibilityDescription: "Viaduct")!
        img.size = NSSize(width: 18 * (img.size.width / max(img.size.height, 1)),
                          height: 18)   // fit menu-bar height, keep aspect
        img.isTemplate = true
        return img
    }()

    var body: some Scene {
        // Single window (not WindowGroup) — one app window, no Cmd+N duplicates.
        Window("Viaduct", id: "main") {
            Group {
                // Freemium: the app is usable without a license (2 free
                // conversions). Only block on the brief launch license check,
                // not on a key being activated later; the paywall is presented
                // in-flow when the free quota runs out.
                if license.hasLaunchAnswer {
                    RootView(vm: vm)
                } else {
                    LaunchGateView()
                }
            }
            // If the Xcode gate is up, a finished download / component install /
            // toolchain switch usually happens while the user is away in the App
            // Store or Xcode. Re-diagnose on focus so the card clears itself.
            .onReceive(NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification)) { _ in
                vm.recheckXcode()
            }
            // Pre-convert warning: no Apple account in Xcode means ad-hoc
            // signing, which Safari disables on every quit. "Convert Anyway" is
            // a one-time pass, so the next conversion asks again; silencing it
            // for good is a deliberate trip to Settings → Warnings. Every button
            // leaves the flow in a terminal state — a store-page progress card
            // polling us must never be left spinning on an abandoned conversion.
            .alert(vm.adhocDespiteAccount ? "Xcode hasn't issued a signing certificate"
                                          : "No Apple account in Xcode",
                   isPresented: $vm.showAdhocWarning) {
                Button("Convert Anyway") { vm.convertIgnoringSigning() }
                Button("Open Xcode") {
                    // Whichever Xcode this Mac actually has — an Xcode beta on a
                    // macOS beta is often the only one installed.
                    if let app = CLIRunner.installedXcodeApp() {
                        NSWorkspace.shared.open(app)
                    }
                    vm.needsAppleAccount = true
                    vm.failureSummary = vm.adhocDespiteAccount
                        ? "In Xcode: Settings → Accounts, select your Apple ID, click Manage Certificates, click +, and choose Apple Development. Then install again."
                        : "Sign into Xcode (Settings → Accounts) with any free Apple ID, then install again."
                    vm.phase = .failed
                }
                Button("Cancel", role: .cancel) {
                    vm.failureSummary = "Install cancelled."
                    vm.phase = .failed
                }
            } message: {
                // Two different failures wear the same symptom. Telling someone who
                // already signed in to go sign in is the fastest way to lose them.
                Text(vm.adhocDespiteAccount ? """
                Without a signing certificate, Safari turns this extension off \
                every time it quits.

                In Xcode: Settings → Accounts → Manage Certificates → + → \
                Apple Development. Then convert again.
                """ : """
                Without one, Safari turns this extension off every time it quits.

                Sign into Xcode → Settings → Accounts with any free Apple ID, \
                then convert again.
                """)
            }
            // Paywall: shown when the free conversions run out, and from the
            // menu bar. It closes once a key makes Viaduct unlimited.
            .sheet(isPresented: $vm.showPaywall) {
                ActivationView(license: license, extensionCount: vm.history.records.count) { vm.showPaywall = false }
                    .onChange(of: license.isUnlimited) { unlimited in
                        if unlimited { vm.showPaywall = false }
                    }
            }
            // Brand teal as the app-wide accent for in-app SwiftUI controls.
            .tint(Theme.Colors.primary)
            // Follow the system appearance (light OR dark). Chrome is neutral and
            // adaptive; the brand teal accent reads on both — the Apple model.
        }
        .windowResizability(.contentMinSize)
        .commands {

            ChromeImportCommands()
            // Settings lives in an AppKit window (see SettingsWindowController),
            // so ⌘, has to be wired to it by hand.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { SettingsWindowController.show(vm: vm) }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }

        // Always present: quitting a window only retreats the app here (the
        // process stays alive so its background timers keep firing).
        // Real quit lives in this menu.
        MenuBarExtra {
            StatusMenu(vm: vm)
        } label: {
            MenuBarLabel()
        }
    }

    /// Everything the app needs running whether or not a window is open.
    /// Called once, from `applicationDidFinishLaunching`.
    @MainActor
    static func bootstrap() {
        let vm = ConverterViewModel.shared
        // Set before launch finishes, so a click on a notification that
        // launched the app still gets routed.
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
        LicenseManager.shared.bootstrap()
        vm.onLaunch()
        // Starts Sparkle's background checks. It also needs to know when the
        // CLI is busy so an update never relaunches us mid-xcodebuild.
        Updater.shared.isBusy = { [weak vm] in vm?.isBusy ?? false }
        InstallProgressBridge.shared.start()
        InstallProgressBridge.shared.snapshot = { [weak vm] queryId in
            ViaductApp.progressSnapshot(vm, queryId: queryId)
        }
        AppDelegate.openURLHandler = { handleOpenURL($0, fromExtension: $1, vm: vm) }
        // Extensions uninstalled in Safari a week ago go now, then once a day.
        let history = vm.history
        history.removeExpiredRemovals(now: Date())
        removalSweep = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in
            Task { @MainActor in history.removeExpiredRemovals(now: Date()) }
        }
    }

    /// The daily check for extensions removed in Safari a week ago.
    @MainActor private static var removalSweep: Timer?

    /// A link from the store page's buttons (Viaduct's Safari extension) runs
    /// straight away. Any web page or app can open a viaduct:// link too, so
    /// those ask first.
    private static func handleOpenURL(_ url: URL, fromExtension: Bool, vm: ConverterViewModel) {
        // Only opens a window, so it doesn't ask first.
        if let tab = SettingsTab(link: url) {
            SettingsWindowController.show(tab, vm: vm)
            return
        }
        guard let request = StoreRequest(url: url) else { return }
        if fromExtension {
            perform(request, fromStorePage: true, vm: vm)
            return
        }
        let name: String?
        switch request.action {
        case .install(let linkName): name = linkName
        case .remove:
            // Nothing to remove, nothing to ask.
            guard let installed = vm.history.installedName(storeId: request.storeId) else { return }
            name = installed
        }
        StoreLinkPrompt.shared.ask(request, name: name) { perform(request, fromStorePage: false, vm: vm) }
    }

    private static func perform(_ request: StoreRequest, fromStorePage: Bool, vm: ConverterViewModel) {
        switch request.action {
        case .install(let name):
            // Uninstalled in Safari this week: the agent adds the same one
            // back, and the page shows it installing until then.
            if vm.history.restoreRemoved(storeId: request.storeId) {
                NoXcodeState.shared.refreshStatus()
                return
            }
            let bridge = InstallProgressBridge.shared
            // Starting a store install resets the flow, which would wipe the
            // conversion or batch already running (and record its app under
            // this one's name). Show what's running instead, and tell this
            // page so its card ends rather than waiting on someone else's run.
            guard !vm.isRunning, !ConversionQueue.shared.isRunning,
                  !bridge.downloading,
                  OfficialVersionPrompt.shared.question == nil,
                  StoreLinkPrompt.shared.question == nil else {
                bridge.refuse(storeId: request.storeId)
                MainWindow.show()
                return
            }
            bridge.begin(storeId: request.storeId)
            // The store URL is /detail/NAME/ID, and `name` is that NAME, so the
            // app isn't named after the random-looking ID when the manifest
            // name is an __MSG_ i18n key.
            let start = {
                // The store page renders the progress bar (via
                // InstallProgressBridge), so keep the app out of the user's
                // way instead of coming forward. A link from anywhere else
                // has no such page and keeps the window it asked in.
                if fromStorePage { NSApp.hide(nil) }
                vm.resetUserFlow()
                bridge.downloading = true
                bridge.advance(to: .downloading)
                downloadAndConvert(extensionId: request.storeId, displayName: name, vm: vm)
            }
            OfficialVersionPrompt.shared.checkBeforeStoreInstall(chromeId: request.storeId, convert: start)
        case .remove:
            // Store-page Remove: delete every install of this CWS id. Headless
            // like install; the page confirms the result by re-polling
            // installed state.
            vm.history.removeByStoreId(request.storeId)
        }
    }

    /// The state dict the store-page extension polls for; rendered as the
    /// install bar on the Chrome Web Store page. `queryId` is the page's store
    /// id: it gets progress only for the store install the app is running,
    /// plus whether that CWS id is installed (drives the Add/Remove button).
    @MainActor
    private static func progressSnapshot(_ vm: ConverterViewModel?, queryId: String?) -> [String: Any] {
        let bridge = InstallProgressBridge.shared
        let current = bridge.install.flatMap { install in
            install.isCurrent(inputPath: vm?.options.inputPath ?? "",
                              asking: OfficialVersionPrompt.shared.question != nil) ? install : nil
        }
        var dict: [String: Any]
        let answer = InstallProgressBridge.answer(to: queryId, current: current, refused: bridge.refused)
        switch answer {
        case .snapshot:
            dict = baseSnapshot(vm)
        case .idle:
            dict = ["state": "idle"]
        case .refused:
            dict = ["state": "failed", "message": "Viaduct is busy with another install. Try again when it's done."]
        }
        if let queryId, let vm {
            dict = storeReply(dict, answer: answer, waitingForAgent: waitingForAgent(storeId: queryId, history: vm.history))
        }
        // Only added when asked: this snapshot is broadcast on an unauthenticated
        // bus, so we never volunteer the user's full installed set — just a
        // yes/no for the single id they queried.
        if let queryId {
            dict["forId"] = queryId
            dict["installed"] = vm?.history.isInstalled(storeId: queryId) ?? false
        }
        return dict
    }

    /// Whether the temporary extension of this store id is still waiting for
    /// the agent to add it to Safari. Nil when there's no such extension, or
    /// it was uninstalled in Safari and isn't being added.
    @MainActor
    private static func waitingForAgent(storeId: String, history: ConversionHistory) -> Bool? {
        guard let record = history.records.first(where: { $0.storeId == storeId && $0.temporary == true }),
              history.isPresent(record) else { return nil }
        let state = NoXcodeState.shared
        state.refreshStatus()
        guard !state.removed.contains(record.id) else { return nil }
        let since = max(record.date, TemporaryExtensions.shared.restoredAt[record.id] ?? .distantPast)
        return state.waitsForAgent(record.id, since: since)
    }

    /// The store page's reply for an extension installed without Xcode,
    /// which isn't in Safari until the agent adds it. Until then the page
    /// shows the install step, then that it's done. `waitingForAgent` is nil
    /// for any other extension, and a run still going keeps its own reply.
    static func storeReply(_ reply: [String: Any], answer: InstallProgressBridge.Answer,
                           waitingForAgent: Bool?) -> [String: Any] {
        let runGoing = answer == .snapshot && ["active", "failed"].contains(reply["state"] as? String)
        guard let waitingForAgent, !runGoing else { return reply }
        guard waitingForAgent else { return ["state": "done"] }
        let step = ConvertPhase.installing
        return ["state": "active", "fraction": step.fraction, "title": step.title, "subtitle": step.subtitle]
    }

    @MainActor
    private static func baseSnapshot(_ vm: ConverterViewModel?) -> [String: Any] {
        guard let vm else { return ["state": "idle"] }
        if vm.showPaywall {
            // Reason kept generic on purpose: this snapshot is broadcast on a
            // system-wide DistributedNotificationCenter (unauthenticated — any
            // local process can read it), so it must never leak license/trial
            // state. The full reason shows only in the app window.
            return ["state": "failed", "message": "Open Viaduct to continue."]
        }
        if vm.showAdhocWarning || vm.hostAppWarning != nil || OfficialVersionPrompt.shared.question != nil {
            return ["state": "active", "fraction": 0.04,
                    "title": "Needs your answer",
                    "subtitle": "Open Viaduct to continue"]
        }
        switch vm.phase {
        case .failed:
            return ["state": "failed",
                    "message": vm.failureSummary ?? "Conversion failed. Open Viaduct for details."]
        case .finishing, .done:
            if vm.phase == .finishing, NSApp.isHidden {
                // Headless (store-page install, app hidden): the in-app orbit
                // animation that normally fires this after its last absorption
                // may be paused, so nudge it. Never fires while the window is
                // visible — the animation gets to finish on screen.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { vm.completeFinishing() }
            }
            return ["state": "done"]
        case .idle:
            // The engine downloads on first launch, and a store-page install can
            // land in the middle of it. Say so, otherwise the page's bar drops
            // back to idle and the install looks like it never started.
            if vm.cliInstalling {
                return ["state": "active", "fraction": 0.03,
                        "title": "Getting Viaduct ready",
                        "subtitle": "Installing the converter engine"]
            }
            if InstallProgressBridge.shared.downloading {
                return ["state": "active", "fraction": 0.06,
                        "title": "Downloading from Chrome Web Store",
                        "subtitle": "This usually takes a few seconds"]
            }
            return ["state": "idle"]
        default:
            return ["state": "active", "fraction": vm.phase.fraction,
                    "title": vm.phase.title,
                    "subtitle": vm.phase.subtitle]
        }
    }

    private static func downloadAndConvert(extensionId: String, displayName: String?, vm: ConverterViewModel) {
        Task {
            do {
                let downloaded = try await ChromeStore.downloadCRX(id: extensionId)
                // Settings saved by the same extension in a browser on this Mac
                // come along.
                let carried = await Task.detached(priority: .userInitiated) {
                    SettingsCarryOver.apply(to: downloaded, chromeId: extensionId, profile: nil,
                                            name: displayName ?? extensionId)
                }.value
                let finalURL = carried.url
                let settingsNote = carried.note
                await MainActor.run {
                    // Download over — never leave the flag stuck on a flow that
                    // stops before the convert phases start (e.g. ad-hoc alert).
                    InstallProgressBridge.shared.downloading = false
                    vm.resetUserFlow()
                    if let settingsNote { vm.appendLog("→ \(settingsNote)") }
                    vm.selectInput(path: finalURL.path)
                    // From here the store page follows this input; if the
                    // window swaps it out, the progress is no longer the page's.
                    InstallProgressBridge.shared.advance(to: .converting(inputPath: vm.options.inputPath))
                    // Store name beats the manifest's __MSG_ key / the .crx filename.
                    if let displayName, !displayName.isEmpty {
                        vm.options.appName = displayName
                    }
                    // Stamped onto the history record so auto-update can
                    // re-download this extension by id.
                    vm.pendingStoreId = extensionId
                    vm.userConvert()
                }
            } catch {
                await MainActor.run {
                    InstallProgressBridge.shared.downloading = false
                    // What the card and its report go by: nothing downloaded,
                    // so the request is all there is to say which extension
                    // this was.
                    vm.options.appName = displayName ?? ""
                    vm.pendingStoreId = extensionId
                    vm.failureSummary = (error as? ChromeStore.DownloadError)?.errorDescription
                        ?? "Failed to download extension: \(error.localizedDescription)"
                    vm.phase = .failed
                }
            }
        }
    }
}

/// The menu-bar icon. Also where `MainWindow` gets its way to open the main
/// window when the app launched without one: the status item is on screen
/// from launch, the window may never have been.
private struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: ViaductApp.menubarIcon)
            .onAppear { MainWindow.openAction = openWindow }
    }
}

/// The menu-bar dropdown: installed extensions at a glance + quick actions.
/// Lives here so the app stays resident (and its background timers keep
/// firing) after the window is closed.
struct StatusMenu: View {
    @ObservedObject var vm: ConverterViewModel
    @ObservedObject private var history: ConversionHistory
    @ObservedObject private var license = LicenseManager.shared
    @Environment(\.openWindow) private var openWindow

    init(vm: ConverterViewModel) {
        self.vm = vm
        _history = ObservedObject(wrappedValue: vm.history)
    }

    /// Whatever goes soonest on the free plan first, then the rest.
    private var sortedRecords: [ConversionRecord] {
        history.records.sorted {
            ($0.freeRemovesAt ?? .distantFuture) < ($1.freeRemovesAt ?? .distantFuture)
        }
    }

    var body: some View {
        if history.records.isEmpty {
            Text("No extensions installed")
        } else {
            Section("Extensions") {
                ForEach(sortedRecords.prefix(8)) { rec in
                    Text(Self.menuLine(for: rec))
                }
                if history.records.count > 8 {
                    Text("…and \(history.records.count - 8) more")
                }
            }
        }

        if !license.isUnlimited {
            Divider()
            Button("Upgrade") {
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
                vm.showPaywall = true
            }
        }

        Divider()
        Button("Open Viaduct") {
            // Restore the Dock icon (quit-to-menubar drops it) and the window.
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit Viaduct") {
            AppDelegate.allowRealQuit = true
            NSApp.terminate(nil)
        }
    }

    private static func menuLine(for rec: ConversionRecord) -> String {
        if let removesAt = rec.freeRemovesAt { return removalLine(name: rec.name, removesAt: removesAt) }
        if rec.lastUpdateFailed == true { return "⚠︎ \(rec.name): update failed" }
        return rec.name
    }

    /// The menu line for an extension the free plan removes. One past its
    /// date is waiting on the next sweep, which runs once the license check
    /// has answered.
    nonisolated static func removalLine(name: String, removesAt: Date, now: Date = Date()) -> String {
        guard removesAt > now else { return "\(name): removal pending" }
        return "\(name): removed \(removesAt.formatted(.relative(presentation: .numeric)))"
    }
}

/// Brief splash while we validate a stored license on launch.
struct LaunchGateView: View {
    var body: some View {
        ZStack {
            Theme.Colors.canvas.ignoresSafeArea()
            ProgressView().controlSize(.large)
        }
        .frame(minWidth: 540, minHeight: 600)
    }
}

/// Routes between first-launch setup and the converter.
struct RootView: View {
    @ObservedObject var vm: ConverterViewModel
    @ObservedObject private var queue = ConversionQueue.shared
    @ObservedObject private var chromeImport = ChromeImport.shared
    @ObservedObject private var setup = SetupFlow.shared
    @ObservedObject private var noXcodeSetup = NoXcodeSetup.shared
    @ObservedObject private var rebuildPrompt = RebuildPrompt.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if setup.isActive {
                SetupView(vm: vm, flow: setup)
            } else {
                UserModeView(vm: vm)
            }
        }
        .onAppear {
            MainWindow.openAction = openWindow
            setup.startIfFreshInstall(history: vm.history)
            if !setup.isActive { noXcodeSetup.askForAccessibilityIfNeeded(vm: vm) }
            rebuildPrompt.checkAtLaunch(vm: vm)
            TemporaryExtensions.shared.registerAgentIfNeeded(records: vm.history.records)
            vm.checkForUpdates()
        }
        .sheet(isPresented: $queue.isPresented) {
            ConversionQueueView(queue: queue, vm: vm)
                .interactiveDismissDisabled(queue.isRunning)
        }
        .background(
            Color.clear.sheet(isPresented: $chromeImport.isPresented) {
                ChromeImportView(vm: vm) { chromeImport.isPresented = false }
            })
        .officialVersionPrompt()
        .background(Color.clear.storeLinkPrompt())
        .background(Color.clear.noXcodeSetupSheet(noXcodeSetup))
        .background(Color.clear.rebuildSheet(rebuildPrompt, vm: vm,
                                             blocked: queue.isPresented || chromeImport.isPresented
                                                 || noXcodeSetup.page != nil))
        // A batch shows it on its own sheet.
        .background(Color.clear.hostAppWarningSheet(vm: vm, blocked: queue.isPresented))
        .background(Color.clear.profilesHint(ProfilesHint.shared,
                                             blocked: queue.isPresented || setup.isActive || vm.showPaywall))
        // Its own host view: two alerts on one view can swallow each other.
        // The Firefox notice goes first; the free-plan one waits for it.
        .background(Color.clear.freePlanRemovedNotice(vm: vm,
                                                      blocked: queue.isPresented || setup.isActive
                                                          || vm.showFirefoxMovedNotice))
        .background(Color.clear.firefoxMovedNotice(vm: vm,
                                                   blocked: queue.isPresented || setup.isActive))
    }
}
