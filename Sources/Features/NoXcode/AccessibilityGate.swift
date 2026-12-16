import SwiftUI
import ApplicationServices

/// Without Xcode, the agent types the Mac password into Safari, which needs
/// Accessibility. The agent is Viaduct's own executable run in the
/// background, so the switch for Viaduct covers it too. The popup can't be dismissed; it closes once access is on.
struct AccessibilityGate: View {
    /// Whether Viaduct has Accessibility. Checked once a second.
    var isTrusted: () -> Bool = { AccessibilityAccess.isTrusted }
    let granted: () -> Void

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            SheetGlyph(symbol: "accessibility")
            SheetTitle(text: "Turn on Accessibility for Viaduct")
            SheetBody(text: "Viaduct uses it to enter your Mac password when Safari asks.")
            // On macOS 27 Settings doesn't list Viaduct on its own, so say how to add it.
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                step(1, "Click + under the list.")
                step(2, "Choose Viaduct, then turn it on.")
            }
            Button(action: AccessibilityAccess.openSettings) {
                Text("Open Accessibility Settings").frame(maxWidth: .infinity)
            }
            .buttonStyle(.raycastPrimary)
            .keyboardShortcut(.defaultAction)
        }
        .centeredSheet()
        .interactiveDismissDisabled()
        .task {
            while !Task.isCancelled {
                if isTrusted() {
                    granted()
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Text("\(number).")
                .monospacedDigit()
                .foregroundStyle(Theme.Colors.ink)
            Text(text)
                .foregroundStyle(Theme.Colors.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Theme.Font.body())
    }
}

enum AccessibilityAccess {
    static var isTrusted: Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary)
    }

    /// Before macOS 27, asking once is what puts Viaduct in the Accessibility
    /// list, so the user only has to flip its switch. Then Settings opens on that list.
    static func openSettings() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
