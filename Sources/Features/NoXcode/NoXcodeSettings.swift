import SwiftUI

/// What Settings shows about running without Xcode: the saved Mac password,
/// and how the agent's last run went.
enum NoXcodeSettings {
    enum LoadState: Equatable {
        case loaded(Date)
        /// No password is saved, or the saved one stopped working.
        case needsPassword
        case failed(String)
        /// Nothing worth a row yet.
        case unknown
    }

    /// The step the agent's run stopped at, as a sentence. Nil when Safari
    /// quit partway, which isn't a failure: the next launch runs again.
    static func errorText(step: String?) -> String? {
        switch step {
        case "accessibility": return "Viaduct needs Accessibility access to load your extensions."
        case "postEvents":    return AccessibilityAccess.scopedGrantText
        case "safariQuit":    return nil
        case "busy":          return "Safari went to the background before Viaduct finished. It tries again the next time Safari is in front."
        case "list":          return "Viaduct's list of extensions was changed outside the app. Convert them again to load them."
        default:              return "Couldn't load your extensions: Safari didn't respond."
        }
    }

    /// `lastLoaded` is the last run that loaded everything, shown when the
    /// latest run has nothing to say.
    static func loadState(status: AgentStatus?, lastLoaded: Date?) -> LoadState {
        let earlier = lastLoaded.map(LoadState.loaded) ?? .unknown
        guard let status else { return earlier }
        switch status.result {
        case .loaded:    return .loaded(status.lastRun)
        case .needsUser: return .needsPassword
        case .failed:    return errorText(step: status.error).map(LoadState.failed) ?? earlier
        }
    }

    /// "Loaded today at 9:41", with the date spelled out once it's older
    /// than yesterday.
    static func loadedText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "Loaded today at \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Loaded yesterday at \(time)"
        }
        return "Loaded \(date.formatted(date: .abbreviated, time: .shortened))"
    }
}

/// The agent's status file, the extensions removed in Safari, and the saved
/// password, as Settings and the library read them.
@MainActor
final class NoXcodeState: ObservableObject {
    static let shared = NoXcodeState(root: NoXcodePaths.root, passwords: KeychainPasswordStore.live(),
                                     defaults: .standard, listKeys: KeychainListKeyStore.live())

    static let lastLoadedKey = "noXcodeLastLoaded"

    @Published private(set) var status: AgentStatus?
    @Published private(set) var hasPassword = false
    /// The last run that loaded everything, kept so a run Safari cut short
    /// doesn't blank the row.
    @Published private(set) var lastLoaded: Date?
    /// From Try Again until the agent writes a newer status.
    @Published private(set) var retrying = false
    /// Records the user uninstalled in Safari, which wait for a Restore.
    @Published private(set) var removed: Set<UUID> = []
    /// What the agent has loaded in the running Safari, from its session record.
    private(set) var sessionLoaded: Set<UUID> = []
    /// Full Disk Access was turned off. Extensions still load, but the agent
    /// can't see what Safari has or what the user removed.
    @Published private(set) var lostDiskAccess = false

    let passwords: PasswordStore
    private let root: URL
    private let defaults: UserDefaults
    private let listKeys: ListKeyStore
    private let canReadSafariState: () -> Bool
    private var retryAsked: Date?

    init(root: URL, passwords: PasswordStore, defaults: UserDefaults, listKeys: ListKeyStore,
         canReadSafariState: @escaping () -> Bool = { DiskAccess.canReadSafariState }) {
        self.root = root
        self.passwords = passwords
        self.defaults = defaults
        self.listKeys = listKeys
        self.canReadSafariState = canReadSafariState
        lastLoaded = defaults.object(forKey: Self.lastLoadedKey) as? Date
    }

    var load: NoXcodeSettings.LoadState {
        NoXcodeSettings.loadState(status: status, lastLoaded: lastLoaded)
    }

    /// Reads the status file, whether a password is saved, and whether
    /// Safari's list of extensions can be read.
    func refresh() {
        #if DEBUG
        guard !shownForUITour else { return }
        #endif
        refreshStatus()
        let saved = passwords.hasPassword
        if hasPassword != saved { hasPassword = saved }
        let lost = !canReadSafariState()
        if lostDiskAccess != lost { lostDiskAccess = lost }
    }

    /// Whether a temporary extension converted or restored at `since` is
    /// still waiting for the agent to add it to Safari: the agent's session
    /// doesn't have it, and no run since then added it.
    func waitsForAgent(_ id: UUID, since: Date) -> Bool {
        if sessionLoaded.contains(id) { return false }
        // The status file keeps whole seconds.
        guard let status, status.lastRun >= since.addingTimeInterval(-1) else { return true }
        return !status.added.contains(id)
    }

    /// Reads the agent's files: its status, its session record, and the
    /// extensions removed in Safari. For views that don't show the password.
    func refreshStatus() {
        #if DEBUG
        guard !shownForUITour else { return }
        #endif
        let removedNow = RemovedList.verifiedIDs(at: NoXcodePaths.removed(in: root), key: listKeys.read)
        if removed != removedNow { removed = removedNow }
        let session = NoXcodeFile.read(AgentSession.self, from: NoXcodePaths.session(in: root))
        sessionLoaded = session.map { Set($0.addedAt.keys) } ?? []
        let latest = AgentStatus.load(from: NoXcodePaths.status(in: root))
        if let latest, latest.result == .loaded, latest.lastRun != lastLoaded {
            lastLoaded = latest.lastRun
            defaults.set(latest.lastRun, forKey: Self.lastLoadedKey)
        }
        if status != latest { status = latest }
        // The status file keeps whole seconds.
        if let asked = retryAsked,
           (latest.map { $0.lastRun >= asked.addingTimeInterval(-1) } ?? false) || Date().timeIntervalSince(asked) > 60 {
            retryAsked = nil
            retrying = false
        }
    }

    /// Asks the agent for a run now. It watches the folder for this file.
    func retry() {
        let url = NoXcodePaths.retry(in: root)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: url)
        } catch {
            NSLog("Viaduct: couldn't ask the agent to retry: %@", error.localizedDescription)
            return
        }
        retryAsked = Date()
        retrying = true
    }

    func removePassword() {
        passwords.delete()
        refresh()
    }

    /// A new password was saved. When the agent was waiting for one, it
    /// tries again straight away.
    func passwordSaved() {
        if load == .needsPassword { retry() }
        refresh()
    }

    #if DEBUG
    /// The screenshot tour's made-up state; the real files and keychain stay
    /// untouched while it's set.
    private(set) var shownForUITour = false

    func showForUITour(status: AgentStatus?, hasPassword: Bool, lastLoaded: Date? = nil, removed: Set<UUID> = [],
                       lostDiskAccess: Bool = false) {
        shownForUITour = true
        self.status = status
        self.hasPassword = hasPassword
        self.lastLoaded = lastLoaded
        self.removed = removed
        self.lostDiskAccess = lostDiskAccess
    }

    func endUITour() {
        shownForUITour = false
        status = nil
        hasPassword = false
        lastLoaded = nil
        removed = []
        lostDiskAccess = false
    }
    #endif
}

/// Settings → Extensions, while extensions are installed without Xcode: the
/// saved Mac password, when the extensions were last loaded, and whether
/// Viaduct can still see Safari's extensions.
struct NoXcodeSection: View {
    let vm: ConverterViewModel
    @ObservedObject var state: NoXcodeState
    @State private var editingPassword = false
    @State private var report: ProblemReport?

    var body: some View {
        let load = state.load
        SettingsSection(title: "Without Xcode", symbol: "lock") {
            passwordRow(fixIsPrimary: load == .needsPassword)
            if load != .unknown {
                Divider().overlay(Theme.Colors.hairlineSoft)
                loadRow(load)
            }
            if state.lostDiskAccess {
                Divider().overlay(Theme.Colors.hairlineSoft)
                diskAccessRow
            }
        }
        // The agent writes its status while Settings is open.
        .task {
            while !Task.isCancelled {
                state.refresh()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .sheet(isPresented: $editingPassword) {
            PasswordSheet(verifier: LocalAccountVerifier(), store: state.passwords,
                          saved: state.passwordSaved) { editingPassword = false }
                .tint(Theme.Colors.primary)
        }
        .sheet(item: $report) { report in
            ReportSheet(report: report) { self.report = nil }
        }
    }

    private func passwordRow(fixIsPrimary: Bool) -> some View {
        HStack(spacing: Theme.Space.sm) {
            RowGlyph(symbol: "key.horizontal", color: Theme.Colors.primary)
            if state.hasPassword {
                Text("••••••••")
                    .font(Theme.Font.mono())
                    .tracking(2)
                    .foregroundStyle(Theme.Colors.body)
                    .accessibilityLabel("Mac password saved")
                Spacer(minLength: Theme.Space.sm)
                // The fix when the agent is waiting for a password.
                if fixIsPrimary {
                    changeButton.buttonStyle(.raycastPrimary)
                } else {
                    changeButton.buttonStyle(.raycastTertiary)
                }
                Button("Remove", action: state.removePassword)
                    .buttonStyle(.raycastTertiary)
                    .fixedSize()
                    .accessibilityLabel("Remove the Mac password")
            } else {
                Text("Not saved")
                    .font(Theme.Font.body())
                    .foregroundStyle(Theme.Colors.mute)
                Spacer(minLength: Theme.Space.sm)
                Button("Save") { editingPassword = true }
                    .buttonStyle(.raycastPrimary)
                    .fixedSize()
                    .accessibilityLabel("Save the Mac password")
            }
        }
    }

    private var changeButton: some View {
        Button("Change") { editingPassword = true }
            .fixedSize()
            .accessibilityLabel("Change the Mac password")
    }

    /// Extensions still load without it, so this only points at the switch.
    private var diskAccessRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            RowGlyph(symbol: "internaldrive", color: Theme.Colors.accentYellow)
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Viaduct can't see Safari's extensions")
                    .font(Theme.Font.body())
                    .foregroundStyle(Theme.Colors.accentYellow)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Full Disk Access Settings", action: DiskAccess.openSettings)
                    .buttonStyle(.raycastTertiary)
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func loadRow(_ load: NoXcodeSettings.LoadState) -> some View {
        switch load {
        case .loaded(let date):
            HStack(spacing: Theme.Space.sm) {
                RowGlyph(symbol: "clock", color: Theme.Colors.primary)
                Text(NoXcodeSettings.loadedText(date))
                    .font(Theme.Font.body())
                    .foregroundStyle(Theme.Colors.body)
                Spacer(minLength: 0)
            }
        case .needsPassword:
            HStack(spacing: Theme.Space.sm) {
                RowGlyph(symbol: "clock", color: Theme.Colors.accentYellow)
                Text("Needs your password")
                    .font(Theme.Font.body())
                    .foregroundStyle(Theme.Colors.accentYellow)
                Spacer(minLength: 0)
            }
        case .failed(let text):
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                RowGlyph(symbol: "xmark.circle", color: Theme.Colors.accentRed)
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text(text)
                        .font(Theme.Font.body())
                        .foregroundStyle(Theme.Colors.accentRed)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Theme.Space.sm) {
                        Button(action: state.retry) {
                            HStack(spacing: 6) {
                                if state.retrying { ProgressView().controlSize(.small) }
                                Text("Try Again")
                            }
                        }
                        .buttonStyle(.raycastTertiary)
                        .disabled(state.retrying)
                        Button("Report a Problem") {
                            report = IssueReport.withoutXcode(status: state.status, cliVersion: vm.installedVersion)
                        }
                        .buttonStyle(.raycastTertiary)
                    }
                }
                Spacer(minLength: 0)
            }
        case .unknown:
            EmptyView()
        }
    }
}

/// The small glyph at the start of a value row, the width the version rows use.
private struct RowGlyph: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12))
            .foregroundStyle(color)
            .frame(width: 18)
            .accessibilityHidden(true)
    }
}
