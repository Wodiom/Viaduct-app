import AppKit
import ApplicationServices
import os

/// What the controller has heard about Safari's current launch, read by a
/// run on its own task, so it sits behind a lock.
private final class SafariSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var launchedAt: Date?
    private var aliveAt: Date?
    /// Every Safari process the system said terminated. One per quit, so it
    /// stays small.
    private var terminatedPIDs: Set<pid_t> = []

    /// Viaduct's extension has said Safari is up since Safari last launched.
    var ready: Bool {
        lock.withLock {
            guard let launchedAt, let aliveAt else { return false }
            return aliveAt >= launchedAt
        }
    }

    func launched(at date: Date) {
        lock.withLock { launchedAt = date }
    }

    func alive(at date: Date) {
        lock.withLock { aliveAt = date }
    }

    func terminated(_ pid: pid_t) {
        lock.withLock {
            launchedAt = nil
            aliveAt = nil
            terminatedPIDs.insert(pid)
        }
    }

    func hasTerminated(_ pid: pid_t) -> Bool {
        lock.withLock { terminatedPIDs.contains(pid) }
    }
}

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
    private let root: URL
    private let passwords: PasswordStore
    private let listKeys: ListKeyStore
    private let notifier: Notifier
    private let log = Logger(subsystem: "com.magicelk235.viaduct.agent", category: "agent")

    private var scheduler = AgentScheduler()
    private var screenLocked = false
    /// The entry IDs in `temporary.json` when it was last read.
    private var listedIDs: Set<UUID> = []
    /// When the agent added each extension during this Safari session, so it
    /// can put back the ones Safari drops after 24 hours. A run takes these
    /// as what Safari has loaded.
    private var addedAt: [UUID: Date] = [:]
    /// False while Safari is in a session the agent didn't see start, so
    /// `addedAt` can't say what Safari has. Runs look in Settings →
    /// Extensions instead until one finishes.
    private var knowsSession = true
    /// Extensions the expiry check dropped from `addedAt`, waiting for the
    /// next run to start; then that run's, until it finishes.
    private var dueIDs: Set<UUID> = []
    private var runDueIDs: Set<UUID> = []
    /// When the agent itself last added each listed extension this Safari
    /// session. Unlike `addedAt` it outlives the expiry check and holds only
    /// real adds, so an uninstall can be told apart from Safari dropping the
    /// extension 24 hours after it was added.
    private var lastAdded: [UUID: Date] = [:]
    /// The Safari process running now and when it started, nil while Safari
    /// isn't running or its start can't be read.
    private var safariProcess: (pid: pid_t, started: Date)?
    /// What `agent-session.json` holds, so it's written only when it changes.
    private var savedSession: AgentSession?
    private var expiryTimer: DispatchSourceTimer?
    private var rootSource: DispatchSourceFileSystemObject?
    private var safariStateSource: DispatchSourceFileSystemObject?
    /// Safari's state changed while a run was adding, when a removal can't be
    /// told from Viaduct's own doing; it's looked at once the run is over.
    private var safariStateChangedDuringRun = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private let safariSignals = SafariSignals()

    init(root: URL = NoXcodePaths.root,
         passwords: PasswordStore = KeychainPasswordStore.live(),
         listKeys: ListKeyStore = KeychainListKeyStore.live(),
         notifier: Notifier = Notifier()) {
        self.root = root
        self.passwords = passwords
        self.listKeys = listKeys
        self.notifier = notifier
    }

    deinit {
        rootSource?.cancel()
        safariStateSource?.cancel()
        expiryTimer?.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    func start() {
        screenLocked = Self.screenIsLocked()
        listedIDs = readListedIDs()
        // A retry left from before the agent started is covered by the
        // reconcile that starting runs anyway.
        _ = takeRetryRequest()

        let workspace = NSWorkspace.shared.notificationCenter
        observeSafari(workspace, NSWorkspace.didLaunchApplicationNotification) { controller, app in
            controller.safariSignals.launched(at: app.launchDate ?? Date())
            controller.safariProcess = Self.process(app.processIdentifier)
            controller.watchSafariState()
            controller.send(.safariLaunched)
        }
        observeSafari(workspace, NSWorkspace.didActivateApplicationNotification) { controller, _ in
            // The notice can arrive before frontmostApplication catches up.
            controller.send(.safariActivated, safariFrontmost: true)
        }
        observeSafari(workspace, NSWorkspace.didTerminateApplicationNotification) { controller, app in
            controller.safariSignals.terminated(app.processIdentifier)
            controller.safariStateSource?.cancel()
            controller.safariStateSource = nil
            // Quitting drops every temporary extension; the next launch adds
            // them all back and starts the clock again.
            controller.addedAt.removeAll()
            controller.lastAdded.removeAll()
            controller.dueIDs.removeAll()
            controller.knowsSession = true
            controller.safariProcess = nil
            controller.saveSession()
            controller.scheduleExpiryCheck()
            controller.send(.safariTerminated)
        }

        let distributed = DistributedNotificationCenter.default()
        // Viaduct's own Safari extension posts this each time Safari starts
        // its worker, which only happens while the user has it enabled.
        observe(distributed, Notification.Name("com.magicelk235.viaduct.storebutton.alive")) {
            $0.safariSignals.alive(at: Date())
        }
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.screenLocked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) {
            $0.screenLocked = false
            $0.send(.screenUnlocked)
        }

        watchRoot()
        let safari = AXSafariDriver.runningSafari()
        if let safari { safariSignals.launched(at: safari.launchDate ?? Date()) }
        let safariRunning = safari != nil
        if safariRunning { watchSafariState() }
        knowsSession = !safariRunning
        restoreSession(safari: safari.flatMap { Self.process($0.processIdentifier) })
        deleteExpiredRemovals()
        scheduleExpiryCheck()
        send(.started(safariRunning: safariRunning))
    }

    /// Picks up what an earlier agent recorded about the Safari running now.
    /// A record from any other Safari is gone with that Safari's session.
    ///
    /// Runs still look in Settings → Extensions first, since what an earlier
    /// agent was about to check when it stopped isn't recorded.
    private func restoreSession(safari: (pid: pid_t, started: Date)?) {
        safariProcess = safari
        let url = NoXcodePaths.session(in: root)
        if let safari, let session = AgentSession.load(from: url, safariPID: safari.pid, safariStarted: safari.started) {
            addedAt = session.addedAt
            lastAdded = session.lastAdded
            savedSession = session
            log.info("Picked up the record of \(session.addedAt.count) extension(s) in this Safari session")
        } else {
            try? FileManager.default.removeItem(at: url)
            savedSession = nil
        }
    }

    private static func process(_ pid: pid_t) -> (pid: pid_t, started: Date)? {
        AgentSession.startDate(of: pid).map { (pid, $0) }
    }

    /// Writes `addedAt` and `lastAdded` to `agent-session.json` when they've
    /// changed, or removes the file once there's no session to record.
    private func saveSession() {
        let url = NoXcodePaths.session(in: root)
        var session: AgentSession?
        if let safariProcess, !addedAt.isEmpty || !lastAdded.isEmpty {
            session = AgentSession(safariPID: safariProcess.pid, safariStarted: safariProcess.started,
                                   addedAt: addedAt, lastAdded: lastAdded)
        }
        guard session != savedSession else { return }
        guard let session else {
            try? FileManager.default.removeItem(at: url)
            savedSession = nil
            return
        }
        do {
            try session.save(to: url)
            savedSession = session
        } catch {
            log.error("Couldn't save the session record: \(error.localizedDescription, privacy: .public)")
        }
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
                               _ handler: @escaping (AgentController, NSRunningApplication) -> Void) {
        addObserver(center, name) { controller, note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == AXSafariDriver.safariBundleID
            else { return }
            handler(controller, app)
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

    /// The extensions the agent keeps loaded: those in `temporary.json` the
    /// user hasn't uninstalled. The app drops uninstalled ones from the list
    /// only the next time it syncs.
    private func readListedIDs() -> Set<UUID> {
        let removed = RemovedList.loadVerified(from: NoXcodePaths.removed(in: root), key: listKeys.read())?.ids ?? []
        return Set(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id)).subtracting(removed)
    }

    /// Watches the folder Safari keeps `Extensions.plist` in while Safari
    /// runs, to notice extensions the user uninstalls. Safari replaces the
    /// file on every write, so a watch on the file itself would go quiet.
    /// Without Full Disk Access the folder can't be opened, and nothing is
    /// watched.
    private func watchSafariState() {
        safariStateSource?.cancel()
        safariStateSource = nil
        let folder = SafariExtensionState.plistURL.deletingLastPathComponent()
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else {
            log.info("Not watching Safari's extension state: errno \(errno)")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                               eventMask: [.write, .delete, .rename],
                                                               queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            if !source.data.isDisjoint(with: [.delete, .rename]) { self.watchSafariState() }
            self.safariStateChanged()
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        safariStateSource = source
    }

    private func safariStateChanged() {
        if scheduler.running {
            safariStateChangedDuringRun = true
        } else {
            checkRemovals(safariHasAddedBack: true)
        }
    }

    /// Records the listed extensions the user has uninstalled in Safari since
    /// they were last added, and returns every extension recorded as removed.
    /// Only call it while no run is adding, since Viaduct's own adds rewrite
    /// Safari's state. When that state can't be read nothing is recorded.
    ///
    /// An extension the user added back in Safari themselves is no longer
    /// removed. `safariHasAddedBack` says Safari has it loaded right now,
    /// which is true unless Safari has only just launched.
    @discardableResult
    private func checkRemovals(safariHasAddedBack: Bool) -> Set<UUID> {
        let key = listKeys.read()
        let removedURL = NoXcodePaths.removed(in: root)
        let before = RemovedList.loadVerified(from: removedURL, key: key)?.ids ?? []
        let listed = Set(TemporaryList.load(from: NoXcodePaths.list(in: root)).extensions.map(\.id))
        let removed: Set<UUID>
        do {
            removed = try RemovedList.record(uninstallsOf: listed, in: root,
                                             state: SafariExtensionState.load(from: SafariExtensionState.plistURL),
                                             lastAdded: lastAdded, key: key, now: Date()).ids
        } catch {
            log.error("Couldn't save the removed extensions: \(error.localizedDescription, privacy: .public)")
            return before
        }
        let uninstalled = removed.subtracting(before)
        let addedBack = before.subtracting(removed)
        if !uninstalled.isEmpty {
            log.info("\(uninstalled.count) extension(s) uninstalled in Safari; no longer adding them back")
        }
        if !addedBack.isEmpty {
            log.info("\(addedBack.count) removed extension(s) added back in Safari")
        }
        if safariHasAddedBack, scheduler.safariRunning {
            let now = Date()
            for id in addedBack {
                addedAt[id] = now
                lastAdded[id] = now
            }
        }
        dueIDs.subtract(removed)
        addedAt = addedAt.filter { !removed.contains($0.key) }
        // Taken as read here, so the file write this caused doesn't come
        // back as a list change asking for a run nobody needs.
        listedIDs = listed.subtracting(removed)
        if !uninstalled.isEmpty || !addedBack.isEmpty { scheduleExpiryCheck() }
        saveSession()
        return removed
    }

    /// True if the app asked for a retry; the request is used up.
    private func takeRetryRequest() -> Bool {
        let url = NoXcodePaths.retry(in: root)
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

    /// One timer for the oldest extension the agent added, or for the first
    /// extension removed in Safari to reach its week, whichever is sooner. A
    /// wall-clock deadline keeps counting while the Mac sleeps, like Safari's
    /// 24 hours.
    private func scheduleExpiryCheck() {
        expiryTimer?.cancel()
        expiryTimer = nil
        let checks = [AgentScheduler.nextExpiryCheck(addedAt: addedAt), nextRemovalDeletion()]
        guard let due = checks.compactMap({ $0 }).min() else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + due.timeIntervalSinceNow, leeway: .seconds(30))
        timer.setEventHandler { [weak self] in self?.expiryCheckFired() }
        timer.resume()
        expiryTimer = timer
    }

    /// When the next folder of an extension removed in Safari is due to be
    /// deleted. Read without the key: the deletion itself checks the list.
    /// One still there past its week wasn't deleted (or the list doesn't
    /// check out), and is looked at again in an hour.
    private func nextRemovalDeletion() -> Date? {
        let now = Date()
        return RemovedList.load(from: NoXcodePaths.removed(in: root)).entries
            .filter { FileManager.default.fileExists(atPath: NoXcodePaths.folder(for: $0.id, in: root).path) }
            .map { entry in
                let due = entry.removedAt.addingTimeInterval(RemovedList.keptFor)
                return due > now ? due : now.addingTimeInterval(60 * 60)
            }
            .min()
    }

    /// Deletes the folders of extensions removed in Safari a week ago or
    /// more, so they go even when the app isn't opened. The app removes their
    /// records and their entries in `removed.json` the next time it checks;
    /// until then the entries keep them off the list. Only a list that checks
    /// out is acted on.
    private func deleteExpiredRemovals() {
        let url = NoXcodePaths.removed(in: root)
        guard !RemovedList.load(from: url).expired(now: Date()).isEmpty,
              let list = RemovedList.loadVerified(from: url, key: listKeys.read()) else { return }
        for entry in list.expired(now: Date()) {
            let folder = NoXcodePaths.folder(for: entry.id, in: root)
            guard FileManager.default.fileExists(atPath: folder.path) else { continue }
            do {
                try FileManager.default.removeItem(at: folder)
                log.info("Deleted an extension removed in Safari a week ago")
            } catch {
                log.error("Couldn't delete an extension removed in Safari: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func expiryCheckFired() {
        deleteExpiredRemovals()
        // Set the ones that are due aside until the run they trigger has
        // looked; keeping them would fire this again straight away. The run
        // adds back the ones Safari dropped, and `finish` starts the clock
        // again for the ones it still has.
        let now = Date()
        let due = addedAt.filter { $0.value.addingTimeInterval(AgentScheduler.expiryCheckDelay) <= now }
        // Only a deletion was due.
        guard !due.isEmpty else {
            scheduleExpiryCheck()
            return
        }
        dueIDs.formUnion(due.keys)
        addedAt = addedAt.filter { due[$0.key] == nil }
        saveSession()
        scheduleExpiryCheck()
        log.info("Extensions added 24 hours ago may be gone; checking")
        send(.expiryDue)
    }

    private func send(_ event: AgentEvent, safariFrontmost: Bool? = nil) {
        perform(handle(event, safariFrontmost: safariFrontmost))
    }

    private func handle(_ event: AgentEvent, safariFrontmost: Bool? = nil) -> AgentAction {
        scheduler.handle(event, safariFrontmost: safariFrontmost ?? Self.safariIsFrontmost, screenLocked: screenLocked)
    }

    private func perform(_ action: AgentAction) {
        switch action {
        case .none:
            break
        case .start(let trigger):
            begin(trigger)
        case .waitForActivation:
            log.info("A run is due; waiting for Safari to come forward")
        case .retryAfter(let delay):
            log.info("Trying the run again in \(delay, privacy: .public) s")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.send(.retryDue) }
        }
    }

    // MARK: - Runs out

    private func begin(_ trigger: RestoreTrigger) {
        let ax = AXIsProcessTrusted()
        let post = CGPreflightPostEventAccess()
        log.info("Starting run (\(String(describing: trigger), privacy: .public)): accessibility \(ax), post events \(post)")
        guard ax, post else {
            log.error("Missing accessibility or post-event access; skipping the run")
            finish(AgentStatus(lastRun: Date(), result: .failed, error: ax ? "postEvents" : "accessibility", missing: []),
                   transient: false, passwordRejected: false)
            return
        }
        // Safari starts a launch with none of them loaded.
        let launched = trigger == .safariLaunched
        // Nothing has been added yet, so whatever Safari says was removed is
        // the user's doing. These stay out of this run, without waiting for
        // the app to take them off the list.
        safariStateChangedDuringRun = false
        let removed = checkRemovals(safariHasAddedBack: !launched)
        // A run already going when the check fired may have read Safari's
        // list too early, so the due ones belong to the next run to start.
        runDueIDs = dueIDs
        dueIDs = []
        let sessionAdded: Set<UUID>? = launched ? [] : knowsSession ? Set(addedAt.keys) : nil
        let expiring = launched ? [] : runDueIDs
        let passwords = self.passwords
        let root = self.root
        let listURL = NoXcodePaths.list(in: root)
        // Without the key nothing on the list can be trusted, and the run
        // fails before it touches Safari.
        let listKey = listKeys.read()
        let hadPassword = passwords.read() != nil
        let signals = safariSignals
        let log = self.log
        let logLine = { (line: String) in log.info("\(line, privacy: .public)") }
        Task.detached { [weak self] in
            let driver = AXSafariDriver.live(safariReady: { signals.ready },
                                             safariTerminated: { signals.hasTerminated($0) },
                                             log: logLine)
            let run = RestoreRun(driver: driver,
                                 passwords: passwords,
                                 root: root,
                                 list: {
                                     TemporaryList.loadVerified(from: listURL, key: listKey).map { list in
                                         var list = list
                                         list.extensions.removeAll { removed.contains($0.id) }
                                         return list
                                     }
                                 },
                                 folderExists: { FileManager.default.fileExists(atPath: $0) },
                                 treeHash: TreeHash.of,
                                 now: Date.init,
                                 safariState: { SafariExtensionState.load(from: SafariExtensionState.plistURL) },
                                 sessionAdded: sessionAdded,
                                 expiring: expiring,
                                 pause: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                                 log: logLine)
            let outcome = await run.run(trigger)
            // The run deletes a password Safari rejects, so a password that
            // was there before and is gone now was the wrong one.
            let rejected = hadPassword && passwords.read() == nil
            DispatchQueue.main.async {
                self?.finish(outcome.status, transient: outcome.transient, passwordRejected: rejected)
            }
        }
    }

    private func finish(_ status: AgentStatus, transient: Bool, passwordRejected: Bool) {
        log.info("Run finished: \(status.result.rawValue, privacy: .public) \(status.error ?? "", privacy: .public)")
        let busy = status.result == .failed && status.error == "busy"
        let action = handle(busy ? .runBusy : transient ? .runFailedTransient : .runFinished)
        if case .retryAfter = action {
            // The retry reports for both. The due ones it still has to look at.
            dueIDs.formUnion(runDueIDs.subtracting(status.added))
        } else {
            do {
                try status.save(to: NoXcodePaths.status(in: root))
            } catch {
                log.error("Couldn't save the status: \(error.localizedDescription, privacy: .public)")
            }
            if let message = Self.message(for: status, passwordRejected: passwordRejected) {
                notifier.post(message)
            }
        }
        // A run that ends after Safari quit added to a session that's gone.
        if scheduler.safariRunning {
            let now = Date()
            for id in status.added {
                addedAt[id] = now
                lastAdded[id] = now
            }
            // Due ones Safari still had need tracking again, or one it drops
            // a little later than the check would never be put back.
            for id in AgentScheduler.alreadyLoaded(runDueIDs, after: status) { addedAt[id] = now }
            if !knowsSession, status.result == .loaded {
                // The run read Settings → Extensions, so what it didn't need
                // to add is loaded. Unless an earlier agent recorded when
                // this session got them, their 24 hours count from now.
                for id in AgentScheduler.alreadyLoaded(listedIDs, after: status) where addedAt[id] == nil {
                    addedAt[id] = now
                }
                knowsSession = true
            }
        }
        runDueIDs = []
        // With another run about to start, that one looks at Safari first.
        if safariStateChangedDuringRun, !scheduler.running {
            safariStateChangedDuringRun = false
            checkRemovals(safariHasAddedBack: true)
        }
        addedAt = addedAt.filter { listedIDs.contains($0.key) }
        lastAdded = lastAdded.filter { listedIDs.contains($0.key) }
        saveSession()
        scheduleExpiryCheck()
        perform(action)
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
            case "accessibility", "postEvents": return .accessibility
            // Safari quit during the run; its next launch runs again.
            case "safariQuit": return nil
            // The user was busy elsewhere; the run tries again when Safari
            // comes forward.
            case "busy": return nil
            default: return .failed
            }
        }
    }
}
