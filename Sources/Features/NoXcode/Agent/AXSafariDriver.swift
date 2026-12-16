import AppKit
import ApplicationServices

/// Drives Safari Settings → Developer → "Add Temporary Extension…" through
/// the accessibility API.
///
/// Controls are found by identifier where Safari has one, otherwise by role
/// and position; English titles are only a fallback for layouts that don't
/// match Safari 27.3's. Two steps need real input because Safari ignores the
/// accessibility equivalent: the click on Add (an AX press there trips the
/// "an app or service interfered with clicking" prompt) and the Return that
/// submits the password. Both wait on a `RealInputGuard` first, and both bring
/// the Settings window in front of Safari's other windows if it isn't key.
final class AXSafariDriver: SafariDriver {
    static let safariBundleID = "com.apple.Safari"

    /// Builds the guard for one real click or keypress. The closure it gets
    /// says whether the window about to receive the input is Safari's key
    /// window: the Settings window for the click, the password sheet for the
    /// Return.
    typealias GuardFactory = (_ targetIsKey: @escaping () -> Bool) -> RealInputGuard

    /// Every staged extension is a `Temporary/<id>/` folder, so they're
    /// siblings and one picker selection can take them all.
    let acceptsMultipleFolders = true

    /// Set once a password went into the unlock sheet, so a field emptied
    /// afterwards reads as Safari rejecting it.
    var passwordFilled = false

    private let makeGuard: GuardFactory
    /// Safari's extension state, nil when it can't be read. It tells when
    /// Safari has taken the folders handed to it.
    private let safariState: () -> SafariExtensionState?
    private let stepTimeout: TimeInterval

    init(guard makeGuard: @escaping GuardFactory,
         safariState: @escaping () -> SafariExtensionState?,
         stepTimeout: TimeInterval = 5) {
        self.makeGuard = makeGuard
        self.safariState = safariState
        self.stepTimeout = stepTimeout
    }

    static func live() -> AXSafariDriver {
        AXSafariDriver(guard: { targetIsKey in
            RealInputGuard(
                secondsSinceInput: {
                    // kCGAnyInputEventType. `.null` reports the time since a
                    // null event, which never happens, so it never looks recent.
                    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEvent)
                },
                safariFrontmost: { safariIsFrontmost },
                targetIsKey: targetIsKey,
                sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                now: Date.init
            )
        }, safariState: { SafariExtensionState.load(from: SafariExtensionState.plistURL) })
    }

    private static let anyInputEvent = CGEventType(rawValue: ~0)!

    // MARK: - SafariDriver

    func waitForUsableSafari() async -> Bool {
        while true {
            guard let app = Self.runningSafari() else { return false }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
               !Self.windows(of: Self.element(for: app)).isEmpty {
                return true
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    func openDeveloperSettings() async throws -> Bool {
        let safari = try Self.safari()
        if Self.settingsWindow(in: safari) != nil {
            try await showDeveloperPane(step: "openDeveloperSettings")
            return true
        }
        guard let item = Self.settingsMenuItem(in: safari) else {
            throw DriverError.controlNotFound("Settings menu item")
        }
        item.perform("AXPress")
        _ = try await poll("openDeveloperSettings") { Self.settingsWindow(in: try Self.safari()) }
        try await showDeveloperPane(step: "openDeveloperSettings")
        return false
    }

    func dismissLeftoverUnlockSheet() async throws {
        guard let window = Self.settingsWindow(in: try Self.safari()) else { return }
        try await dismissUnlockSheet(on: window, step: "dismissLeftoverUnlockSheet")
    }

    func temporaryExtensionNames() async throws -> [String] {
        let step = "temporaryExtensionNames"
        let safari = try Self.safari()
        guard let window = Self.settingsWindow(in: safari) else { throw DriverError.controlNotFound("Settings window") }
        if Self.extensionsView(in: window) == nil {
            guard let button = Self.toolbarButton(in: window, index: 8, englishTitle: "Extensions") else {
                throw DriverError.controlNotFound("Extensions toolbar button")
            }
            button.perform("AXPress")
        }
        // The list fills in a moment after the pane appears. One that stays
        // empty has no extensions at all.
        let switched = Date()
        let cells = try await poll(step) { () -> [AXUIElement]? in
            guard let view = Self.settingsWindow(in: try Self.safari()).flatMap(Self.extensionsView),
                  let table = view.first(where: { $0.role == "AXTable" || $0.role == "AXOutline" })
            else { return nil }
            let cells = table.all(maxDepth: 3) { $0.role == "AXCell" }
            return cells.isEmpty && Date().timeIntervalSince(switched) < 1 ? nil : cells
        }
        let names = Self.temporaryNames(in: cells)
        try await showDeveloperPane(step: step)
        return names
    }

    func pressAddTemporaryExtension() async throws -> UnlockSheet {
        passwordFilled = false
        try await showDeveloperPane(step: "add")
        let safari = try Self.safari()
        guard let window = Self.settingsWindow(in: safari) else { throw DriverError.controlNotFound("Settings window") }
        guard Self.addButton(in: window) != nil else {
            throw DriverError.controlNotFound("Add Temporary Extension button")
        }

        return try await sendRealInput(
            "add",
            raising: window,
            targetIsKey: { safari.element("AXFocusedWindow").map { $0.isSame(as: window) } ?? false },
            send: {
                // Read the frame only now: the window may have moved during the wait.
                guard let frame = Self.addButton(in: window)?.frame else {
                    throw DriverError.controlNotFound("Add Temporary Extension button")
                }
                await Self.click(at: CGPoint(x: frame.midX, y: frame.midY))
            },
            effect: { () -> UnlockSheet? in
                let safari = try Self.safari()
                let settings = Self.settingsWindow(in: safari)
                if let sheet = settings.flatMap(Self.unlockSheet) {
                    return Self.passwordField(in: sheet) != nil ? .password : .touchID
                }
                if Self.openPanel(in: safari) != nil { return .alreadyUnlocked }
                if Self.coreauthaWindowIsShowing() { return .confirmOnly }
                return nil
            }
        )
    }

    func choosePasswordEntry() async throws {
        let sheet = try currentUnlockSheet()
        if Self.passwordField(in: sheet) != nil { return }
        // The sheet's buttons, in order, are "Enter Password…" and "Cancel".
        guard let enter = sheet.first(maxDepth: 4, where: { $0.role == "AXButton" }) else {
            throw DriverError.controlNotFound("Enter Password button")
        }
        enter.perform("AXPress")
        _ = try await poll("choosePasswordEntry") { Self.passwordField(in: try self.currentUnlockSheet()) }
    }

    func fillPassword(_ password: String) async throws {
        // Right after "Enter Password…" the sheet is still switching over: the
        // field can be missing for a moment, refuse the write, or come back
        // empty. Keep looking it up and writing until a write reads back.
        // Writing AXValue replaces the contents, so a second write is harmless.
        var written = false
        let filled = try await poll { () -> Bool? in
            guard let field = Self.settingsWindow(in: try Self.safari())
                .flatMap(Self.unlockSheet).flatMap(Self.passwordField)
            else { return nil }
            // A secure field reads back as bullets, never the password itself.
            if written, !(field.string("AXValue") ?? "").isEmpty { return true }
            field.set("AXFocused", to: true as CFBoolean)
            written = field.set("AXValue", to: password as CFString)
            return nil
        }
        guard filled != nil else { throw DriverError.controlNotFound("password field") }
        passwordFilled = true
    }

    func submitPassword() async throws -> Bool {
        let safari = try Self.safari()
        let sheet = try currentUnlockSheet()
        guard Self.passwordField(in: sheet) != nil else { throw DriverError.controlNotFound("password field") }

        // Safari ignores an AX press on OK, AXConfirm and a Return posted to
        // its process; only a Return through the HID tap submits.
        //
        // Sending the password twice is what the run must never do, so a
        // Return is only sent again when nothing changed at all: the sheet is
        // still up and the field still holds the password with the caret at
        // its end. Any sign of the field being emptied or selected ends this,
        // even a passing one; whether it meant a rejection is for
        // `unlockOutcome` to decide.
        do {
            _ = try await sendRealInput(
                "submitPassword",
                raising: Self.settingsWindow(in: safari),
                targetIsKey: {
                    guard let window = Self.settingsWindow(in: safari),
                          let sheet = Self.unlockSheet(on: window),
                          Self.passwordField(in: sheet) != nil,
                          let focused = safari.element("AXFocusedWindow")
                    else { return false }
                    return focused.isSame(as: window) || focused.isSame(as: sheet)
                },
                send: { Self.postKey(0x24) },
                effect: { () -> Bool? in
                    let safari = try Self.safari()
                    if Self.openPanel(in: safari) != nil { return true }
                    guard let sheet = Self.settingsWindow(in: safari).flatMap(Self.unlockSheet),
                          let field = Self.passwordField(in: sheet)
                    else { return true }
                    return Self.passwordWasRejected(field) ? true : nil
                }
            )
            return true
        } catch DriverError.notReady {
            return false
        }
    }

    func unlockOutcome(waitingUpTo seconds: TimeInterval) async throws -> UnlockOutcome {
        var watch = UnlockWatch()
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let now = Date()
            if let outcome = watch.observe(try currentUnlockSight(), at: now) {
                // A rejection is reported once: after it only the user can
                // type a new password. A cancelled sheet took the field with it.
                if outcome == .rejected || outcome == .cancelled { passwordFilled = false }
                return outcome
            }
            // A look that's still being timed gets to finish, so a wrong
            // password or a cancel near the deadline isn't missed.
            if now >= deadline, !watch.judging { return .stillOpen }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private func currentUnlockSight() throws -> UnlockWatch.Sight {
        let safari = try Self.safari()
        let settings = Self.settingsWindow(in: safari)
        guard let sheet = settings.flatMap(Self.unlockSheet) else {
            if Self.openPanel(in: safari) != nil { return .unlocked }
            // Unsigned extensions now allowed with no sheet up means the
            // picker is on its way. While the "interfered with clicking"
            // prompt is up, the setting was already on and proves nothing,
            // and the sheet being gone doesn't mean it was cancelled.
            if Self.coreauthaWindowIsShowing() { return .undecided }
            let allowed = settings.map { Self.unsignedExtensionsAllowed(in: $0) } ?? false
            return allowed ? .unlocked : .gone
        }
        if passwordFilled, let field = Self.passwordField(in: sheet), Self.passwordWasRejected(field) {
            return .rejectedLook
        }
        return .undecided
    }

    /// One folder is chosen by going into it and pressing Select. Several
    /// sibling folders are chosen by going to their parent and selecting
    /// their rows. This throws `controlNotFound("multiSelect")`, so the caller
    /// can add them one by one, when the selection doesn't read back as
    /// exactly those folders (the picker is cancelled) or when Safari answers
    /// Select with an alert instead of loading them (the alert is dismissed).
    func chooseFolders(_ paths: [String]) async throws {
        let step = "chooseFolders"
        let panel = try await poll(step) { Self.openPanel(in: try Self.safari()) }
        do {
            if paths.count == 1 {
                try await goTo(paths[0], in: panel, step: step)
                try await pressSelect(in: panel, step: step)
            } else {
                try await selectSiblings(paths, in: panel, step: step)
                try await pressSelectExpectingNoAlert(paths, in: panel, step: step)
            }
        } catch DriverError.safariQuit {
            throw DriverError.safariQuit
        } catch {
            // Settings may have been open before the run, in which case
            // nothing closes it afterwards; the picker the run opened must
            // still go.
            try? await dismissOpenPanel()
            throw error
        }
    }

    /// Shows `path`'s contents in the picker.
    private func goTo(_ path: String, in panel: AXUIElement, step: String) async throws {
        let safari = try Self.safari()
        // The picker runs in a separate process and takes keys only as the key
        // window: ⇧⌘G posted to Safari's process goes nowhere, and an AX press
        // on the go-to sheet's buttons is ignored. Both keys are real input.
        let panelIsKey = { () -> Bool in
            guard let focused = safari.element("AXFocusedWindow") else { return false }
            return focused.isSame(as: panel) || panel.children.contains { $0.role == "AXSheet" && $0.isSame(as: focused) }
        }
        let folderName = (path as NSString).lastPathComponent
        let folderShowing = { () -> Bool in
            let shown = panel.first(maxDepth: 2) { $0.identifier == "where popup" }?.string("AXValue")
            return shown == folderName || shown == FileManager.default.displayName(atPath: path)
        }

        let field = try await sendRealInput(
            step,
            targetIsKey: panelIsKey,
            send: { Self.postKey(0x05, flags: [.maskCommand, .maskShift]) },
            effect: { Self.goToField(in: panel) }
        )
        guard field.set("AXValue", to: path as CFString) else { throw DriverError.controlNotFound("go to folder field") }

        _ = try await sendRealInput(
            step,
            targetIsKey: panelIsKey,
            send: { Self.postKey(0x24) },
            effect: { Self.goToField(in: panel) == nil ? true : nil }
        )

        // The go-to sheet also closes when something else dismissed it, so
        // make sure the picker really is in the folder before going on.
        _ = try await poll(step) { folderShowing() ? true : nil }
    }

    /// Goes to the folders' parent and selects their rows in the file list.
    /// The selection is read back, and anything but exactly these folders
    /// throws `controlNotFound("multiSelect")` before Select is pressed.
    private func selectSiblings(_ paths: [String], in panel: AXUIElement, step: String) async throws {
        let multiSelect = DriverError.controlNotFound("multiSelect")
        let parents = Set(paths.map { ($0 as NSString).deletingLastPathComponent })
        guard parents.count == 1, let parent = parents.first else { throw multiSelect }
        let wanted = paths.map { ($0 as NSString).lastPathComponent }
        guard Set(wanted).count == wanted.count else { throw multiSelect }

        try await goTo(parent, in: panel, step: step)

        // The list fills in a moment after the picker gets there.
        guard let found = try await poll({ Self.fileList(in: panel, rows: wanted) }) else { throw multiSelect }
        let list = found.list
        guard list.set("AXSelectedRows", to: found.rows as CFArray) else { throw multiSelect }
        let selectedExactly = { () -> Bool in
            let names = list.elements("AXSelectedRows").map(Self.rowName)
            return names.count == wanted.count && Set(names) == Set(wanted)
        }
        guard try await poll({ selectedExactly() ? true : nil }) != nil else { throw multiSelect }
        // A list still settling can drop or change the selection right after
        // it read back, so it has to hold for a second look.
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard selectedExactly() else { throw multiSelect }
    }

    /// How long Safari gets, after the picker closes, to show an alert about
    /// the folders it was handed.
    static let alertWait: TimeInterval = 1

    /// Presses Select after a multi-select of `paths`. Safari may answer with
    /// an alert instead of loading the folders, for instance when it took the
    /// open folder itself and found no extension in it. The alert is
    /// dismissed with its default button and this throws
    /// `controlNotFound("multiSelect")`. The wait for an alert ends early once
    /// Safari's state shows it took every folder.
    private func pressSelectExpectingNoAlert(_ paths: [String], in panel: AXUIElement, step: String) async throws {
        guard let select = panel.first(maxDepth: 4, where: { $0.identifier == "OKButton" }) else {
            throw DriverError.controlNotFound("Select button")
        }
        let folders = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let before = safariState()
        select.perform("AXPress")
        enum Answer { case closed, alert(AXUIElement) }
        let answer = try await poll(step) { () -> Answer? in
            let safari = try Self.safari()
            if let alert = Self.alert(in: safari) { return .alert(alert) }
            return Self.openPanel(in: safari) == nil ? .closed : nil
        }
        let alert: AXUIElement
        switch answer {
        case .alert(let shown):
            alert = shown
        case .closed:
            // An alert about the folders comes up a moment after the picker goes.
            let after = try await waitFor(upTo: Self.alertWait) { () -> Answer? in
                if let shown = Self.alert(in: try Self.safari()) { return .alert(shown) }
                guard let before, let now = safariState(), now.newlyInstalled(folders, since: before) else {
                    return nil
                }
                return .closed
            }
            guard case .alert(let shown) = after else { return }
            alert = shown
        }
        let button = alert.element("AXDefaultButton") ?? alert.first(maxDepth: 4) { $0.role == "AXButton" }
        guard let button else { throw DriverError.controlNotFound("alert button") }
        button.perform("AXPress")
        _ = try await poll(step) { Self.alert(in: try Self.safari()) == nil ? true : nil }
        throw DriverError.controlNotFound("multiSelect")
    }

    private func pressSelect(in panel: AXUIElement, step: String) async throws {
        guard let select = panel.first(maxDepth: 4, where: { $0.identifier == "OKButton" }) else {
            throw DriverError.controlNotFound("Select button")
        }
        select.perform("AXPress")
        _ = try await poll(step) { Self.openPanel(in: try Self.safari()) == nil ? true : nil }
    }

    /// Closes Settings, first dismissing anything attached to it: the folder
    /// picker (and its go-to sheet) or the unlock sheet. Settings won't close
    /// while either is up. Safari's "interfered with clicking" prompt belongs
    /// to the system, not Settings, and is left to the user.
    func closeSettings() async throws {
        let safari = try Self.safari()
        guard let window = Self.settingsWindow(in: safari) else { return }
        try await dismissOpenPanel()
        try await dismissUnlockSheet(on: window, step: "closeSettings")
        guard let close = window.element("AXCloseButton") else { throw DriverError.controlNotFound("Settings close button") }
        close.perform("AXPress")
        _ = try await poll("closeSettings") { Self.settingsWindow(in: try Self.safari()) == nil ? true : nil }
    }

    /// Cancels the folder picker if it's open. An AX press on its Cancel
    /// button works even with the go-to sheet up and Safari in the
    /// background, so a run that failed because the user switched away still
    /// cleans up. Real Escapes (go-to sheet, then picker) are the fallback.
    private func dismissOpenPanel() async throws {
        let step = "closeSettings"
        let safari = try Self.safari()
        guard let panel = Self.openPanel(in: safari) else { return }
        let panelGone = { () throws -> Bool? in Self.openPanel(in: try Self.safari()) == nil ? true : nil }
        panel.first(maxDepth: 4) { $0.identifier == "CancelButton" }?.perform("AXPress")
        if try await waitFor(upTo: stepTimeout, panelGone) != nil { return }

        let panelIsKey = { () -> Bool in
            guard let focused = safari.element("AXFocusedWindow") else { return false }
            return focused.isSame(as: panel) || panel.children.contains { $0.role == "AXSheet" && $0.isSame(as: focused) }
        }
        if Self.goToField(in: panel) != nil {
            _ = try await sendRealInput(
                step,
                targetIsKey: panelIsKey,
                send: { Self.postKey(Self.escapeKey) },
                effect: { Self.goToField(in: panel) == nil ? true : nil }
            )
        }
        _ = try await sendRealInput(step, targetIsKey: panelIsKey,
                                    send: { Self.postKey(Self.escapeKey) }, effect: panelGone)
    }

    /// Cancels the unlock sheet if it's up: an AX press on its Cancel button,
    /// or a real Escape when Safari ignores that.
    private func dismissUnlockSheet(on window: AXUIElement, step: String) async throws {
        let safari = try Self.safari()
        guard let sheet = Self.unlockSheet(on: window) else { return }
        let sheetGone = { () throws -> Bool? in
            Self.settingsWindow(in: try Self.safari()).flatMap(Self.unlockSheet) == nil ? true : nil
        }
        // The Touch ID sheet's buttons are "Enter Password…" then "Cancel".
        let buttons = sheet.all(maxDepth: 4) { $0.role == "AXButton" }
        let cancel = buttons.first { $0.identifier?.contains("Cancel") == true || $0.title == "Cancel" }
            ?? (buttons.count == 2 && Self.passwordField(in: sheet) == nil ? buttons[1] : nil)
        cancel?.perform("AXPress")
        if try await waitFor(upTo: stepTimeout, sheetGone) != nil { return }
        _ = try await sendRealInput(
            step,
            raising: window,
            targetIsKey: {
                guard let focused = safari.element("AXFocusedWindow"),
                      let sheet = Self.settingsWindow(in: safari).flatMap(Self.unlockSheet)
                else { return false }
                return focused.isSame(as: window) || focused.isSame(as: sheet)
            },
            send: { Self.postKey(Self.escapeKey) },
            effect: sheetGone
        )
    }

    // MARK: - Steps

    /// How many times one real input is sent before its step gives up.
    static let inputAttempts = 3
    private static let escapeKey: CGKeyCode = 0x35

    /// Sends one real click or keypress and waits for what it should cause.
    ///
    /// The guard checks focus and then the event goes out, so focus can move
    /// in between and the input lands somewhere else. An input whose `effect`
    /// doesn't show within `stepTimeout` is sent again behind a fresh guard,
    /// up to `inputAttempts` times; then this throws `timeout(step)`. An
    /// effect that's already there (from a previous attempt that was only
    /// slow) counts, and stops the next send.
    ///
    /// When `window` is given and isn't key, it's brought forward first; see
    /// `bringingForward`. Throws `notReady(step)` if the guard gave up
    /// waiting for the user, Safari or the target.
    private func sendRealInput<T>(
        _ step: String,
        raising window: AXUIElement? = nil,
        targetIsKey: @escaping () -> Bool,
        send: () async throws -> Void,
        effect: () throws -> T?
    ) async throws -> T {
        for attempt in 0..<Self.inputAttempts {
            if attempt > 0, let value = try effect() { return value }
            guard await makeGuard(Self.bringingForward(window, until: targetIsKey)).waitUntilReady() else {
                throw DriverError.notReady(step)
            }
            try await send()
            if let value = try await poll(effect) { return value }
        }
        throw DriverError.timeout(step)
    }

    /// Wraps `targetIsKey` so a Settings window that isn't key gets raised
    /// among Safari's own windows. Settings left open from an earlier run sits
    /// behind a browser window and would otherwise never become key.
    ///
    /// The guard only asks once the user is idle, and this only raises while
    /// Safari is already in front, so Safari never gets activated and no other
    /// app is touched. It raises once per wait: someone who clicks back into a
    /// browser window afterwards is using Safari, and the guard waits for them.
    private static func bringingForward(_ window: AXUIElement?,
                                        until targetIsKey: @escaping () -> Bool) -> () -> Bool {
        guard let window else { return targetIsKey }
        var raised = false
        return {
            if targetIsKey() { return true }
            guard !raised, safariIsFrontmost else { return false }
            raised = true
            window.set("AXMain", to: true as CFBoolean)
            window.perform("AXRaise")
            return targetIsKey()
        }
    }

    /// Like `poll(_:_:)`, but nil instead of throwing when time runs out.
    private func poll<T>(_ probe: () throws -> T?) async throws -> T? {
        try await waitFor(upTo: stepTimeout) { () -> T? in
            _ = try Self.runningSafariOrThrow()
            return try probe()
        }
    }

    /// Waits up to `stepTimeout` for `probe`, throwing `timeout(step)` when it
    /// runs out and `safariQuit` as soon as Safari is gone.
    private func poll<T>(_ step: String, _ probe: () throws -> T?) async throws -> T {
        let value = try await waitFor(upTo: stepTimeout) { () -> T? in
            _ = try Self.runningSafariOrThrow()
            return try probe()
        }
        guard let value else { throw DriverError.timeout(step) }
        return value
    }

    private func showDeveloperPane(step: String) async throws {
        guard let window = Self.settingsWindow(in: try Self.safari()) else {
            throw DriverError.controlNotFound("Settings window")
        }
        if Self.developerView(in: window) != nil { return }
        guard let button = Self.toolbarButton(in: window, index: 10, englishTitle: "Developer") else {
            throw DriverError.controlNotFound("Developer toolbar button")
        }
        button.perform("AXPress")
        _ = try await poll(step) { () -> AXUIElement? in
            Self.settingsWindow(in: try Self.safari()).flatMap(Self.developerView)
        }
    }

    private func currentUnlockSheet() throws -> AXUIElement {
        guard let sheet = Self.settingsWindow(in: try Self.safari()).flatMap(Self.unlockSheet) else {
            throw DriverError.controlNotFound("unlock sheet")
        }
        return sheet
    }

    /// A key press through the HID tap, as if from the keyboard.
    private static func postKey(_ key: CGKeyCode, flags: CGEventFlags = []) {
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: keyDown)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    /// A left click through the HID tap, as if from the trackpad. The pointer
    /// goes back where it was afterwards.
    private static func click(at point: CGPoint) async {
        let source = CGEventSource(stateID: .hidSystemState)
        let original = CGEvent(source: nil)?.location
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: 1)
            event?.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if let original {
            try? await Task.sleep(nanoseconds: 100_000_000)
            CGWarpMouseCursorPosition(original)
        }
    }

    // MARK: - Finding Safari's windows and controls

    static var safariIsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == safariBundleID
    }

    static func runningSafari() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: safariBundleID).first { !$0.isTerminated }
    }

    private static func runningSafariOrThrow() throws -> NSRunningApplication {
        guard let app = runningSafari() else { throw DriverError.safariQuit }
        return app
    }

    static func safari() throws -> AXUIElement {
        element(for: try runningSafariOrThrow())
    }

    static func element(for app: NSRunningApplication) -> AXUIElement {
        AXUIElementCreateApplication(app.processIdentifier)
    }

    /// Safari's windows. While the screen is locked AX can hand back the
    /// application itself here, so anything that isn't a window is dropped.
    static func windows(of safari: AXUIElement) -> [AXUIElement] {
        safari.elements("AXWindows").filter { $0.role == "AXWindow" }
    }

    /// The Settings window: its toolbar holds only pane buttons, and the
    /// window is named after the selected pane. A browser window's toolbar
    /// also holds groups and the address field.
    static func settingsWindow(in safari: AXUIElement) -> AXUIElement? {
        windows(of: safari).first { window in
            guard let toolbar = window.children.first(where: { $0.role == "AXToolbar" }) else { return false }
            let buttons = toolbar.children
            guard buttons.count >= 10, buttons.allSatisfy({ $0.role == "AXButton" }) else { return false }
            return buttons.contains { $0.title != nil && $0.title == window.title }
        }
    }

    /// A pane button in the Settings toolbar. Safari 27.3 has 12 buttons and
    /// none has an identifier; with a different count, fall back to the title.
    private static func toolbarButton(in window: AXUIElement, index: Int, englishTitle: String) -> AXUIElement? {
        guard let toolbar = window.children.first(where: { $0.role == "AXToolbar" }) else { return nil }
        let buttons = toolbar.children
        if buttons.count == 12 { return buttons[index] }
        return buttons.first { $0.title == englishTitle }
    }

    private static func developerView(in window: AXUIElement) -> AXUIElement? {
        window.first(maxDepth: 4) { $0.identifier == "SafariDeveloperPreferencesView" }
    }

    private static func extensionsView(in window: AXUIElement) -> AXUIElement? {
        window.first(maxDepth: 4) { $0.identifier == "SafariExtensionsPreferencesView" }
    }

    private static func addButton(in window: AXUIElement) -> AXUIElement? {
        developerView(in: window)?.first(maxDepth: 3) { $0.identifier == "AddTemporaryExtensionButton" }
    }

    /// "Allow unsigned extensions" has only a generated identifier. It's the
    /// 8th of the Developer pane's 9 checkboxes.
    private static func unsignedExtensionsAllowed(in window: AXUIElement) -> Bool {
        guard let view = developerView(in: window) else { return false }
        let boxes = view.children.filter { $0.role == "AXCheckBox" }
        let box = boxes.count == 9 ? boxes[7] : boxes.first { $0.title == "Allow unsigned extensions" }
        return (box?.attribute("AXValue") as? NSNumber)?.intValue == 1
    }

    /// Safari ▸ Settings…, found by identifier, then by its ⌘, shortcut.
    private static func settingsMenuItem(in safari: AXUIElement) -> AXUIElement? {
        guard let menuBar = safari.element("AXMenuBar") else { return nil }
        let menus = menuBar.children.compactMap { $0.children.first { $0.role == "AXMenu" } }
        let appMenu = menus.first { $0.identifier == "ApplicationMenu" } ?? (menus.count > 1 ? menus[1] : nil)
        guard let items = appMenu?.children else { return nil }
        return items.first { $0.identifier == "Preferences" }
            ?? items.first { $0.string("AXMenuItemCmdChar") == "," }
    }

    private static func unlockSheet(on window: AXUIElement) -> AXUIElement? {
        window.children.first { $0.role == "AXSheet" }
    }

    private static func passwordField(in sheet: AXUIElement) -> AXUIElement? {
        sheet.first(maxDepth: 4) { $0.role == "AXTextField" }
    }

    /// A wrong password shakes the sheet and selects the whole field, ready
    /// for the next try. Filling it leaves the caret at the end instead.
    private static func passwordWasRejected(_ field: AXUIElement) -> Bool {
        let length = ((field.string("AXValue") ?? "") as NSString).length
        guard length > 0 else { return true }
        guard let value = field.attribute("AXSelectedTextRange"), CFGetTypeID(value) == AXValueGetTypeID() else {
            return false
        }
        var selection = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &selection) else { return false }
        return selection.location == 0 && selection.length == length
    }

    /// The folder picker window.
    private static func openPanel(in safari: AXUIElement) -> AXUIElement? {
        windows(of: safari).first { $0.identifier == "open-panel" }
    }

    /// An alert Safari shows in place of loading what the picker returned: a
    /// sheet on the picker other than its go-to sheet, a sheet on Settings
    /// once the unlock sheet is long gone, or a dialog window of its own.
    private static func alert(in safari: AXUIElement) -> AXUIElement? {
        let windows = windows(of: safari)
        if let panel = windows.first(where: { $0.identifier == "open-panel" }),
           let sheet = panel.children.first(where: { $0.role == "AXSheet" && $0.identifier != "GoToWindow" }) {
            return sheet
        }
        let settings = settingsWindow(in: safari)
        if let sheet = settings.flatMap(unlockSheet) { return sheet }
        return windows.first { window in
            window.identifier != "open-panel" && !window.isSame(as: settings)
                && (window.subrole == "AXDialog" || window.subrole == "AXSystemDialog")
        }
    }

    /// The picker's file list (an outline in list view, one per column in
    /// column view) holding a row for every name, with those rows in order.
    private static func fileList(in panel: AXUIElement,
                                 rows names: [String]) -> (list: AXUIElement, rows: [AXUIElement])? {
        let lists = panel.all { $0.role == "AXOutline" || $0.role == "AXTable" }
        for list in lists {
            let rows = list.elements("AXRows")
            let byName = Dictionary(rows.map { (rowName($0), $0) }, uniquingKeysWith: { first, _ in first })
            let matched = names.compactMap { byName[$0] }
            if matched.count == names.count { return (list, matched) }
        }
        return nil
    }

    /// The item name a file list row shows, from its first cell.
    private static func rowName(_ row: AXUIElement) -> String {
        let text = row.first(maxDepth: 3) { $0.role == "AXTextField" || $0.role == "AXStaticText" }
        return text?.string("AXValue") ?? ""
    }

    /// The text field of the picker's "Go to Folder" sheet, while it's open.
    private static func goToField(in panel: AXUIElement) -> AXUIElement? {
        panel.children.first { $0.role == "AXSheet" && $0.identifier == "GoToWindow" }?
            .first(maxDepth: 2) { $0.identifier == "PathTextField" }
    }

    /// Safari's "interfered with clicking" prompt belongs to the system's
    /// coreautha process, not Safari.
    private static func coreauthaWindowIsShowing() -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.contains { $0[kCGWindowOwnerName as String] as? String == "coreautha" }
    }

    /// Settings → Extensions lists extensions as table cells under section
    /// header cells ("Add Extensions", "Temporary", "Installed"). A header
    /// holds only an icon and its text; an extension's cell also holds its
    /// on/off checkbox.
    private static func temporaryNames(in cells: [AXUIElement]) -> [String] {
        var names: [String] = []
        var inTemporary = false
        for cell in cells {
            let text = cellText(cell)
            let isHeader = cell.first(maxDepth: 4) { $0.role == "AXCheckBox" } == nil
            if isHeader {
                if inTemporary { break }
                inTemporary = text == "Temporary"
            } else if inTemporary, let text {
                names.append(text)
            }
        }
        return names
    }

    private static func cellText(_ cell: AXUIElement) -> String? {
        if let title = cell.title, !title.isEmpty { return title }
        return cell.first(maxDepth: 3) { $0.role == "AXStaticText" }?.string("AXValue")
    }
}
