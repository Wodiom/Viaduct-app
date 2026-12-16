import SwiftUI

/// Safari keeps its list of extensions inside its own container, which only
/// apps with Full Disk Access can list. The agent runs Viaduct's executable,
/// so the switch for Viaduct covers it too. The popup can't be dismissed; it
/// closes once Safari's list can be read.
struct DiskAccessGate: View {
    /// Whether Safari's folder can be listed. Checked once a second.
    var canReadSafariState: () -> Bool = { DiskAccess.canReadSafariState }
    let granted: () -> Void

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            SheetGlyph(symbol: "internaldrive")
            SheetTitle(text: "Let Viaduct see Safari's extensions")
            SheetBody(text: "Viaduct checks which extensions Safari has loaded, so it adds only what's missing and notices ones you remove.")
            // The settings link can only open Privacy & Security; Full Disk
            // Access itself is one click further in.
            SheetSteps(steps: ["Click Full Disk Access.",
                               "Click + under the list and choose Viaduct.",
                               "Click Bypass System Protections, then OK on each item."])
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
    /// Whether Viaduct can see into Safari's folder, where its
    /// Extensions.plist lives. Without Full Disk Access macOS refuses the
    /// listing; the folder itself exists once Safari has run.
    static var canReadSafariState: Bool { canList(safariFolder) }

    private static var safariFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari")
    }

    static func canList(_ folder: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
