import AppKit
import SwiftUI

/// The License page's first line: unlimited, or how many free conversions
/// are left.
enum LicenseSummary {
    static func text(unlimited: Bool, freeLeft: Int, quota: Int) -> String {
        unlimited
            ? "Viaduct is unlimited on this Mac."
            : "\(freeLeft) of \(quota) free conversions left. On the free plan, Viaduct removes what you convert after 7 days."
    }
}

/// What's typed into a license key field, and why the last try failed. Each
/// field has its own, so an error only shows under the field its key was
/// typed into.
@MainActor
final class KeyEntry: ObservableObject {
    @Published var text = ""
    @Published private(set) var error: LicenseError?

    var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Adds the typed key. Success empties the field. A failure leaves the key
    /// in it, so it can be fixed instead of pasted again.
    func submit(to license: LicenseManager) async {
        guard hasText, !license.isAddingKey else { return }
        error = nil
        do {
            try await license.addKey(text)
            text = ""
        } catch {
            self.error = (error as? LicenseError) ?? .unreachable
        }
    }
}

/// The last key's error, in red. A key that's out of activations also gets a
/// button to Polar's customer portal, where an old Mac's activation can go,
/// and a Lavaduct key one to Lavaduct.
/// The views go straight into the parent's stack, so they line up with the
/// rest of it.
struct KeyErrorText: View {
    let error: LicenseError?

    var body: some View {
        if let error {
            Text(error.errorDescription ?? "")
                .tracked()
                .font(Theme.Font.caption())
                .foregroundStyle(Theme.Colors.accentRed)
                .fixedSize(horizontal: false, vertical: true)
            if case .activationLimitReached = error, let portal = PolarConfig.portalURL {
                Button("Manage Activations") { NSWorkspace.shared.open(portal) }
                    .buttonStyle(.raycastTertiary)
            }
            if error == .forLavaduct {
                Button("Get Lavaduct") { NSWorkspace.shared.open(Lavaduct.pageURL) }
                    .buttonStyle(.raycastTertiary)
            }
        }
    }
}
