import SwiftUI
import AppKit
import ServiceManagement
import Combine

@MainActor
final class ConverterViewModel: ObservableObject {
    @Published var options = ConvertOptions()
    @Published var logLines: [String] = []
    @Published var isRunning = false

    @Published var updateChecking = false
    @Published var updateAvailable = false
    @Published var installedVersion: String = "not installed"

    /// True while the CLI is being fetched from npm because none is installed.
    /// The engine isn't shipped in the .app, so on a first launch (or after
    /// someone clears Application Support) this is the one wait the user can't
    /// skip — it has to be visible instead of looking like a dead button.
    @Published var cliInstalling = false

    /// Why the first install failed, if it did — almost always no network.
    @Published var cliInstallError: String?

    // User-mode flow
    @Published var phase: ConvertPhase = .idle
    @Published var installedAppPath: String? = nil
    @Published var failureSummary: String? = nil
    @Published var extInfo: ExtensionInfo? = nil
    @Published var inspecting = false
    /// Highest real track phase reached this run — survives the flip to `.failed`
    /// so the failure card can name the step that broke.
    @Published var lastReachedTrackPhase: ConvertPhase? = nil
    /// Set when the picked extension can't work in Safari: by the check that
    /// runs as soon as it's picked, or read off a conversion the CLI refused.
    @Published var compatibility: CompatibilityVerdict?
    /// The check for the picked extension, running or done, with the path it
    /// checks. Its task returns the analyzer's report.
    private var compatibilityCheck: (path: String, task: Task<Data?, Never>)?

    /// True when the conversion that just finished came out ad-hoc signed. The
    /// CLI rebuilds ad-hoc when the team it detected can't sign, so a run the
    /// app expected to be team-signed can still land unsigned — and Safari then
    /// refuses the extension until the unsigned toggle is on, which the done
    /// card has to say out loud.
    @Published var lastBuildAdHoc = false

    /// Drives the paywall sheet.
    @Published var showPaywall = false

    /// Free-plan extensions Viaduct removed that the user hasn't been told
    /// about in the window yet. Saved, because the removal usually happens
    /// while the window is closed, and the message waits for the next open.
    @Published var removedOnFreePlan: [String] = FreePlan.RemovedNames.saved(in: .standard) {
        didSet { FreePlan.RemovedNames.save(removedOnFreePlan, in: .standard) }
    }

    /// The one-time "Firefox moved to Lavaduct" notice, for someone whose
    /// Firefox add-ons Viaduct 1.5 kept. Saved, so a launch at login with no
    /// window still shows it the next time the window opens.
    @Published var showFirefoxMovedNotice = FirefoxHandoff.noticePending(in: .standard) {
        didSet { FirefoxHandoff.setNoticePending(showFirefoxMovedNotice, in: .standard) }
    }

    /// Whether the bundled Safari extension (the Add-to-Safari button on
    /// Chrome Web Store pages) is enabled in Safari. nil until Safari answers,
    /// which the UI reads as off. Refreshed at launch and on focus regain, so
    /// enabling it in Safari shows up the moment the user switches back.
    @Published var storeButtonEnabled: Bool?

    /// Set when a conversion needs full Xcode but it isn't installed/selected.
    /// Drives the honest "install Xcode" card instead of a silent build failure.
    @Published var needsXcode = false

    /// The precise reason the Xcode gate is up — drives which one-click fix the
    /// card offers (install / re-select / finish setup) instead of one dead-end
    /// "install Xcode" message that keeps re-failing for users who already did.
    @Published var xcodeStatus: CLIRunner.XcodeStatus = .ready

    /// Whether Xcode can build right now, for the controls that need it.
    /// Kept here because the check runs `xcrun` and `xcodebuild`, far too
    /// slow for a SwiftUI body. True until the first check lands.
    @Published private(set) var xcodeAvailable = true

    /// The user chose to go on without Xcode. While Xcode isn't ready,
    /// conversions then stage temporary extensions that the agent adds to
    /// Safari, instead of stopping at the Xcode gate.
    @AppStorage(ConverterViewModel.noXcodeChosenKey) var noXcodeChosen = false
    nonisolated static let noXcodeChosenKey = "noXcodeChosen"

    /// Whether converting now makes a temporary extension.
    var isTemporaryMode: Bool {
        Self.isTemporaryMode(xcodeStatus: CLIRunner.xcodeStatus(), noXcodeChosen: noXcodeChosen)
    }

    /// What the picked extension would lose as a temporary extension
    /// (`nativeMessaging`, `downloads`), asked about before converting. Nil
    /// when there's nothing to ask.
    @Published var hostAppWarning: [String]?

    /// One-time pass from "Convert Anyway" on the host-app warning, consumed
    /// by the next conversion.
    private var hostAppBypassOnce = false

    /// The record the run in flight saves to when it makes a temporary
    /// extension. Its id names the folder the CLI writes into. Nil for a run
    /// with Xcode.
    private(set) var temporaryRunID: UUID?

    /// True while a privileged Xcode fix is running. `-runFirstLaunch` installs
    /// packages and can take minutes, so the card has to say something is
    /// happening instead of freezing behind a synchronous call.
    @Published var xcodeFixing = false

    /// Set when converting would fall back to ad-hoc signing (no Apple account
    /// in Xcode). Drives a pre-convert warning instead of letting the extension
    /// silently vanish on the next Safari quit.
    @Published var showAdhocWarning = false

    /// Set when a conversion was parked waiting on an Apple account in Xcode.
    /// Unlike the Xcode gate this lands in a plain .failed state, so without its
    /// own flag the focus-regain recheck skips it and the user has to relaunch
    /// the app before it notices they signed in.
    @Published var needsAppleAccount = false

    /// True when Xcode knows about an Apple ID but still can't team-sign. The
    /// account is signed in and the warning would otherwise tell the user to do
    /// the thing they already did, so the message has to say what's actually
    /// missing: the signing certificate Xcode only creates once a project
    /// targets the team.
    @Published var adhocDespiteAccount = false

    /// Silences the pre-convert signing warning for good. Off unless the user
    /// turns it on under Settings → Warnings. "Convert Anyway" on the alert
    /// deliberately doesn't set this: one click shouldn't leave every later
    /// conversion signing ad-hoc with nothing said.
    @AppStorage("adhocAcknowledged") var adhocAcknowledged = false

    /// One-time pass from "Convert Anyway", consumed by the gate that raised the
    /// alert. In memory only, so the warning is back on the next conversion and
    /// on the next launch.
    private var adhocBypassOnce = false

    /// Chrome Web Store id of the install in flight (store flow only). Stamped
    /// onto the history record so auto-update can re-download it by id.
    var pendingStoreId: String?
    /// Chrome id of the install in flight when it's known up front (Import
    /// from Chrome), recorded so a later import can tell it's already here.
    var pendingChromeId: String?
    /// How the conversion in flight counts against the free plan.
    var pendingCharge: ConversionCharge = .normal

    /// Fired when a user-mode conversion that actually started comes to an end,
    /// with whether it installed. The batch queue advances on it.
    var userRunEnded: ((Bool) -> Void)?

    /// "Convert Anyway" answered once for a whole batch, so a queue of nine
    /// extensions asks about signing once rather than nine times. The queue
    /// clears it when the batch ends.
    var signingWarningAnsweredForBatch = false
    var batchActive = false

    /// The one view model the app runs on. Shared rather than owned by the
    /// window, because launch work (license check, store auto-update, the store-page
    /// URL handler) has to run even when the app starts with no window open.
    static let shared = ConverterViewModel()

    let history = ConversionHistory()

    /// Every Apple team this Mac can sign with, best first. Cached here because
    /// detecting them shells out to `defaults` and scans the keychain, which is
    /// far too costly to run from a SwiftUI body. Empty until the first
    /// detection lands, and on a Mac with no Apple account at all.
    @Published var signingTeams: [SigningAccount.Team] = []

    /// Auto-update installed store extensions when the Chrome Web Store ships a
    /// newer version. Off by default — it polls the CWS, so it's opt-in. Needs
    /// a license.
    @AppStorage("autoUpdate") var autoUpdate = false

    /// The stored toggle AND a license that unlocks it: a free user can't
    /// enable CWS polling by flipping the persisted flag some other way.
    var autoUpdateEnabled: Bool { autoUpdate && LicenseManager.shared.isUnlimited }

    // The engine, its installation and the temporary extensions' folders.
    // Tests swap in stand-ins.
    var runner: CLIProcess = CLIRunner.shared
    var updater = CLIUpdater.shared
    var temporaryExtensions = TemporaryExtensions.shared
    private lazy var extensionUpdater = ExtensionUpdater(history: history, temporaryExtensions: temporaryExtensions)
    /// Keeps extensions on iPhones and iPads current. Settings watches its
    /// `busy` set.
    private(set) lazy var deviceSync = DeviceSync(history: history)
    private var deviceTimer: Timer?
    private var deviceSyncQueued = false
    private var wakeWatch: NSObjectProtocol?
    /// Records seen so far, to tell a new conversion from any other change.
    private var knownRecordIds: Set<ConversionRecord.ID> = []
    private lazy var freePlan: FreePlan = {
        let plan = FreePlan(history: history)
        plan.onRemoved = { [weak self] removed in
            self?.removedOnFreePlan += removed.map(\.name)
        }
        return plan
    }()
    private var updateTimer: Timer?
    private var licenseWatch: AnyCancellable?
    private var historyWatch: AnyCancellable?
    /// Bumped whenever a CLI run starts or is cancelled. A cancelled process
    /// still prints and exits after SIGTERM; its callbacks check this and stay
    /// quiet, so they can't fail the card or end a batch item that came later.
    private var runGeneration = 0
    /// An update found while a conversion was in flight, applied as soon as the
    /// run finishes. Dropping it meant anyone who only installs from the store
    /// URL scheme never updated at all: the app cold-launches, the conversion
    /// starts before the npm check comes back, and the check then finds itself
    /// "busy" every single time.
    private var updatePendingAfterRun = false
    /// Last `✗` line the CLI printed this run, used as the failure reason.
    private var lastCLIError: String?
    /// The first-install download in flight, so concurrent callers share it.
    private var cliInstallTask: Task<Bool, Never>?

    private init() {
        installedVersion = updater.installedVersion ?? "not installed"
        // The store-button heartbeat: the appex relays the extension's hello
        // over the distributed bus whenever Safari starts its worker. Stamp it
        // and flip the flag, so an open "turn it on" popup stands down live.
        DistributedNotificationCenter.default().addObserver(
            forName: StoreButton.aliveNote, object: nil, queue: .main
        ) { [weak self] _ in
            StoreButton.markAlive()
            self?.storeButtonEnabled = true
        }
    }

    /// Launch hook: make sure the CLI exists (first launch downloads it), keep it
    /// current, and start store auto-update. Idempotent.
    func onLaunch() {
        if updater.isInstalled {
            // Auto-update the CLI on launch (self-installs if a newer version exists).
            checkForUpdates()
        } else {
            // Nothing to compare against yet: fetch the published package now so
            // the engine is there before the user drops anything on the window.
            Task { await ensureCLIInstalled() }
        }
        // Forget extensions the user deleted from Finder.
        history.pruneDeleted()
        refreshSigningTeams()
        refreshXcodeAvailable()
        refreshStoreButton()
        // Viaduct 1.5's Firefox agent hands over to Lavaduct, once.
        if FirefoxHandoff.live.run() { showFirefoxMovedNotice = true }
        // Nothing is decided until the launch check has an answer. After that,
        // every change to what's unlimited can keep or sweep free-plan
        // extensions and switch store updates on or off.
        licenseWatch = LicenseManager.shared.$isUnlimited
            .combineLatest(LicenseManager.shared.$hasLaunchAnswer)
            .filter { $0.1 }
            .map { $0.0 }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] unlimited in
                // Free-plan removals: a license keeps them all. That changes
                // the list, and the history watch below then brings the
                // login item in line.
                self?.freePlan.sync()
                // Bought after the fact: nothing left to upsell.
                if unlimited { self?.removedOnFreePlan.removeAll() }
                self?.startAutoUpdate()
            }
        // Any change to the list (a conversion, a removal from Settings or the
        // store page, an app deleted in Finder) can add or retire a free-plan
        // removal; keep its timer, reminder and the login item current. A new
        // extension also goes to the devices that take every extension.
        knownRecordIds = Set(history.records.map(\.id))
        historyWatch = history.$records
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] records in
                guard let self else { return }
                self.freePlan.sync()
                self.syncLoginItem()
                // A temporary extension can't go to a device: that build needs Xcode.
                let added = records.contains { !self.knownRecordIds.contains($0.id) && $0.temporary != true }
                self.knownRecordIds = Set(records.map(\.id))
                if added, !self.deviceSync.syncedDevices.isEmpty { self.syncDevices() }
            }
        // Back from sleep, a device that was out of reach may be back.
        wakeWatch = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // USB and Wi-Fi take a moment to come back after a wake.
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                self?.syncDevices()
            }
        }
    }

    /// Re-read the store-button heartbeat (live changes arrive via the
    /// observer in init).
    func refreshStoreButton() {
        storeButtonEnabled = StoreButton.isEnabled
    }

    /// Work out which Apple teams this Mac can sign with, and whether it can
    /// team-sign at all. Off the main thread: it's four `defaults` reads, a
    /// keychain scan and the provisioning profiles on disk, and nothing on
    /// screen is waiting for the answer.
    func refreshSigningTeams() {
        Task.detached(priority: .utility) {
            let teams = SigningAccount.availableTeams()
            await MainActor.run { self.signingTeams = teams }
        }
    }

    /// Re-check whether Xcode can build, off the main thread.
    func refreshXcodeAvailable() {
        Task.detached(priority: .utility) {
            let ready = CLIRunner.xcodeReady()
            await MainActor.run { if self.xcodeAvailable != ready { self.xcodeAvailable = ready } }
        }
    }

    /// Install the CLI if it isn't on disk, and report whether it is now. Several
    /// callers can race here — launch, a conversion started from the store page,
    /// a click on Convert — so they all join one download instead of each
    /// starting their own.
    @discardableResult
    func ensureCLIInstalled() async -> Bool {
        if updater.isInstalled { return true }
        if let inFlight = cliInstallTask { return await inFlight.value }
        let task = Task { @MainActor () -> Bool in
            cliInstalling = true
            cliInstallError = nil
            appendLog("→ Installing the viaduct engine from npm…")
            do {
                try await updater.update(rawLog: { [weak self] line in self?.appendLog(line) })
            } catch {
                cliInstallError = error.localizedDescription
                appendLog("✗ \(error.localizedDescription)")
            }
            cliInstalling = false
            cliInstallTask = nil
            installedVersion = updater.installedVersion ?? "not installed"
            let ok = updater.isInstalled
            if ok {
                updateAvailable = false
                // Auto-update was skipped at launch for want of an engine; now
                // there is one, so give it its pass — unless a conversion is
                // already queued behind this download, since an update would
                // take the single CLI slot out from under it.
                if !isRunning { startAutoUpdate() }
            } else {
                let msg = cliInstallError ?? "The converter engine could not be installed."
                cliInstallError = msg
            }
            return ok
        }
        cliInstallTask = task
        return await task.value
    }

    /// Start store auto-update at launch and re-check daily. Idempotent. The
    /// per-record weekly gate keeps CWS polling to at most once a week.
    func startAutoUpdate() {
        // Nothing to decide until the license check has an answer.
        guard LicenseManager.shared.hasLaunchAnswer else { return }
        syncLoginItem()
        // Queued behind the store update started below, so a device gets the
        // version the Mac is about to build.
        syncDevices()
        guard autoUpdateEnabled else { return }
        // The daily tick's guard too: started under a conversion the user is
        // running, an update would race it for the CLI and the output folder.
        if !isRunning, !batchActive { extensionUpdater.updateIfNeeded() }
        guard updateTimer == nil else { return }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.autoUpdateEnabled, !self.isRunning, !self.batchActive else { return }
                self.extensionUpdater.updateIfNeeded()
            }
        }
    }

    /// One pass of keeping devices current, then the next one scheduled. Runs
    /// whether or not store auto-update is on: an extension the user put on a
    /// phone has to keep opening there. Waits for a conversion or a store
    /// update to finish first.
    func syncDevices() {
        guard LicenseManager.shared.hasLaunchAnswer, !deviceSyncQueued else { return }
        deviceSyncQueued = true
        Task { @MainActor in
            while isRunning || batchActive || extensionUpdater.isRunning {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            await deviceSync.sync()
            deviceSyncQueued = false
            deviceTimer?.invalidate()
            deviceTimer = Timer.scheduledTimer(
                withTimeInterval: DevicePolicy.nextTickInterval(deviceSync.allInstalls, now: Date()),
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor in self?.syncDevices() }
            }
        }
    }

    /// Something is running that a CLI swap or an app relaunch would break: a
    /// user conversion or a background update.
    var isBusy: Bool {
        isRunning || runner.isRunning || extensionUpdater.isRunning || deviceSync.isRunning
    }

    /// Register/unregister the app as a login item for whatever needs it
    /// running. SMAppService.mainApp — no separate helper bundle/plist to maintain.
    func syncLoginItem() {
        // Not before the launch check answers: "no answer yet" read as "no
        // license" would drop the login item for every paying user.
        guard LicenseManager.shared.hasLaunchAnswer else { return }
        do {
            if Self.wantsLoginItem(autoUpdate: autoUpdate, records: history.records,
                                   unlimited: LicenseManager.shared.isUnlimited) {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            }
        } catch {
            appendLog("⚠︎ Login-item update failed: \(error.localizedDescription)")
        }
    }

    /// Background features need the app relaunched at login so their timers
    /// survive reboots: the weekly store update, when it covers a record,
    /// keeping devices current, and the free-plan removal that would
    /// otherwise never happen if the user just quit. A temporary extension
    /// gets store updates too, but no device installs, since those build with
    /// Xcode.
    nonisolated static func wantsLoginItem(autoUpdate: Bool, records: [ConversionRecord], unlimited: Bool) -> Bool {
        (autoUpdate && unlimited && records.contains { $0.storeId != nil })
            || (unlimited && records.contains { $0.deviceInstalls?.isEmpty == false && $0.temporary != true })
            || records.contains { $0.freeRemovesAt != nil }
    }

    // MARK: - Logging

    @discardableResult
    func appendLog(_ line: String) -> String {
        let clean = stripANSI(line)
        logLines.append(clean)
        if logLines.count > 5000 { logLines.removeFirst(logLines.count - 5000) }
        return clean
    }

    // MARK: - Convert

    /// Convert and install in Safari. Drives `phase` for the animated UI
    /// instead of exposing the raw log.
    func userConvert() {
        guard !isRunning else { return }
        let hostAppAnswered = hostAppBypassOnce
        hostAppBypassOnce = false
        guard !options.inputPath.isEmpty,
              FileManager.default.fileExists(atPath: options.inputPath) else {
            failureSummary = "Pick an extension first."
            phase = .failed
            return
        }

        if options.appName.isEmpty {
            options.appName = URL(fileURLWithPath: options.inputPath)
                .deletingPathExtension().lastPathComponent
        }

        // The free-plan gate. Every conversion (single, batch, store page,
        // Shortcuts) starts here, and the gate goes first so nothing asks the
        // user anything for a conversion the plan won't allow.
        guard LicenseManager.shared.allows(pendingCharge) else {
            showPaywall = true
            appendLog("✗ Free conversion limit reached.")
            phase = .idle
            return
        }

        // Then the Xcode gate, the signing question, and the CLI builds,
        // signs and installs the app.
        // Full Xcode is required to package + sign the extension (Apple ships the
        // Safari packager only with Xcode). Detect it up front and explain, rather
        // than letting the run die deep inside xcodebuild with a cryptic log.
        let status = CLIRunner.xcodeStatus()
        // Without Xcode, by the user's choice: no team, no signing question,
        // no device installs. The extension is staged for Safari to load.
        if Self.isTemporaryMode(xcodeStatus: status, noXcodeChosen: noXcodeChosen) {
            convertTemporary(hostAppAnswered: hostAppAnswered)
            return
        }
        guard status == .ready else {
            xcodeStatus = status
            needsXcode = true
            failureSummary = Self.xcodeMessage(for: status)
            phase = .failed
            Feedback.failure()
            return
        }

        // Read the teams here rather than trusting the launch-time answer: the
        // user may have signed into Xcode since, and the row that lets them pick
        // between two accounts has to be picking between the current two.
        signingTeams = SigningAccount.availableTeams()

        // The CLI silently falls back to ad-hoc signing when Xcode has no Apple
        // account — and Safari disables ad-hoc extensions on every quit. Warn
        // up front instead of letting the extension quietly vanish later.
        if !adhocAcknowledged, !adhocBypassOnce, !signingWarningAnsweredForBatch, signingTeams.isEmpty {
            adhocDespiteAccount = SigningAccount.xcodeAccountPresent()
            // Surface the alert even for headless viaduct:// installs. It lives
            // on the main window, which may be closed (quit to the menu bar).
            MainWindow.show()
            showAdhocWarning = true
            return
        }
        // Past the gate, so the pass has done its job.
        adhocBypassOnce = false

        // Sign with the best team this Mac has. Left to the CLI's detection
        // unless the app's paid-first pick differs from it; see useTeam.
        options.useTeam(from: signingTeams)

        // The run analyzes it anyway, and a refusal is read off its log.
        cancelCompatibilityCheck()
        beginRun()
        temporaryRunID = nil
        var args = options.conversionArgs()
        // Ask the CLI to launch the host app hidden (it still registers with
        // Safari) so its window doesn't pop over the converting animation —
        // `completeFinishing()` opens it once the animation is done. Older CLIs
        // reject unknown flags outright, so only ask when the flag exists.
        if let v = updater.installedVersion, !CLIUpdater.semverLess(v, "1.11.8") {
            args.append("--background-launch")
        }
        runCLI(args: args) { [weak self] in self?.safariRunExited(args: args, code: $0) }
    }

    /// Without Xcode, an extension loses what only an Xcode-built host app
    /// provides. Ask before converting one that uses any of it, unless the
    /// user already said go ahead. The answer comes from the check that started
    /// when the extension was picked, or from a fresh one.
    private func convertTemporary(hostAppAnswered: Bool) {
        guard !hostAppAnswered else {
            startTemporaryRun()
            return
        }
        // A batch skips the check when an extension is picked, so it runs here.
        let path = options.inputPath
        let check = compatibilityCheck?.path == path ? compatibilityCheck?.task : nil
        // Busy while the check runs, so a second click can't start another.
        isRunning = true
        runGeneration += 1
        let generation = runGeneration
        Task {
            let report: Data?
            if let check {
                report = await check.value
            } else {
                // The analyzer needs the engine, which a first launch may still
                // be fetching.
                await ensureCLIInstalled()
                report = await CompatibilityCheck.run(path: path)
            }
            // Cancelled meanwhile, or a newer run took over.
            guard isRunning, runGeneration == generation else { return }
            isRunning = false
            let warnings = report.map(CompatibilityCheck.hostAppWarnings(fromReport:)) ?? []
            guard warnings.isEmpty else {
                // The question lives on the main window (or the batch sheet on
                // it), which may be closed.
                MainWindow.show()
                hostAppWarning = warnings
                return
            }
            startTemporaryRun()
        }
    }

    /// Stage the extension beside its record's folder; it moves in once the
    /// run succeeds. Converting it again reuses the record and the folder, so
    /// Safari keeps the extension's data.
    func startTemporaryRun() {
        let id = Self.temporaryRecordID(appName: options.appName, in: history.records)
        needsXcode = false
        cancelCompatibilityCheck()
        beginRun()
        temporaryRunID = id
        let args = options.temporaryConversionArgs(outputDir: temporaryExtensions.prepareStaging(for: id))
        runCLI(args: args) { [weak self] in self?.safariRunExited(args: args, code: $0) }
    }

    /// "Convert Anyway" on the host-app warning: convert this one without the
    /// features the warning named. The next conversion asks again.
    func convertWithoutHostApp() {
        hostAppWarning = nil
        hostAppBypassOnce = true
        userConvert()
    }

    nonisolated static func isTemporaryMode(xcodeStatus: CLIRunner.XcodeStatus, noXcodeChosen: Bool) -> Bool {
        xcodeStatus != .ready && noXcodeChosen
    }

    /// The id a temporary conversion saves under. Converting the same app again
    /// replaces its record (see `ConversionHistory.add`), so a temporary record
    /// it replaces passes on its id, and with it the folder Safari loads from.
    nonisolated static func temporaryRecordID(appName: String, in records: [ConversionRecord]) -> UUID {
        records.first { $0.resolvedAppName == appName && $0.temporary == true }?.id ?? UUID()
    }

    /// "Convert Anyway" on the signing warning: run this one conversion without
    /// the gate. The next one asks again unless the user silences the warning in
    /// Settings.
    func convertIgnoringSigning() {
        adhocBypassOnce = true
        if batchActive { signingWarningAnsweredForBatch = true }
        userConvert()
    }

    /// What a finished conversion gets recorded as, taken when its run ends.
    private struct ConversionDraft {
        let name: String
        let inputPath: String
        let appName: String
        let iconData: Data?
        let storeId: String?
        let chromeId: String?
        let version: String?
        let charge: ConversionCharge
    }

    /// Read the record for the run that just ended off the flow, and clear the
    /// store and Chrome ids so they can't carry over to the next conversion.
    private func draftConversion() -> ConversionDraft {
        // Manifest name unless it's an unresolved __MSG_ i18n key; then the store
        // display name (appName), then the filename — which for store installs is
        // the random-looking extension id, so it's the last resort.
        let name = extInfo?.name.hasPrefix("__MSG_") == false
            ? extInfo!.name
            : (!options.appName.isEmpty
                ? options.appName
                : URL(fileURLWithPath: options.inputPath).deletingPathExtension().lastPathComponent)
        let draft = ConversionDraft(
            name: name, inputPath: options.inputPath, appName: options.appName,
            iconData: extInfo?.icon?.pngData(),
            storeId: pendingStoreId,
            chromeId: pendingChromeId ?? pendingStoreId ?? ExtensionIdentity.chromeId(forSource: options.inputPath),
            version: extInfo?.version,
            charge: pendingCharge)
        pendingStoreId = nil
        pendingChromeId = nil
        pendingCharge = .normal
        return draft
    }

    /// Save a finished conversion to history and count it against the free
    /// plan. `temporaryID` is set for a temporary extension and names its record.
    private func record(_ draft: ConversionDraft, installedPath: String?, adHoc: Bool?, temporaryID: UUID? = nil) {
        // Stash a durable copy of the source so it can be rebuilt or moved to
        // another Mac even if the user moves/deletes the original (or the cached
        // store .crx is purged).
        let archived = ExtensionUpdater.archiveSource(draft.inputPath, appName: draft.appName)
        let license = LicenseManager.shared
        history.add(name: draft.name, sourcePath: archived ?? draft.inputPath,
                    appName: draft.appName,
                    installedPath: installedPath,
                    adHoc: adHoc,
                    iconData: draft.iconData,
                    storeId: draft.storeId,
                    chromeId: draft.chromeId,
                    version: draft.version,
                    freeRemovesAt: license.charge(draft.charge),
                    id: temporaryID ?? UUID(),
                    temporary: temporaryID != nil ? true : nil)
    }

    /// Save the Safari conversion that just finished.
    private func recordConversion() {
        let draft = draftConversion()
        // Nothing was built or signed. The record points at the folder Safari
        // loads, and the agent learns about it from the list.
        if let id = temporaryRunID {
            lastBuildAdHoc = false
            record(draft, installedPath: temporaryExtensions.staged(for: id).path, adHoc: nil, temporaryID: id)
            // Converting one the user uninstalled in Safari brings it back too.
            temporaryExtensions.restore(id: id, records: history.records)
            ProfilesHint.shared.temporaryInstalled(name: draft.name)
            return
        }
        // Read the artifact, because a run can succeed and still have come out
        // ad-hoc.
        let build = SigningAccount.inspectBuild(installedAppPath: installedAppPath)
        lastBuildAdHoc = build.adHoc
        record(draft, installedPath: installedAppPath, adHoc: build.adHoc)
    }

    /// Honest, per-state guidance for the Xcode gate. Each case names exactly
    /// what's wrong and what the button will do, so a user who already has Xcode
    /// never hits the same dead-end "install Xcode" text again.
    static func xcodeMessage(for status: CLIRunner.XcodeStatus) -> String {
        switch status {
        case .ready:
            return ""
        case .notInstalled:
            return "Building a Safari extension needs Apple's Xcode, so Viaduct can't bundle it. It's free on the App Store."
        case let .notSelected(dev):
            // Name the copy: with an Xcode beta beside a release, "point macOS at
            // Xcode" is otherwise a blind switch between two different Xcodes.
            return "\(Self.appName(developerDir: dev)) is installed, but macOS is still pointed at the Command Line Tools. Viaduct can point macOS at it for you; you'll be asked for your password."
        case .setupIncomplete:
            return "Xcode hasn't finished its first-launch setup, so nothing can build yet. Viaduct can accept the license and install the missing components. You'll be asked for your password, and it takes a few minutes."
        case .installIncomplete:
            return "This copy of Xcode is missing the pieces that build Safari extensions, so the install is incomplete or damaged. Reinstalling Xcode should sort it out."
        }
    }

    /// Display name of the Xcode behind a developer dir ("Xcode", "Xcode-beta"),
    /// falling back to "Xcode" for a path that isn't inside an app bundle.
    private static func appName(developerDir: String) -> String {
        let app = URL(fileURLWithPath: developerDir)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return app.pathExtension == "app"
            ? app.deletingPathExtension().lastPathComponent
            : "Xcode"
    }

    /// Open Xcode's App Store page so the user can install it in one click.
    func openXcodeInstall() {
        // Apple\u{2019}s Xcode App Store product page.
        if let url = URL(string: "macappstore://apps.apple.com/app/xcode/id497799835") {
            NSWorkspace.shared.open(url)
        }
    }

    /// One-click recovery for the "Xcode installed but not selected" trap: point
    /// macOS at Xcode (admin prompt), then, if that clears the gate, resume the
    /// conversion the user was trying to run.
    func fixXcodeSelection() {
        guard case let .notSelected(dev) = xcodeStatus else { return }
        runXcodeFix { CLIRunner.selectXcode(developerDir: dev) }
    }

    /// One-click recovery for a fresh Xcode that hasn't finished first-launch.
    func finishXcodeSetup() {
        runXcodeFix { CLIRunner.finishXcodeFirstLaunch() }
    }

    /// Run a privileged fix off the main thread, then act on what actually
    /// happened. Reporting the command's own output matters: a fix that cannot
    /// work otherwise looks exactly like one the user cancelled, which is how a
    /// stuck machine ends up clicking the same button forever.
    private func runXcodeFix(_ fix: @escaping () -> CLIRunner.FixOutcome) {
        guard !xcodeFixing else { return }
        xcodeFixing = true
        Task.detached(priority: .userInitiated) {
            let outcome = fix()
            await MainActor.run { self.applyXcodeFix(outcome) }
        }
    }

    private func applyXcodeFix(_ outcome: CLIRunner.FixOutcome) {
        xcodeFixing = false
        switch outcome {
        case .fixed:
            clearXcodeGateAndRetry()
        case .cancelled:
            recheckXcode()
        case let .failed(detail):
            recheckXcode()
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            appendLog("\u{2717} " + trimmed)
            // The card stays readable; the untruncated text is in the log the
            // failure view can copy.
            let short = trimmed.count > 300
                ? String(trimmed.prefix(300)) + "\u{2026}"
                : trimmed
            failureSummary = (failureSummary.map { $0 + "\n\n" } ?? "") + "Xcode said: " + short
        }
    }

    /// Re-diagnose Xcode; drop the gate if it's now clear. Called when the app
    /// regains focus so a finished download/install/switch clears the card
    /// without the user hunting for a "try again" button. Keeps the picked
    /// extension so the CTA falls back to "Convert & Install".
    func recheckXcode() {
        // Someone who joined the Developer Program in another window shouldn't
        // have to relaunch to see the year they now sign for.
        refreshSigningTeams()
        refreshXcodeAvailable()
        // Same trip: the focus regain after "Turn On in Safari" is when the
        // store-button nudge learns it can stand down.
        refreshStoreButton()
        // Signing into Xcode and switching back should be enough. Resume the
        // parked conversion the same way the Xcode gate's one-click fixes do.
        if needsAppleAccount, SigningAccount.xcodeTeamPresent() {
            needsAppleAccount = false
            failureSummary = nil
            phase = .idle
            if !options.inputPath.isEmpty { userConvert() }
            return
        }
        guard needsXcode else { return }
        let status = CLIRunner.xcodeStatus()
        xcodeStatus = status
        if status == .ready {
            needsXcode = false
            failureSummary = nil
            if phase == .failed { phase = .idle }
        } else if Self.isTemporaryMode(xcodeStatus: status, noXcodeChosen: noXcodeChosen) {
            // The user chose to go on without Xcode from the card. Wait for
            // the last of its popups, then convert without Xcode.
            guard NoXcodeSetup.shared.page == nil else { return }
            resumeParkedConversion()
        } else {
            failureSummary = Self.xcodeMessage(for: status)
        }
    }

    /// Gate is clear after a one-click fix: resume the conversion in flight, or
    /// just drop the card if there's nothing queued.
    private func clearXcodeGateAndRetry() {
        xcodeStatus = .ready
        resumeParkedConversion()
    }

    /// Drops the Xcode card and converts the extension that was waiting on
    /// it, if there is one.
    private func resumeParkedConversion() {
        needsXcode = false
        failureSummary = nil
        phase = .idle
        if !options.inputPath.isEmpty { userConvert() }
    }

    /// Reveal a previously-installed extension app in Finder (used by history).
    func reveal(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Re-run a past conversion: reload its source and kick off the one-tap flow.
    /// Skips silently if the source file is gone (e.g. moved/deleted since).
    func reconvert(_ record: ConversionRecord) {
        guard FileManager.default.fileExists(atPath: record.sourcePath) else {
            failureSummary = "The original file has moved or been deleted, so it can't be converted again. It was at \(record.sourcePath)."
            phase = .failed
            return
        }
        resetUserFlow()
        selectInput(path: record.sourcePath)
        userConvert()
    }

    /// Put the whole log on the pasteboard (used by the failure card).
    func copyLog() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logLines.joined(separator: "\n"), forType: .string)
    }

    func resetUserFlow() {
        phase = .idle
        installedAppPath = nil
        failureSummary = nil
        extInfo = nil
        needsXcode = false
        needsAppleAccount = false
        lastBuildAdHoc = false
        options.inputPath = ""
        cancelCompatibilityCheck()
        compatibility = nil
        options.appName = ""
        // A store install that stopped early would otherwise stamp its id on
        // the next, unrelated conversion.
        pendingStoreId = nil
        pendingChromeId = nil
        pendingCharge = .normal
        // The failure card's title, its report and the won't-work check read
        // these, so a new flow must not inherit the last extension's.
        logLines.removeAll()
        lastReachedTrackPhase = nil
        hostAppWarning = nil
        hostAppBypassOnce = false
    }

    /// Clear what the last run left on the card, and start this one at
    /// Unpacking.
    private func beginRun() {
        installedAppPath = nil
        failureSummary = nil
        lastReachedTrackPhase = nil
        lastBuildAdHoc = false
        phase = .extracting
    }

    /// Run the CLI for the conversion in flight. `onExit` gets the exit code,
    /// unless the run was cancelled.
    private func runCLI(args: [String], onExit: @escaping (Int32) -> Void) {
        if let err = options.validationError() {
            appendLog("✗ \(err)")
            failureSummary = err
            phase = .failed
            userRunEnded?(false)
            return
        }
        // No engine yet (first launch, or the launch fetch hasn't landed): get it,
        // then start the run. `isRunning` covers the download too, so a second
        // click can't queue a second conversion behind the same fetch, and
        // Sparkle won't relaunch us mid-download.
        if !updater.isInstalled {
            isRunning = true
            runGeneration += 1
            let generation = runGeneration
            Task {
                let ok = await ensureCLIInstalled()
                // Cancelled while the download ran (cancel() bumps the
                // generation), or a newer run took over.
                guard isRunning, runGeneration == generation else { return }
                isRunning = false
                guard ok else {
                    failureSummary = cliInstallError ?? "The converter engine could not be installed."
                    phase = .failed
                    userRunEnded?(false)
                    return
                }
                runCLI(args: args, onExit: onExit)
            }
            return
        }
        // A background store update may hold the CLI (it runs at launch and daily).
        // Wait for it rather than failing with "A task is already running".
        if runner.isRunning {
            isRunning = true
            runGeneration += 1
            let generation = runGeneration
            appendLog("→ Waiting for a background update to finish…")
            Task {
                while runner.isRunning {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                guard isRunning, runGeneration == generation else { return }
                isRunning = false
                runCLI(args: args, onExit: onExit)
            }
            return
        }
        isRunning = true
        lastCLIError = nil
        runGeneration += 1
        let generation = runGeneration
        appendLog("$ viaduct \(args.joined(separator: " "))")
        do {
            try runner.run(args: args, onLine: { [weak self] line in
                guard let self, self.runGeneration == generation else { return }
                let clean = self.appendLog(line)
                // Keep the CLI's own reason for failing. The log stays hidden, so
                // without this every failure reads as the same generic sentence — which
                // is how a specific, actionable message like "the extension is ad-hoc"
                // ends up invisible to the person who needs it.
                if let reason = Self.errorReason(in: clean) { self.lastCLIError = reason }
                self.advancePhase(from: clean)
            }, onExit: { [weak self] code in
                guard let self, self.runGeneration == generation else { return }
                self.appendLog(code == 0 ? "✓ Done." : "✗ Exit \(code).")
                onExit(code)
            })
        } catch {
            isRunning = false
            appendLog("✗ \(error.localizedDescription)")
            failureSummary = error.localizedDescription
            phase = .failed
            userRunEnded?(false)
        }
    }

    /// A Safari run ended: retry a content blocker with --force, otherwise
    /// record it and hand the result on.
    private func safariRunExited(args: [String], code: Int32) {
        var code = code
        isRunning = false
        // Refused only for being a webRequest content blocker: it still
        // installs and its element hiding works, so convert it anyway.
        if code != 0, !args.contains("--force"),
           let refused = CompatibilityCheck.refusal(inLog: logLines),
           !refused.isEmpty, refused.allSatisfy(\.isContentBlocker) {
            let forced = args + ["--force"]
            runCLI(args: forced) { [weak self] in self?.safariRunExited(args: forced, code: $0) }
            return
        }
        if let id = temporaryRunID {
            do {
                try temporaryExtensions.finishStaging(for: id, succeeded: code == 0)
            } catch {
                let reason = "Couldn't move the extension into place: \(error.localizedDescription)"
                appendLog("✗ \(reason)")
                lastCLIError = reason
                code = 1
            }
        }
        if code == 0 { recordConversion() }
        finishUserPhase(code: code)
        userRunEnded?(code == 0)
        applyPendingUpdate()
    }

    /// Pick up an update the check had to skip while this run held the CLI.
    /// Swapping now is safe: nothing is executing it.
    private func applyPendingUpdate() {
        guard updatePendingAfterRun else { return }
        updatePendingAfterRun = false
        Task { await applyUpdate() }
    }

    /// Move `phase` forward based on a CLI line; capture the app's install path.
    private func advancePhase(from line: String) {
        if temporaryRunID == nil, let installed = installedPath(from: line) { installedAppPath = installed }
        if let next = ConvertPhase.detect(from: line) { reach(next) }
    }

    /// Move `phase` forward, never back, and remember how far the run got so
    /// the failure card can name the step that broke.
    private func reach(_ next: ConvertPhase) {
        guard next.rawValue > phase.rawValue else { return }
        phase = next
        if ConvertPhase.track.contains(next) { lastReachedTrackPhase = next }
        Feedback.step()
    }

    /// The CLI's own failure text, recognised by the `✗` it prefixes errors with.
    /// Returns nil for anything else, so ordinary progress lines never masquerade
    /// as a reason.
    static func errorReason(in line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("✗") else { return nil }
        let text = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private func finishUserPhase(code: Int32) {
        if code == 0 {
            // CLI is done, but let the orbit absorb its last satellites first.
            // `completeFinishing()` (fired after the final absorption lands)
            // flips to .done, which surfaces the button that opens the result.
            phase = .finishing
        } else {
            if let verdict = CompatibilityCheck.verdict(fromLog: logLines) {
                compatibility = verdict
                failureSummary = verdict.message
            } else {
                failureSummary = lastCLIError
                    ?? "The conversion stopped partway through. Copy the log to see what failed, or report it."
            }
            phase = .failed
            Feedback.failure()
        }
    }

    /// Called by the conversion orbit once everything is absorbed during
    /// `.finishing`. Marks the flow done and opens the result, after the
    /// animation and never over it (the CLI's own install launch is hidden via
    /// --background-launch).
    func completeFinishing() {
        guard phase == .finishing else { return }
        phase = .done
        Feedback.success()
        // A batch opens Safari's settings once at the end instead of launching
        // every converted app over the queue. A temporary extension has no app
        // to open.
        if !batchActive, temporaryRunID == nil { openConvertedApp() }
    }

    /// The run that just finished made a temporary extension, so there's no
    /// app to open.
    var lastRunTemporary: Bool { temporaryRunID != nil }

    #if DEBUG
    /// The screenshot tour's stand-in for a finished temporary conversion.
    func markRunTemporaryForUITour() { temporaryRunID = UUID() }
    #endif

    /// Launch the freshly-built Safari Web Extension host app so its enable
    /// sheet appears. Falls back to revealing it in Finder if launch fails.
    func openConvertedApp() {
        guard let path = installedAppPath else { return }
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.openApplication(at: url,
                                           configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if error != nil {
                DispatchQueue.main.async {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }

    /// Pull the installed .app path out of "Installed → /path" or "Installed: /path".
    private func installedPath(from line: String) -> String? {
        for marker in ["Installed → ", "Installed: "] {
            if let r = line.range(of: marker) {
                let p = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !p.isEmpty { return p }
            }
        }
        return nil
    }

    func cancel() {
        runGeneration += 1
        runner.cancel()
        if isRunning, let id = temporaryRunID { temporaryExtensions.discardStaging(for: id) }
        appendLog("⚠︎ Cancelled.")
        isRunning = false
    }

    /// The finishing animation is past the point of stopping.
    var cancelDisabled: Bool { phase.isFinishing }

    // MARK: - Update

    /// Check the registry and, if a newer CLI exists, install it immediately —
    /// no "Update Now" click. Skips if a conversion is mid-flight (don't swap the
    /// CLI out from under a running process).
    func checkForUpdates() {
        // Not installed yet: there is no version to compare against, so this is
        // an install, not an update check.
        guard updater.isInstalled else { Task { await ensureCLIInstalled() }; return }
        guard !updateChecking else { return }
        updateChecking = true
        Task {
            defer { updateChecking = false }
            // A failed check just waits for the next launch.
            guard let available = try? await updater.updateAvailable() else { return }
            updateAvailable = available
            guard available else { return }
            guard !isBusy else {
                updatePendingAfterRun = true
                return
            }
            await applyUpdate()
        }
    }

    /// Download + swap the latest CLI. Shared by auto-update and the manual
    /// button. False when the download or the install failed.
    @discardableResult
    private func applyUpdate() async -> Bool {
        // Nothing installed yet, so this is the first install rather than an
        // update; that path owns the "installing" UI and coalesces racing
        // callers onto one download.
        guard updater.isInstalled else {
            return await ensureCLIInstalled()
        }
        appendLog("→ Auto-updating CLI…")
        do {
            try await updater.update(rawLog: { [weak self] line in self?.appendLog(line) })
            installedVersion = updater.installedVersion ?? "not installed"
            updateAvailable = false
            return true
        } catch {
            // Kept in the log: Settings re-checks, and the next launch retries.
            appendLog("✗ \(error.localizedDescription)")
            return false
        }
    }

    func updateCLI() {
        Task { await applyUpdate() }
    }

    // MARK: - File pickers

    /// Set the input path, derive a default app name, and inspect for name + icon.
    func selectInput(path: String) {
        options.inputPath = path
        if options.appName.isEmpty {
            options.appName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }
        extInfo = nil
        inspecting = true
        ExtensionInspector.inspect(path: path) { [weak self] info in
            guard let self else { return }
            self.inspecting = false
            self.extInfo = info
            // Prefer the manifest name for the app if the user hasn't typed one.
            if let n = info?.name, !n.hasPrefix("__MSG_"), self.options.appName.isEmpty {
                self.options.appName = n
            }
        }
        startCompatibilityCheck(path: path)
    }


    /// Say up front when it can't work, before Xcode, signing or a free
    /// conversion come into it. A batch starts converting straight away and
    /// gets its answer from the run instead.
    private func startCompatibilityCheck(path: String) {
        cancelCompatibilityCheck()
        compatibility = nil
        guard !batchActive else { return }
        let task = Task { [weak self] () -> Data? in
            let report = await CompatibilityCheck.run(path: path)
            if !Task.isCancelled, let self, self.options.inputPath == path, self.phase == .idle {
                self.compatibility = report.flatMap(CompatibilityCheck.verdict(fromReport:))
            }
            return report
        }
        compatibilityCheck = (path, task)
    }

    /// Stop the check for the picked extension and forget it.
    private func cancelCompatibilityCheck() {
        compatibilityCheck?.task.cancel()
        compatibilityCheck = nil
    }

    /// `allowBatch` lets user mode pick several at once; more than one goes to
    /// the batch queue.
    func pickInput(allowBatch: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = allowBatch
        panel.message = panel.allowsMultipleSelection
            ? "Choose one or more .zip, .crx, or unpacked extension folders."
            : "Choose a .zip, .crx, or unpacked extension folder."
        guard panel.runModal() == .OK else { return }
        if panel.urls.count > 1 {
            BatchConvert.start(panel.urls, vm: self)
        } else if let url = panel.url {
            selectInput(path: url.path)
        }
    }

    // MARK: - Helpers

    private func stripANSI(_ s: String) -> String {
        // Remove CSI escape sequences the CLI emits for color.
        guard s.contains("\u{1B}[") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "\u{1B}",
               let next = s.index(i, offsetBy: 1, limitedBy: s.endIndex),
               next < s.endIndex, s[next] == "[" {
                var j = s.index(after: next)
                while j < s.endIndex, !("@"..."~").contains(s[j]) {
                    j = s.index(after: j)
                }
                if j < s.endIndex { j = s.index(after: j) }
                i = j
            } else {
                out.append(s[i])
                i = s.index(after: i)
            }
        }
        return out
    }
}
