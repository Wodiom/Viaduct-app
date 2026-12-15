import SwiftUI

/// Before converting without Xcode: the parts of this extension that only an
/// Xcode build can give it.
struct HostAppWarningSheet: View {
    let name: String
    let icon: NSImage?
    /// `downloads` and `nativeMessaging`, as the compatibility check names them.
    let features: [String]
    let convertAnyway: () -> Void
    let getXcode: () -> Void

    static func rows(for features: [String]) -> [FeatureRow.Item] {
        var rows: [FeatureRow.Item] = []
        if features.contains("downloads") {
            rows.append(.init(symbol: "arrow.down.circle.fill", text: "Saving files to your Mac"))
        }
        if features.contains("nativeMessaging") {
            rows.append(.init(symbol: "macwindow", text: "Connecting to its app on this Mac"))
        }
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            HStack(spacing: Theme.Space.md) {
                iconTile
                Text("Parts of \(name) need Xcode")
                    .heading()
                    .font(Theme.Font.headingMD())
                    .foregroundStyle(Theme.Colors.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            FeatureList(items: Self.rows(for: features))
            HStack(spacing: Theme.Space.sm) {
                Spacer()
                Button("Convert Anyway", action: convertAnyway)
                    .buttonStyle(.raycastTertiary)
                Button("Get Xcode", action: getXcode)
                    .buttonStyle(.raycastPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 420)
        .background(Theme.Colors.canvas)
    }

    private var iconTile: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
        return Group {
            if let icon {
                Image(nsImage: icon)
                    .resizable().interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Theme.Colors.primary)
            }
        }
        .frame(width: 40, height: 40)
        .background(Color.clear.liquidGlass(radius: Theme.Radius.lg))
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}

extension View {
    /// The host-feature question for the conversion in flight. The main window
    /// hosts it for a single conversion, the batch sheet for a batch, since a
    /// window shows one sheet at a time.
    func hostAppWarningSheet(vm: ConverterViewModel, blocked: Bool) -> some View {
        modifier(HostAppWarningHost(vm: vm, blocked: blocked))
    }
}

private struct HostAppWarningHost: ViewModifier {
    @ObservedObject var vm: ConverterViewModel
    let blocked: Bool

    private var showing: Binding<Bool> {
        // Both buttons answer it, so a dismissal never has to.
        Binding(get: { vm.hostAppWarning != nil && !blocked }, set: { _ in })
    }

    /// The manifest's name unless it's an untranslated key, then the name the
    /// conversion goes by.
    private var name: String {
        if let info = vm.extInfo, !info.name.hasPrefix("__MSG_") { return info.name }
        return vm.options.appName
    }

    func body(content: Content) -> some View {
        content.sheet(isPresented: showing) {
            HostAppWarningSheet(name: name, icon: vm.extInfo?.icon, features: vm.hostAppWarning ?? [],
                                convertAnyway: vm.convertWithoutHostApp,
                                getXcode: {
                                    vm.hostAppWarning = nil
                                    vm.openXcodeInstall()
                                })
                .interactiveDismissDisabled()
                .tint(Theme.Colors.primary)
        }
    }
}
