import SwiftUI

/// Safari keeps its list of extensions inside its own container, which only
/// apps with Full Disk Access can read. The agent runs Viaduct's executable,
/// so the switch for Viaduct covers it too. The popup can't be dismissed; it
/// closes once Safari's list can be read.
struct DiskAccessGate: View {
    /// Whether Safari's list can be read. Checked once a second.
    var canReadSafariState: () -> Bool = { DiskAccess.canReadSafariState }
    let granted: () -> Void

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            SheetGlyph(symbol: "internaldrive")
            SheetTitle(text: "Let Viaduct see Safari's extensions")
            SheetBody(text: "Viaduct checks which extensions Safari has loaded, so it adds only what's missing and notices ones you remove.")
            Button(action: DiskAccess.openSettings) {
                Text("Open Full Disk Access Settings").frame(maxWidth: .infinity)
            }
            .buttonStyle(.raycastPrimary)
            .keyboardShortcut(.defaultAction)
        }
        .centeredSheet()
        .interactiveDismissDisabled()
        .task {
            while !Task.isCancelled {
                if canReadSafariState() {
                    granted()
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}

enum DiskAccess {
    /// Whether Viaduct can read Safari's Extensions.plist, which takes Full
    /// Disk Access.
    static var canReadSafariState: Bool { canRead(SafariExtensionState.plistURL) }

    /// Only asks whether the file opens. A plist Safari hasn't written yet
    /// counts as readable: without access the container refuses the open
    /// rather than reporting the file missing, and there's nothing to see
    /// in the meantime anyway.
    static func canRead(_ plist: URL) -> Bool {
        let fd = open(plist.path, O_RDONLY)
        guard fd >= 0 else { return errno == ENOENT }
        close(fd)
        return true
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
