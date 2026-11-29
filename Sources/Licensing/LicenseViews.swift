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
/// and a Firefox key one to Lavaduct.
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

/// One license: Safari's icon, its name, and its price with a Buy button, or
/// ACTIVE in place of both when a key on this Mac already covers it.
struct TierRow: View {
    let tier: LicenseTier
    /// Teal edge and a primary Buy, once the free conversions ran out.
    let highlighted: Bool
    let owned: Bool
    /// The tier's checkout. Buy is disabled without one.
    let buyURL: URL?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
        HStack(spacing: Theme.Space.md) {
            SafariIcon()
            Text(tier.displayName)
                .font(Theme.Font.bodyStrong())
                .foregroundStyle(Theme.Colors.ink)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if owned {
                StatusBadge(text: "ACTIVE", color: Theme.Colors.accentGreen)
                    .padding(.trailing, Theme.Space.xs)
            } else {
                Text(tier.priceLabel)
                    .font(Theme.Font.body().monospacedDigit())
                    .foregroundStyle(Theme.Colors.mute)
                buyButton
            }
        }
        .padding(.vertical, Theme.Space.sm)
        .padding(.leading, Theme.Space.md)
        .padding(.trailing, Theme.Space.sm)
        // As tall as a row with a Buy button, so an ACTIVE row doesn't shrink.
        .frame(minHeight: 52)
        .background(shape.fill(Theme.Colors.surfaceElevated))
        .overlay(shape.strokeBorder(highlighted ? Theme.Colors.primary : Theme.Colors.hairline,
                                    lineWidth: highlighted ? 1.5 : 1))
    }

    @ViewBuilder
    private var buyButton: some View {
        let buy = Button {
            if let buyURL { NSWorkspace.shared.open(buyURL) }
        } label: {
            // With the style's padding that's 64pt, so primary and tertiary
            // Buy buttons come out the same width.
            Text("Buy").frame(minWidth: 32)
        }
        .disabled(buyURL == nil)
        // Every row's button says Buy, so VoiceOver needs the tier too.
        .accessibilityLabel("Buy \(tier.displayName)")
        if highlighted {
            buy.buttonStyle(.raycastPrimary)
        } else {
            buy.buttonStyle(.raycastTertiary)
        }
    }
}

/// Safari's own app icon, taken from the installed copy, so Viaduct never
/// ships Apple's logo. A globe on a Mac without Safari's app at its usual
/// bundle id.
struct SafariIcon: View {
    private static let image: NSImage = {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
            return NSImage(systemSymbolName: "globe", accessibilityDescription: nil) ?? NSImage()
        }
        return NSWorkspace.shared.icon(forFile: app.path)
    }()

    var body: some View {
        Image(nsImage: Self.image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: 24, height: 24)
            .frame(width: 28, height: 28)
            // The tier's name sits right beside it.
            .accessibilityHidden(true)
    }
}
