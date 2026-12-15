import AppKit
import ApplicationServices
import os

/// Connects the agent to macOS. It turns what the system reports (Safari
/// launching, activating and quitting, the screen locking and unlocking,
/// files changing under `NoXcodePaths.root`) into `AgentEvent`s, and starts a
/// `RestoreRun` whenever `AgentScheduler` says so. Every decision about when
/// to run is the scheduler's.
///
/// Main thread only. The run itself goes to a background task, since its
/// accessibility calls block while Safari is busy, and reports back on the
/// main queue; that hop is why it's marked Sendable.
final class AgentController: @unchecked Sendable {
    /// Written by the app to ask for a run now. The agent deletes it on sight.
    static let retryFileName = "agent-retry"

    private let root: URL
    private let passwords: PasswordStore
    private let notifier: Notifier
    private let log = Logger(subsystem: "com.magicelk235.viaduct.agent", category: "agent")

    private var scheduler = AgentScheduler()
    private var screenLocked = false
    /// The entry IDs in `temporary.json` when it was last read.
    private var listedIDs: Set<UUID> = []
    private var rootSource: DispatchSourceFileSystemObject?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(root: URL = NoXcodePaths.root,
         passwords: PasswordStore = KeychainPasswordStore.live(),
         notifier: Notifier = Notifier()) {
        self.root = root
        self.passwords = passwords
        self.notifier = notifier
    }

    deinit {
        rootSource?.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    func start() {
        screenLocked = Self.screenIsLocked()
        listedIDs = readListedIDs()
        // A retry left from before the agent started is covered by the
        // reconcile that starting runs anyway.
        _ = takeRetryRequest()

        let workspace = NSWorkspace.shared.notificationCenter
        observeSafari(workspace, NSWorkspace.didLaunchApplicationNotification) { $0.send(.safariLaunched) }
        observeSafari(workspace, NSWorkspace.didActivateApplicationNotification) {
            // The notice can arrive before frontmostApplication catches up.
            $0.send(.safariActivated, safariFrontmost: true)
        }
        observeSafari(workspace, NSWorkspace.didTerminateApplicationNotification) { $0.send(.safariTerminated) }

        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.screenLocked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) {
            $0.screenLocked = false
            $0.send(.screenUnlocked)
        }

        watchRoot()
        send(.started(safariRunning: AXSafariDriver.runningSafari() != nil))
    }

    // MARK: - Events in

    private func addObserver(_ center: NotificationCenter, _ name: Notification.Name,
                             _ handler: @escaping (AgentController, Notification) -> Void) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            if let self { handler(self, note) }
        }
        observers.append((center, observer))
    }

    private func observeSafari(_ center: NotificationCenter, _ name: Notification.Name,
                               _ handler: @escaping (AgentController) -> Void) {
        addObserver(center, name) { controller, note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == AXSafariDriver.safariBundleID { handler(controller) }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ handler: @escaping (AgentController) -> Void) {
        addObserver(center, name) { controller, _ in handler(controller) }
    }

    /// Watches the folder rather than `temporary.json` itself: the app
    /// replaces the file on every write, which would leave a watch on the old
    /// file seeing nothing. The folder is created if it's missing, and watched
    /// afresh if it's deleted or moved away.
    private func watchRoot() {
        rootSource?.cancel()
        rootSource = nil
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            log.error("Couldn't create \(self.root.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        let fd = open(root.path, O_EVTONLY)
        guard fd >= 0 else {
            log.error("Couldn't watch \(self.root.path, privacy: .public): errno \(errno)")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                               eventMask: [.write, .delete, .rename],
                                                               queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            if !source.data.isDisjoint(with: [.delete, .rename]) { self.watchRoot() }
            self.rootChanged()
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        rootSource = source
    }

    private func rootChanged() {
        let ids = readListedIDs()
        if ids != listedIDs {
            let added = !ids.isSubset(of: listedIDs)
            listedIDs = ids
            log.info("temporary.json changed (added: \(added, privacy: .public))")
            send(.listChanged(added: added))
        }
        if takeRetryRequest() { send(.retryRequested) }
    }

    private func readListedIDs() -> Set<UUID> {
        Set(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id))
    }

    /// True if the app asked for a retry; the request is used up.
    private func takeRetryRequest() -> Bool {
        let url = root.appendingPathComponent(Self.retryFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        try? FileManager.default.removeItem(at: url)
        return true
    }

    private static func screenIsLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private static var safariIsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == AXSafariDriver.safariBundleID
    }

    private func send(_ event: AgentEvent, safariFrontmost: Bool? = nil) {
        let action = scheduler.handle(event,
                                      safariFrontmost: safariFrontmost ?? Self.safariIsFrontmost,
                                      screenLocked: screenLocked)
        switch action {
        case .none:
            break
        case .start(let trigger):
            begin(trigger)
        case .waitForActivation:
            log.info("A run is due; waiting for Safari to come forward")
        }
    }

    // MARK: - Runs out

    private func begin(_ trigger: RestoreTrigger) {
        guard AXIsProcessTrusted() else {
            log.error("Not trusted for accessibility; skipping the run")
            finish(AgentStatus(lastRun: Date(), result: .failed, error: "accessibility", missing: []),
                   passwordRejected: false)
            return
        }
        log.info("Run started (\(String(describing: trigger), privacy: .public))")
        let passwords = self.passwords
        let listURL = NoXcodePaths.list(in: root)
        let hadPassword = passwords.read() != nil
        Task.detached { [weak self] in
            let run = RestoreRun(driver: AXSafariDriver.live(),
                                 passwords: passwords,
                                 list: { TemporaryList.load(from: listURL) },
                                 folderExists: { FileManager.default.fileExists(atPath: $0) },
                                 now: Date.init)
            let status = await run.run(trigger)
            // The run deletes a password Safari rejects, so a password that
            // was there before and is gone now was the wrong one.
            let rejected = hadPassword && passwords.read() == nil
            DispatchQueue.main.async { self?.finish(status, passwordRejected: rejected) }
        }
    }

    private func finish(_ status: AgentStatus, passwordRejected: Bool) {
        log.info("Run finished: \(status.result.rawValue, privacy: .public) \(status.error ?? "", privacy: .public)")
        do {
            try status.save(to: NoXcodePaths.status(in: root))
        } catch {
            log.error("Couldn't save the status: \(error.localizedDescription, privacy: .public)")
        }
        if let message = Self.message(for: status, passwordRejected: passwordRejected) {
            notifier.post(message)
        }
        send(.runFinished)
    }

    private static func message(for status: AgentStatus, passwordRejected: Bool) -> Notifier.Message? {
        switch status.result {
        case .loaded:
            return nil
        case .needsUser:
            // Without a rejected password the user is looking at Safari's
            // prompt right now and needs no reminder.
            return passwordRejected ? .newPassword : nil
        case .failed:
            switch status.error {
            case "accessibility": return .accessibility
            // Safari quit during the run; its next launch runs again.
            case "safariQuit": return nil
            default: return .failed
            }
        }
    }
}
