import SwiftUI

/// Opens when Continue Without Xcode is pressed: what Xcode gives that the
/// no-Xcode route doesn't. Both buttons move setup on, so there's no Not Now.
struct WhyXcodeSheet: View {
    let getXcode: () -> Void
    let continueWithout: () -> Void

    private static let rows = [
        FeatureRow.Item(symbol: "pin.fill", text: "Extensions stay installed for good"),
        FeatureRow.Item(symbol: "lock.fill", text: "Safari opens without asking for your password"),
        FeatureRow.Item(symbol: "iphone", text: "Extensions go to your iPhone and iPad too"),
        FeatureRow.Item(symbol: "arrow.down.circle.fill", text: "Extensions can save files and use their Mac apps"),
    ]

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            SheetGlyph(symbol: "hammer.fill")
            SheetTitle(text: "What you get with Xcode")
            FeatureList(items: Self.rows)
            VStack(spacing: Theme.Space.sm) {
                Button(action: getXcode) {
                    Text("Get Xcode").frame(maxWidth: .infinity)
                }
                .buttonStyle(.raycastPrimary)
                .keyboardShortcut(.defaultAction)
                Button(action: continueWithout) {
                    Text("Continue Without Xcode").frame(maxWidth: .infinity)
                }
                .buttonStyle(.raycastTertiary)
            }
        }
        .centeredSheet()
    }
}

// MARK: - Shared pieces of the no-Xcode sheets

/// The glyph that heads a centered sheet, the way the license sheet's key does.
struct SheetGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 34, weight: .regular))
            .foregroundStyle(Theme.Colors.primary)
            .padding(.bottom, Theme.Space.xs)
            .accessibilityHidden(true)
    }
}

struct SheetTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .heading()
            .font(Theme.Font.headingMD())
            .foregroundStyle(Theme.Colors.ink)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One line of copy under a centered sheet's title.
struct SheetBody: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.Font.body())
            .foregroundStyle(Theme.Colors.body)
            .lineSpacing(2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Numbered steps under a centered sheet's copy, for when Settings needs
/// more than a switch flipped.
struct SheetSteps: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, text in
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                    Text("\(index + 1).")
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.ink)
                    Text(text)
                        .foregroundStyle(Theme.Colors.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(Theme.Font.body())
            }
        }
    }
}

/// A row in a list box: a small tile with a symbol, then one line.
struct FeatureRow: View {
    struct Item: Identifiable {
        let symbol: String
        let text: String
        var id: String { text }
    }

    let item: Item

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: item.symbol)
                .font(.system(size: 14))
                .foregroundStyle(Theme.Colors.primary)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .fill(Theme.Colors.surfaceElevated))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .strokeBorder(Theme.Colors.hairline, lineWidth: 1))
                .accessibilityHidden(true)
            Text(item.text)
                .font(Theme.Font.body())
                .foregroundStyle(Theme.Colors.body)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
    }
}

/// Rows in the same box the device lists use.
struct FeatureList: View {
    let items: [FeatureRow.Item]

    var body: some View {
        DeviceListBox {
            ForEach(items) { item in
                if item.id != items.first?.id {
                    Rectangle().fill(Theme.Colors.hairlineSoft).frame(height: 1)
                }
                FeatureRow(item: item)
            }
        }
    }
}

extension View {
    /// The license sheet's frame: centered column, 460 wide, on the canvas.
    func centeredSheet() -> some View {
        padding(Theme.Space.xxl)
            .frame(width: 460)
            .background(Theme.Colors.canvas)
    }
}
