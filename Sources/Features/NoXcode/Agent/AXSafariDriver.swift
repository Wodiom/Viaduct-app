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
/// submits the password. Both wait on a `RealInputGuard` first, both bring
/// the Settings window in front of Safari's other windows if it isn't key, and
/// both go out under an `InputHold` so the user's own input can't cut in.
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
    /// The password a Return was just sent with, until `unlockOutcome` has
    /// judged it. Only then can the user's typing in the field spoil a try;
    /// while the user has the sheet, their typing is their own password.
    private var submittedPassword: String?

    private let makeGuard: GuardFactory
    private let hold: InputHold
    private let keyboard: KeyboardWatch
    /// Safari's extension state and when it was last written, nil when they
    /// can't be read. Together they tell when Safari has taken the folders
    /// handed to it.
    private let safariState: () -> SafariExtensionState?
    private let stateModified: () -> Date?
    /// True once Viaduct's own Safari extension has said Safari is up, since
    /// Safari's current launch. Only users with that extension on ever see it,
    /// so a window AX can see counts too.
    private let safariReady: () -> Bool
    /// Whether the system has said this Safari process terminated.
    private let safariTerminated: (pid_t) -> Bool
    private let log: (String) -> Void
    private let lookup: Lookup
    private let stepTimeout: TimeInterval
    /// The Safari process this run drives, set once it's found.
    private var pid: pid_t?

    /// How the driver finds Safari's process before it has one to drive.
    struct Lookup {
        /// Safari's pid, nil when it isn't running.
        var runningPID: () -> pid_t?
        var frontmostPID: () -> pid_t?
        /// Whether AX shows this process with at least one window.
        var hasWindow: (pid_t) -> Bool

        static var live: Lookup {
            Lookup(runningPID: { runningSafari()?.processIdentifier },
                   frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                   hasWindow: { !windows(of: AXUIElementCreateApplication($0)).isEmpty })
        }
    }

    init(guard makeGuard: @escaping GuardFactory,
         hold: InputHold,
         keyboard: KeyboardWatch,
         safariState: @escaping () -> SafariExtensionState?,
         stateModified: @escaping () -> Date?,
         safariReady: @escaping () -> Bool,
         safariTerminated: @escaping (pid_t) -> Bool,
         log: @escaping (String) -> Void,
         lookup: Lookup,
         stepTimeout: TimeInterval = 5) {
        self.makeGuard = makeGuard
        self.hold = hold
        self.keyboard = keyboard
        self.safariState = safariState
        self.stateModified = stateModified
        self.safariReady = safariReady
        self.safariTerminated = safariTerminated
        self.log = log
        self.lookup = lookup
        self.stepTimeout = stepTimeout
    }

    static func live(safariReady: @escaping () -> Bool = { false },
                     safariTerminated: @escaping (pid_t) -> Bool = { _ in false },
                     log: @escaping (String) -> Void = { _ in }) -> AXSafariDriver {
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
        }, hold: InputHold(tap: SessionEventTap(), cursor: SystemCursor(), now: Date.init),
        keyboard: .live,
        safariState: { SafariExtensionState.load(from: SafariExtensionState.plistURL) },
        stateModified: { SafariExtensionState.modificationDate(of: SafariExtensionState.plistURL) },
        safariReady: safariReady,
        safariTerminated: safariTerminated,
        log: log,
        lookup: .live)
    }

    private static let anyInputEvent = CGEventType(rawValue: ~0)!

    // MARK: - SafariDriver

    /// Safari is usable once it's in front and either Viaduct's extension
    /// said it's up or AX can see one of its windows. Right after a launch
    /// AX can take a while to show the windows; the extension's word comes
    /// sooner. The Safari found here is the one the rest of the run drives.
    func waitForUsableSafari() async -> Bool {
        while true {
            guard let found = lookup.runningPID() else { return false }
            if lookup.frontmostPID() == found {
                if safariReady() {
                    log("Safari is ready: Viaduct's extension said so")
                    pid = found
                    return true
                }
                if lookup.hasWindow(found) {
                    log("Safari is ready: it has a window")
                    pid = found
                    return true
                }
            }
            try? await Task.sleep(nanoseconds: Self.pollInterval)
        }
    }

    func openDeveloperSettings() async throws -> Bool {
        let safari = try currentSafari()
        if Self.settingsWindow(in: safari) != nil {
            try await showDeveloperPane(step: "openDeveloperSettings")
            return true
        }
        guard let item = Self.settingsMenuItem(in: safari) else {
            throw DriverError.controlNotFound("Settings menu item")
        }
        item.perform("AXPress")
        _ = try await poll("openDeveloperSettings") { Self.settingsWindow(in: try currentSafari()) }
        try await showDeveloperPane(step: "openDeveloperSettings")
        return false
    }

    func dismissLeftoverUnlockSheet() async throws {
        guard let window = Self.settingsWindow(in: try currentSafari()) else { return }
        try await dismissUnlockSheet(on: window, step: "dismissLeftoverUnlockSheet")
    }

    func temporaryExtensionNames() async throws -> [String] {
        let step = "temporaryExtensionNames"
        let safari = try currentSafari()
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
            guard let view = Self.settingsWindow(in: try currentSafari()).flatMap(Self.extensionsView),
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
        submittedPassword = nil
        try await showDeveloperPane(step: "add")
        let safari = try currentSafari()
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
                let safari = try currentSafari()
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
        // Keys typed between the fill and the Return go into the field and
        // spoil the password, so it waits for the user to stop typing first.
        let waitStart = Date()
        let quiet = await keyboard.waitForQuiet()
        let waited = Int(Date().timeIntervalSince(waitStart) * 1000)
        if !quiet {
            log("Typing went on for \(waited) ms; filling the password anyway")
        } else if waited > 0 {
            log("Waited \(waited) ms for typing to stop")
        }
        // Right after "Enter Password…" the sheet is still switching over: the
        // field can be missing for a moment, refuse the write, or come back
        // empty. Keep looking it up and writing until a write reads back.
        // Writing AXValue replaces the contents, so a second write is harmless.
        var written = false
        let filled = try await poll { () -> Bool? in
            guard let field = Self.settingsWindow(in: try currentSafari())
                .flatMap(Self.unlockSheet).flatMap(Self.passwordField)
            else { return nil }
            // A secure field reads back as bullets, never the password itself.
            if written, !(field.string("AXValue") ?? "").isEmpty { return true }
            field.set("AXFocused", to: true as CFBoolean)
            // Counted from each write, since a write replaces whatever was
            // typed before it.
            keyboard.markFilled()
            written = field.set("AXValue", to: password as CFString)
            return nil
        }
        guard filled != nil else { throw DriverError.controlNotFound("password field") }
        passwordFilled = true
    }

    func submitPassword(_ password: String) async throws -> Bool {
        let safari = try currentSafari()
        let sheet = try currentUnlockSheet()
        guard Self.passwordField(in: sheet) != nil else { throw DriverError.controlNotFound("password field") }

        // Whatever the user typed into the field since the fill goes in with
        // the password, so the field is checked just before each Return and
        // the password written again until it holds nothing else.
        let currentField = { () throws -> AXUIElement? in
            Self.settingsWindow(in: try self.currentSafari()).flatMap(Self.unlockSheet).flatMap(Self.passwordField)
        }
        let check = PasswordFieldCheck(
            password: password,
            read: { try currentField()?.string("AXValue") },
            write: {
                guard let field = try currentField() else { return }
                self.keyboard.markFilled()
                field.set("AXValue", to: password as CFString)
            },
            sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
            now: Date.init
        )

        // Safari ignores an AX press on OK, AXConfirm and a Return posted to
        // its process; only a Return through the HID tap submits.
        //
        // Sending the password twice is what the run must never do, so a
        // Return is only sent again when nothing changed at all: the sheet is
        // still up, the field still holds as many characters as the password
        // with the caret at its end, and no one else has typed since. Any
        // sign of the field being emptied, selected or typed into ends this,
        // even a passing one; what it meant is for `unlockOutcome` to decide.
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
                send: {
                    guard try await check.ensure() else {
                        log("The password field never held just the password; leaving it to the user")
                        throw DriverError.notReady("submitPassword")
                    }
                    Self.postKey(0x24)
                    keyboard.countOwnKeyDown()
                },
                effect: { () -> Bool? in
                    let safari = try currentSafari()
                    if Self.openPanel(in: safari) != nil { return true }
                    guard let sheet = Self.settingsWindow(in: safari).flatMap(Self.unlockSheet),
                          let field = Self.passwordField(in: sheet)
                    else { return true }
                    if Self.passwordWasRejected(field) || keyboard.strayKeysSinceFill { return true }
                    return PasswordFieldCheck.holdsPassword(field.string("AXValue"), password) ? nil : true
                }
            )
            submittedPassword = password
            return true
        } catch DriverError.notReady {
            return false
        }
    }

    var strayKeysSinceFill: Bool {
        keyboard.strayKeysSinceFill
    }

    func unlockOutcome(waitingUpTo seconds: TimeInterval) async throws -> UnlockOutcome {
        defer { submittedPassword = nil }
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
            try? await Task.sleep(nanoseconds: Self.pollInterval)
        }
    }

    private func currentUnlockSight() throws -> UnlockWatch.Sight {
        let safari = try currentSafari()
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
        guard passwordFilled, let field = Self.passwordField(in: sheet) else { return .undecided }
        if Self.passwordWasRejected(field) { return .rejectedLook }
        // Typing that refills the field right after Safari rejected it hides
        // the rejection; the password being gone from it is what shows.
        if let submittedPassword, keyboard.strayKeysSinceFill,
           !PasswordFieldCheck.holdsPassword(field.string("AXValue"), submittedPassword) {
            return .spoiledLook
        }
        return .undecided
    }

    /// One folder is chosen by going into it and pressing Select. Several
    /// sibling folders are chosen by going to their parent and selecting
    /// their rows. This throws `controlNotFound("multiSelect")`, so the caller
    /// can add them one by one, when the selection doesn't read back as
    /// exactly those folders (the picker is cancelled) or when Safari answers
    /// Select with an alert instead of loading them (the alert is dismissed).
    /// One folder Safari answers with an alert throws `timeout("add")`.
    ///
    /// The user's input is held from going to the folders until Safari
    /// answers Select, for at most `pickerHoldCap`. Between the real keys the
    /// rows are selected through AX, and a key typed then would reach the
    /// picker and change its selection.
    func chooseFolders(_ paths: [String]) async throws {
        let step = "chooseFolders"
        let panel = try await poll(step) { Self.openPanel(in: try currentSafari()) }
        let safari = try currentSafari()
        do {
            let guard_ = makeGuard { Self.pickerIsKey(panel, in: safari) }
            let (pressedAt, closing) = try await hold.around(cap: Self.pickerHoldCap,
                                                              ifUnavailable: guard_.waitUntilIdle) {
                if paths.count == 1 {
                    try await goTo(paths[0], in: panel, step: step)
                } else {
                    try await selectSiblings(paths, in: panel, step: step)
                }
                return try await pressSelect(in: panel, step: step)
            }
            try await answerToSelect(paths, closing: closing, pressedAt: pressedAt, step: step)
        } catch is InputHold.NotIdle {
            try? await dismissOpenPanel()
            throw DriverError.notReady(step)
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
        let safari = try currentSafari()
        // The picker runs in a separate process and takes keys only as the key
        // window: ⇧⌘G posted to Safari's process goes nowhere, and an AX press
        // on the go-to sheet's buttons is ignored. Both keys are real input.
        let panelIsKey = { Self.pickerIsKey(panel, in: safari) }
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
        guard let found = try await poll({ Self.fileList(in: panel, rows: wanted) }) else {
            log("Adding one by one: the picker shows no list with every folder")
            throw multiSelect
        }
        let list = found.list
        // Column view's lists report an error for this set even when the
        // selection takes, so only the read-back below decides.
        let selection = list.role == "AXList" ? "AXSelectedChildren" : "AXSelectedRows"
        _ = list.set(selection, to: found.rows as CFArray)
        let selectedExactly = { () -> Bool in
            let names = list.elements(selection).map(Self.rowName)
            return names.count == wanted.count && Set(names) == Set(wanted)
        }
        guard try await poll({ selectedExactly() ? true : nil }) != nil else {
            log("Adding one by one: the folders didn't stay selected")
            throw multiSelect
        }
        // A list still settling can drop or change the selection right after
        // it read back, so it has to hold for a second look.
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard selectedExactly() else {
            log("Adding one by one: the selection changed after it was read back")
            throw multiSelect
        }
    }

    /// Presses Select and waits for the picker to close or an alert to show.
    /// Returns when Select was pressed and which of the two happened.
    private func pressSelect(in panel: AXUIElement,
                             step: String) async throws -> (Date, SelectAnswer<AXUIElement>) {
        guard let select = panel.first(maxDepth: 4, where: { $0.identifier == "OKButton" }) else {
            throw DriverError.controlNotFound("Select button")
        }
        let pressedAt = Date()
        select.perform("AXPress")
        let closing = try await poll(step) { () -> SelectAnswer<AXUIElement>? in
            let safari = try currentSafari()
            if let alert = Self.alert(in: safari) { return .refused(alert) }
            return Self.openPanel(in: safari) == nil ? .taken : nil
        }
        return (pressedAt, closing)
    }

    /// Settles Safari's answer to Select for `paths`. Safari may answer with
    /// an alert instead of loading the folders, for instance when it took the
    /// open folder itself and found no extension in it, and that alert can
    /// come up a moment after the picker closed. The alert is dismissed with
    /// its default button. Several folders then throw
    /// `controlNotFound("multiSelect")`, so the caller can add them one by
    /// one; a single folder throws `timeout("add")`, as the add didn't happen.
    private func answerToSelect(_ paths: [String], closing: SelectAnswer<AXUIElement>,
                                pressedAt: Date, step: String) async throws {
        var answer = closing
        if case .taken = closing {
            // An alert about the folders comes up a moment after the picker goes.
            answer = try await SelectWatch.answer(
                folders: paths.map { URL(fileURLWithPath: $0, isDirectory: true) },
                pressedAt: pressedAt,
                alert: { Self.alert(in: try currentSafari()) },
                state: safariState,
                stateModified: stateModified,
                now: Date.init,
                sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
            )
        }
        guard case .refused(let alert) = answer else { return }
        log("Safari answered Select with an alert: \(alert.first(maxDepth: 3) { $0.role == "AXStaticText" }?.string("AXValue") ?? "")")
        let button = alert.element("AXDefaultButton") ?? alert.first(maxDepth: 4) { $0.role == "AXButton" }
        guard let button else { throw DriverError.controlNotFound("alert button") }
        button.perform("AXPress")
        _ = try await poll(step) { Self.alert(in: try currentSafari()) == nil ? true : nil }
        throw paths.count > 1 ? DriverError.controlNotFound("multiSelect") : DriverError.timeout("add")
    }

    /// Closes Settings, first dismissing anything attached to it: the folder
    /// picker (and its go-to sheet) or the unlock sheet. Settings won't close
    /// while either is up. Safari's "interfered with clicking" prompt belongs
    /// to the system, not Settings, and is left to the user.
    func closeSettings() async throws {
        let safari = try currentSafari()
        guard let window = Self.settingsWindow(in: safari) else { return }
        try await dismissOpenPanel()
        try await dismissUnlockSheet(on: window, step: "closeSettings")
        guard let close = window.element("AXCloseButton") else { throw DriverError.controlNotFound("Settings close button") }
        close.perform("AXPress")
        _ = try await poll("closeSettings") { Self.settingsWindow(in: try currentSafari()) == nil ? true : nil }
    }

    /// Cancels the folder picker if it's open. An AX press on its Cancel
    /// button works even with the go-to sheet up and Safari in the
    /// background, so a run that failed because the user switched away still
    /// cleans up. Real Escapes (go-to sheet, then picker) are the fallback.
    private func dismissOpenPanel() async throws {
        let step = "closeSettings"
        let safari = try currentSafari()
        guard let panel = Self.openPanel(in: safari) else { return }
        let panelGone = { () throws -> Bool? in Self.openPanel(in: try self.currentSafari()) == nil ? true : nil }
        panel.first(maxDepth: 4) { $0.identifier == "CancelButton" }?.perform("AXPress")
        if try await waitFor(upTo: stepTimeout, panelGone) != nil { return }

        let panelIsKey = { Self.pickerIsKey(panel, in: safari) }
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
        let safari = try currentSafari()
        guard let sheet = Self.unlockSheet(on: window) else { return }
        let sheetGone = { () throws -> Bool? in
            Self.settingsWindow(in: try self.currentSafari()).flatMap(Self.unlockSheet) == nil ? true : nil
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
    /// The longest the user's input is held while the picker goes to the
    /// folders, selects them and Safari answers Select.
    static let pickerHoldCap: TimeInterval = 2
    /// How often a wait looks again: 50 ms.
    private static let pollInterval: UInt64 = 50_000_000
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
    /// Each send and the wait for its effect run under `hold`, which ends
    /// once the effect shows or after its cap; the wait on the guard and the
    /// gap between attempts are never held. When the hold can't be set up,
    /// the send waits instead for the user to be idle, as the guard does.
    /// Inside a longer hold, such as the folder picker step's, the send runs
    /// under that one instead, waits included.
    ///
    /// When `window` is given and isn't key, it's brought forward first; see
    /// `bringingForward`. Throws `notReady(step)` if the guard gave up
    /// waiting for Safari, the target or, unheld, the user.
    private func sendRealInput<T>(
        _ step: String,
        raising window: AXUIElement? = nil,
        targetIsKey: @escaping () -> Bool,
        send: () async throws -> Void,
        effect: () throws -> T?
    ) async throws -> T {
        for attempt in 0..<Self.inputAttempts {
            if attempt > 0, let value = try effect() { return value }
            let guard_ = makeGuard(Self.bringingForward(window, until: targetIsKey))
            guard await guard_.waitUntilReady() else { throw DriverError.notReady(step) }
            let value: T?
            do {
                value = try await hold.around(ifUnavailable: guard_.waitUntilIdle) { () async throws -> T? in
                    try await send()
                    return try await poll(effect)
                }
            } catch is InputHold.NotIdle {
                throw DriverError.notReady(step)
            }
            if let value { return value }
        }
        throw DriverError.timeout(step)
    }

    /// Wraps `targetIsKey` so a Settings window that isn't key gets raised
    /// among Safari's own windows. Settings left open from an earlier run sits
    /// behind a browser window and would otherwise never become key.
    ///
    /// This only raises while Safari is already in front, so Safari never gets
    /// activated and no other app is touched. It raises once per wait: someone
    /// who clicks back into a browser window afterwards is using Safari, and
    /// the guard waits for them.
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
            _ = try safariPID()
            return try probe()
        }
    }

    /// Waits up to `stepTimeout` for `probe`, throwing `timeout(step)` when it
    /// runs out and `safariQuit` as soon as Safari is gone.
    private func poll<T>(_ step: String, _ probe: () throws -> T?) async throws -> T {
        let value = try await waitFor(upTo: stepTimeout) { () -> T? in
            _ = try safariPID()
            return try probe()
        }
        guard let value else { throw DriverError.timeout(step) }
        return value
    }

    private func showDeveloperPane(step: String) async throws {
        guard let window = Self.settingsWindow(in: try currentSafari()) else {
            throw DriverError.controlNotFound("Settings window")
        }
        if Self.developerView(in: window) != nil { return }
        guard let button = Self.toolbarButton(in: window, index: 10, englishTitle: "Developer") else {
            throw DriverError.controlNotFound("Developer toolbar button")
        }
        button.perform("AXPress")
        _ = try await poll(step) { () -> AXUIElement? in
            Self.settingsWindow(in: try currentSafari()).flatMap(Self.developerView)
        }
    }

    private func currentUnlockSheet() throws -> AXUIElement {
        guard let sheet = Self.settingsWindow(in: try currentSafari()).flatMap(Self.unlockSheet) else {
            throw DriverError.controlNotFound("unlock sheet")
        }
        return sheet
    }

    /// A key press through the HID tap, as if from the keyboard. It carries
    /// `InputHold.marker`, so the hold lets it through.
    private static func postKey(_ key: CGKeyCode, flags: CGEventFlags = []) {
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: keyDown)
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: InputHold.marker)
            event?.post(tap: .cghidEventTap)
        }
    }

    /// A left click through the HID tap, as if from the trackpad. It carries
    /// `InputHold.marker`, and the hold puts the pointer back afterwards.
    private static func click(at point: CGPoint) async {
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: 1)
            event?.setIntegerValueField(.eventSourceUserData, value: InputHold.marker)
            event?.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - Finding Safari's windows and controls

    static var safariIsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == safariBundleID
    }

    /// Whether the folder picker, or the go-to sheet on it, is Safari's key window.
    private static func pickerIsKey(_ panel: AXUIElement, in safari: AXUIElement) -> Bool {
        guard let focused = safari.element("AXFocusedWindow") else { return false }
        return focused.isSame(as: panel) || panel.children.contains { $0.role == "AXSheet" && $0.isSame(as: focused) }
    }

    /// Without an app object in this process, the running-application list
    /// can lag behind and still hold a Safari that has exited, so each one is
    /// checked against its process.
    static func runningSafari() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: safariBundleID).first {
            !$0.isTerminated && !processIsGone($0.processIdentifier)
        }
    }

    /// True only when no process has this pid any more.
    private static func processIsGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    /// The Safari this run drives: the one `waitForUsableSafari` found, or the
    /// one running now when nothing waited first. Throws `safariQuit` once
    /// that process is gone, even if another Safari has started since.
    private func safariPID() throws -> pid_t {
        if pid == nil { pid = lookup.runningPID() }
        guard let pid else {
            log("Safari quit: it isn't running")
            throw DriverError.safariQuit
        }
        if safariTerminated(pid) {
            log("Safari quit: the system said it terminated")
            throw DriverError.safariQuit
        }
        if Self.processIsGone(pid) {
            log("Safari quit: its process is gone")
            throw DriverError.safariQuit
        }
        return pid
    }

    private func currentSafari() throws -> AXUIElement {
        AXUIElementCreateApplication(try safariPID())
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

    /// The picker's file list holding a row for every name, with those rows in
    /// order: an outline (or table) in list view, whose rows are `AXRows`, or
    /// one `AXList` per column in column view, whose rows are its groups.
    private static func fileList(in panel: AXUIElement,
                                 rows names: [String]) -> (list: AXUIElement, rows: [AXUIElement])? {
        // Each AX read is a round trip to the picker, so the walk doesn't go
        // into the lists' rows, and the last list goes first: in column view
        // that's the column showing the folder the picker went to.
        let lists = panel.all(intoMatches: false) { $0.role == "AXOutline" || $0.role == "AXTable" || $0.role == "AXList" }
        for list in lists.reversed() {
            let rows = list.role == "AXList" ? list.children : list.elements("AXRows")
            guard rows.count >= names.count else { continue }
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
