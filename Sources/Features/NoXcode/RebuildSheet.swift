import SwiftUI

/// Once Xcode is ready, offers to rebuild the extensions installed without
/// it. Asked once per launch; Not Now waits for the next one.
@MainActor
final class RebuildPrompt: ObservableObject {
    static let shared = RebuildPrompt()

    @Published var isPresented = false
    /// The temporary extensions the popup lists. Kept after it closes, so the
    /// list doesn't empty while the sheet slides away.
    @Published private(set) var records: [ConversionRecord] = []
    private var offered = false

    /// At launch: Xcode may have been installed while Viaduct was closed.
    func checkAtLaunch(vm: ConverterViewModel) {
        Task.detached(priority: .utility) {
            let status = CLIRunner.xcodeStatus()
            await MainActor.run { self.offerIfNeeded(xcode: status, vm: vm) }
        }
    }

    func offerIfNeeded(xcode: CLIRunner.XcodeStatus, vm: ConverterViewModel) {
        // A conversion in flight would be cancelled by the batch; ask later.
        guard !offered, xcode == .ready, !vm.isRunning, !ConversionQueue.shared.isRunning else { return }
        let temporary = vm.history.records.filter { $0.temporary == true }
        guard !temporary.isEmpty else { return }
        offered = true
        records = temporary
        isPresented = true
    }

    func notNow() {
        isPresented = false
    }

    /// Converts every listed extension again, through the same batch as any
    /// other. Xcode is ready, so each one comes out as a regular build and
    /// replaces its temporary record (see `ConversionHistory.add`).
    func rebuild(vm: ConverterViewModel) {
        isPresented = false
        let items = records.map(Self.item(for:))
        // Let this sheet close before the batch's opens on the same window.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            ConversionQueue.shared.start(items, vm: vm)
        }
    }

    /// The record's archived source, under the name its record goes by, so
    /// the new build replaces it.
    static func item(for record: ConversionRecord) -> QueueItem {
        let source = URL(fileURLWithPath: record.sourcePath)
        var item = QueueItem(name: record.resolvedAppName, iconPNG: record.iconData,
                             storeId: record.storeId, chromeId: record.chromeId) {
            guard FileManager.default.fileExists(atPath: source.path) else { throw SourceGone() }
            return source
        }
        // The extension was already converted once; moving it to Xcode
        // doesn't spend the free plan again.
        item.charge = .rebuild(freeRemovesAt: record.freeRemovesAt)
        return item
    }

    private struct SourceGone: LocalizedError {
        var errorDescription: String? {
            "The original file has moved or been deleted, so it can't be converted again."
        }
    }

    #if DEBUG
    /// The screenshot tour's stand-in list.
    func showForUITour(_ records: [ConversionRecord]) {
        self.records = records
        isPresented = true
    }
    #endif
}

/// Lists the extensions installed without Xcode and offers to rebuild them
/// now that Xcode is there.
struct RebuildSheet: View {
    let records: [ConversionRecord]
    let notNow: () -> Void
    let rebuild: () -> Void

    /// Past this many rows the list scrolls.
    private static let visibleRows = 5

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Text("Rebuild your extensions with Xcode")
                .heading()
                .font(Theme.Font.headingMD())
                .foregroundStyle(Theme.Colors.ink)
                .fixedSize(horizontal: false, vertical: true)
            DeviceListBox {
                if records.count > Self.visibleRows {
                    ScrollView { rows }
                        .frame(height: CGFloat(Self.visibleRows) * 45 + 22)
                } else {
                    rows
                }
            }
            Text("Safari stops asking for your password. Anything saved in them, like settings and sign-ins, won't come along.")
                .font(Theme.Font.body())
                .foregroundStyle(Theme.Colors.body)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Space.sm) {
                Spacer()
                Button("Not Now", action: notNow)
                    .buttonStyle(.raycastTertiary)
                    .keyboardShortcut(.cancelAction)
                Button("Rebuild", action: rebuild)
                    .buttonStyle(.raycastPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 420)
        .background(Theme.Colors.canvas)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(records) { record in
                if record.id != records.first?.id {
                    Rectangle().fill(Theme.Colors.hairlineSoft).frame(height: 1)
                }
                HStack(spacing: Theme.Space.md) {
                    HistoryIcon(iconData: record.iconData,
                                monogram: record.name.first.map(String.init)?.uppercased() ?? "?")
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                    Text(record.name)
                        .font(Theme.Font.body())
                        .foregroundStyle(Theme.Colors.body)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
            }
        }
    }
}

extension View {
    /// The Rebuild popup, hosted on the main window. It waits while another
    /// sheet owns the window.
    func rebuildSheet(_ prompt: RebuildPrompt, vm: ConverterViewModel, blocked: Bool) -> some View {
        modifier(RebuildSheetHost(prompt: prompt, vm: vm, blocked: blocked))
    }
}

private struct RebuildSheetHost: ViewModifier {
    @ObservedObject var prompt: RebuildPrompt
    let vm: ConverterViewModel
    let blocked: Bool

    private var showing: Binding<Bool> {
        // Both buttons answer it, so a dismissal never has to.
        Binding(get: { prompt.isPresented && !blocked }, set: { _ in })
    }

    func body(content: Content) -> some View {
        content.sheet(isPresented: showing) {
            RebuildSheet(records: prompt.records, notNow: prompt.notNow, rebuild: { prompt.rebuild(vm: vm) })
                .interactiveDismissDisabled()
                .tint(Theme.Colors.primary)
        }
    }
}
