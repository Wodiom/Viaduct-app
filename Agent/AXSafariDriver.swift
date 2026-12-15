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
/// submits the password. Both wait on a `RealInputGuard` first.
final class AXSafariDriver: SafariDriver {
    static let safariBundleID = "com.apple.Safari"

    /// Builds the guard for one real click or keypress. The closure it gets
    /// says whether the window about to receive the input is Safari's key
    /// window: the Settings window for the click, the password sheet for the
    /// Return.
    typealias GuardFactory = (_ targetIsKey: @escaping () -> Bool) -> RealInputGuard

    /// The picker takes several sibling folders, but each staged extension
    /// lives in its own `Temporary/<id>/` folder, so they're never siblings.
    let acceptsMultipleFolders = false

    /// Set once a password went into the unlock sheet, so a field emptied
    /// afterwards reads as Safari rejecting it.
    var passwordFilled = false

    private let makeGuard: GuardFactory
    private let stepTimeout: TimeInterval

    init(guard makeGuard: @escaping GuardFactory, stepTimeout: TimeInterval = 5) {
        self.makeGuard = makeGuard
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
                safariFrontmost: {
                    NSWorkspace.shared.frontmostApplication?.bundleIdentifier == safariBundleID
                },
                targetIsKey: targetIsKey,
                sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                now: Date.init
            )
        })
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

        let inputGuard = makeGuard {
            safari.element("AXFocusedWindow").map { $0.isSame(as: window) } ?? false
        }
        guard await inputGuard.waitUntilReady() else { throw DriverError.timeout("add") }
        // Read the frame only now: the window may have moved during the wait.
        guard let frame = Self.addButton(in: window)?.frame else {
            throw DriverError.controlNotFound("Add Temporary Extension button")
        }
        await Self.click(at: CGPoint(x: frame.midX, y: frame.midY))

        return try await poll("add") { () -> UnlockSheet? in
            let safari = try Self.safari()
            let settings = Self.settingsWindow(in: safari)
            if let sheet = settings.flatMap(Self.unlockSheet) {
                return Self.passwordField(in: sheet) != nil ? .password : .touchID
            }
            if Self.openPanel(in: safari) != nil { return .alreadyUnlocked }
            if Self.coreauthaWindowIsShowing() { return .confirmOnly }
            return nil
        }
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
        guard let field = Self.passwordField(in: try currentUnlockSheet()) else {
            throw DriverError.controlNotFound("password field")
        }
        field.set("AXFocused", to: true as CFBoolean)
        guard field.set("AXValue", to: password as CFString) else {
            throw DriverError.controlNotFound("password field")
        }
        // A secure field reads back as bullets, never the password itself.
        _ = try await poll("fillPassword") { () -> Bool? in
            let value = Self.passwordField(in: try self.currentUnlockSheet())?.string("AXValue") ?? ""
            return value.isEmpty ? nil : true
        }
        passwordFilled = true
    }

    func submitPassword() async throws -> Bool {
        let safari = try Self.safari()
        let sheet = try currentUnlockSheet()
        guard Self.passwordField(in: sheet) != nil else { throw DriverError.controlNotFound("password field") }

        let inputGuard = makeGuard {
            guard let window = Self.settingsWindow(in: safari),
                  let sheet = Self.unlockSheet(on: window),
                  Self.passwordField(in: sheet) != nil,
                  let focused = safari.element("AXFocusedWindow")
            else { return false }
            return focused.isSame(as: window) || focused.isSame(as: sheet)
        }
        guard await inputGuard.waitUntilReady() else { return false }

        // Safari ignores an AX press on OK, AXConfirm and a Return posted to
        // its process; only a Return through the HID tap submits.
        Self.postKey(0x24)
        return true
    }

    func unlockOutcome(waitingUpTo seconds: TimeInterval) async throws -> UnlockOutcome {
        let outcome = try await waitFor(upTo: seconds, every: 0.2) { () -> UnlockOutcome? in
            let safari = try Self.safari()
            let settings = Self.settingsWindow(in: safari)
            guard let sheet = settings.flatMap(Self.unlockSheet) else {
                if Self.openPanel(in: safari) != nil { return .unlocked }
                // Unsigned extensions now allowed with no sheet up means the
                // picker is on its way. While the "interfered with clicking"
                // prompt is up, the setting was already on and proves nothing.
                if let settings, Self.unsignedExtensionsAllowed(in: settings), !Self.coreauthaWindowIsShowing() {
                    return .unlocked
                }
                return nil
            }
            if self.passwordFilled, let field = Self.passwordField(in: sheet), Self.passwordWasRejected(field) {
                // Reported once: after this only the user can type a new one.
                self.passwordFilled = false
                return .rejected
            }
            return nil
        }
        return outcome ?? .stillOpen
    }

    func chooseFolders(_ paths: [String]) async throws {
        precondition(paths.count == 1, "the folder picker is driven one folder at a time")
        let step = "chooseFolders"
        let safari = try Self.safari()
        let panel = try await poll(step) { Self.openPanel(in: try Self.safari()) }

        // The picker runs in a separate process and takes keys only as the key
        // window: ⇧⌘G posted to Safari's process goes nowhere, and an AX press
        // on the go-to sheet's buttons is ignored. Both keys are real input.
        let panelIsKey = { () -> Bool in
            guard let focused = safari.element("AXFocusedWindow") else { return false }
            return focused.isSame(as: panel) || panel.children.contains { $0.role == "AXSheet" && $0.isSame(as: focused) }
        }
        guard await makeGuard(panelIsKey).waitUntilReady() else { throw DriverError.timeout(step) }
        Self.postKey(0x05, flags: [.maskCommand, .maskShift])
        let field = try await poll(step) { Self.goToField(in: panel) }
        guard field.set("AXValue", to: paths[0] as CFString) else { throw DriverError.controlNotFound("go to folder field") }
        guard await makeGuard(panelIsKey).waitUntilReady() else { throw DriverError.timeout(step) }
        Self.postKey(0x24)
        _ = try await poll(step) { Self.goToField(in: panel) == nil ? true : nil }

        guard let select = panel.first(maxDepth: 4, where: { $0.identifier == "OKButton" }) else {
            throw DriverError.controlNotFound("Select button")
        }
        select.perform("AXPress")
        _ = try await poll(step) { Self.openPanel(in: try Self.safari()) == nil ? true : nil }
    }

    func closeSettings() async throws {
        let safari = try Self.safari()
        guard let window = Self.settingsWindow(in: safari) else { return }
        guard let close = window.element("AXCloseButton") else { throw DriverError.controlNotFound("Settings close button") }
        close.perform("AXPress")
        _ = try await poll("closeSettings") { Self.settingsWindow(in: try Self.safari()) == nil ? true : nil }
    }

    // MARK: - Steps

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
