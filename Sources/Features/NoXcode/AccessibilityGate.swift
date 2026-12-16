import SwiftUI
import ApplicationServices

/// Without Xcode, the agent types the Mac password into Safari, which needs
/// Accessibility. The agent is Viaduct's own executable run in the
/// background, so the switch for Viaduct covers it too. The popup can't be
/// dismissed; it closes once full access is on.
struct AccessibilityGate: View {
    /// How much access Viaduct has. Checked once a second.
    var grant: () -> AccessibilityAccess.Grant = { AccessibilityAccess.grant }
    let granted: () -> Void

    @State private var current: AccessibilityAccess.Grant = .none

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            SheetGlyph(symbol: "accessibility")
            SheetTitle(text: "Turn on Accessibility for Viaduct")
            SheetBody(text: "Viaduct uses it to enter your Mac password when Safari asks.")
            // On macOS 27 Settings doesn't list Viaduct on its own, so say how to add it.
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                step(1, "Click + under the list and choose Viaduct.")
                step(2, "Click Override System Protections, then OK on each item.")
            }
            if current == .scoped {
                Text(AccessibilityAccess.scopedGrantText)
                    .tracked()
                    .font(Theme.Font.caption())
                    .foregroundStyle(Theme.Colors.accentRed)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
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
                current = grant()
                if current == .full {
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
    /// What the user allowed in Privacy & Security → Accessibility.
    enum Grant: Equatable {
        case none
        /// macOS 27's "Choose Apps" grant: Viaduct can read and press controls
        /// in the apps picked, but can't send the real clicks and keys the
        /// agent needs.
        case scoped
        /// Override System Protections: accessibility and real input.
        case full
    }

    static let scopedGrantText = "Viaduct can only control Safari. Remove Safari from its apps, then add Viaduct again and pick Override System Protections."

    static var grant: Grant {
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary)
        guard trusted else { return .none }
        return CGPreflightPostEventAccess() ? .full : .scoped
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
