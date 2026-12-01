import SwiftUI

/// Paywall. A sheet on the main window that takes a key that was bought
/// already, with a way to buy one.
struct ActivationView: View {
    @ObservedObject var license: LicenseManager
    /// Converted extensions, reported with the purchase.
    let extensionCount: Int
    /// When set, Not Now (and Esc) closes the paywall without a key.
    var onClose: (() -> Void)? = nil
    @StateObject private var entry = KeyEntry()

    /// The menu bar's Upgrade can open the paywall before the quota runs out,
    /// so the title only talks about the quota once it's spent.
    static func title(freeLeft: Int, quota: Int) -> String {
        freeLeft > 0 ? "Get a license" : "You've used your \(quota) free conversions"
    }

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            Image(systemName: "key.fill")
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(Theme.Colors.primary)
                .padding(.bottom, Theme.Space.xs)

            Text(Self.title(freeLeft: license.freeConversionsRemaining, quota: license.freeQuota))
                .heading()
                .font(Theme.Font.headingMD())
                .foregroundStyle(Theme.Colors.ink)
                .multilineTextAlignment(.center)

            Text("Paste the key from your purchase email. You pay once, there's no subscription, and the key also keeps the extensions you've converted.")
                .tracked()
                .font(Theme.Font.caption())
                .foregroundStyle(Theme.Colors.mute)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            TextField("XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX", text: $entry.text)
                .textFieldStyle(.glass)
                .disabled(license.isAddingKey)
                .accessibilityLabel("License key")

            KeyErrorText(error: entry.error)
                .multilineTextAlignment(.center)

            VStack(spacing: Theme.Space.sm) {
                Button {
                    Task { await entry.submit(to: license) }
                } label: {
                    HStack(spacing: 6) {
                        if license.isAddingKey { ProgressView().controlSize(.small) }
                        Text(license.isAddingKey ? "Activating…" : "Activate")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.raycastPrimary)
                .disabled(!entry.hasText || license.isAddingKey)
                // Return in the field lands here.
                .keyboardShortcut(entry.hasText ? .defaultAction : nil)

                if let buyURL = license.checkoutURL(source: .paywall, extensionCount: extensionCount) {
                    Button {
                        NSWorkspace.shared.open(buyURL)
                    } label: {
                        Text("Buy a License").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.raycastTertiary)
                }

                if let onClose {
                    Button(action: onClose) {
                        Text("Not Now").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.raycastTertiary)
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(Theme.Space.xxl)
        .frame(width: 460)
        .background(Theme.Colors.canvas)
    }
}
