import SwiftUI
import SQLite3

/// Safari adds a temporary extension to the profile it's open in. Once, after
/// the first one, say how to turn it on in the others.
@MainActor
final class ProfilesHint: ObservableObject {
    static let shared = ProfilesHint()

    /// The extension the alert names. Set while it's waiting to show.
    @Published var name: String?
    @AppStorage("profilesHintShown") private var shown = false

    /// A temporary extension was just installed. Only Macs with more than one
    /// Safari profile need the hint; when the profiles can't be read, it shows
    /// anyway.
    func temporaryInstalled(name: String) {
        guard !shown, self.name == nil else { return }
        Task {
            let count = await Task.detached(priority: .utility) { SafariProfiles.count() }.value
            guard !shown, self.name == nil, count.map({ $0 > 1 }) ?? true else { return }
            self.name = name
        }
    }

    func answered() {
        shown = true
        name = nil
    }
}

/// Reads how many profiles Safari has from its own tab database. Profiles are
/// top-level folders there (Safari 17 and later).
enum SafariProfiles {
    static let database = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari/SafariTabs.db")

    /// Nil when the database can't be read, which is the case without Full
    /// Disk Access.
    nonisolated static func count(database: URL = database) -> Int? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT COUNT(*) FROM bookmarks WHERE parent = 0 AND type = 1 AND subtype = 2 AND deleted = 0"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        let count = Int(sqlite3_column_int(statement, 0))
        return count > 0 ? count : nil
    }
}

extension View {
    /// The profiles alert on the main window. It waits while another sheet
    /// owns the window.
    func profilesHint(_ hint: ProfilesHint, blocked: Bool) -> some View {
        modifier(ProfilesHintAlert(hint: hint, blocked: blocked))
    }
}

private struct ProfilesHintAlert: ViewModifier {
    @ObservedObject var hint: ProfilesHint
    let blocked: Bool

    private var showing: Binding<Bool> {
        Binding(get: { hint.name != nil && !blocked },
                set: { if !$0, hint.name != nil { hint.answered() } })
    }

    func body(content: Content) -> some View {
        content.alert("\(hint.name ?? "It") is on in one profile", isPresented: showing) {
            Button("Not Now", role: .cancel) { hint.answered() }
            Button("Open Safari Settings") {
                hint.answered()
                StoreButton.openSafariSettings()
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            Text("To use it in your other Safari profiles, turn it on in Safari Settings under Profiles.")
        }
    }
}
