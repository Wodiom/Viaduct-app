import SwiftUI

// MARK: - Shared pieces

enum DeviceText {
    /// "iPhone" or "iPad", from the device's model or name.
    static func kind(_ modelOrName: String) -> String {
        modelOrName.localizedCaseInsensitiveContains("iPad") ? "iPad" : "iPhone"
    }

    static func symbol(_ modelOrName: String) -> String {
        kind(modelOrName) == "iPad" ? "ipad" : "iphone"
    }

    static func state(_ device: Device) -> String {
        switch device.blocker {
        case .unreachable: return "Not connected"
        case .locked: return "Locked"
        case .developerModeOff: return "Developer Mode is off"
        default: return device.connection == .wifi ? "Connected over Wi-Fi" : "Connected"
        }
    }

    /// The one thing to do when no device can take an install, or nil when
    /// one can.
    static func hint(_ devices: [Device], canSign: Bool) -> (title: String, steps: [String])? {
        if !canSign {
            return ("Sign in to Xcode", ["In Xcode, open Settings, then Accounts.",
                                         "Add your Apple account. A free one works."])
        }
        if devices.contains(where: { $0.blocker == nil }) { return nil }
        if let device = devices.first(where: { $0.blocker == .developerModeOff }) {
            return ("Turn on Developer Mode", ["On \(device.name), open Settings, then Privacy & Security.",
                                               "Turn on Developer Mode and restart when it asks."])
        }
        if let device = devices.first(where: { $0.blocker == .locked }) {
            return ("Unlock \(device.name)", ["Unlock it, then look again."])
        }
        return ("Connect your iPhone or iPad", ["Plug it into this Mac with a cable.",
                                                "Unlock it and tap Trust."])
    }
}

/// One device in a list: glyph, name, where it stands, and a trailing control.
struct DeviceRow<Control: View>: View {
    let name: String
    let model: String
    let state: String
    var dimmed = false
    var selected = false
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            control()
            Image(systemName: DeviceText.symbol(model))
                .font(.system(size: 14))
                .foregroundStyle(Theme.Colors.primary)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .fill(Theme.Colors.surfaceElevated))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .strokeBorder(Theme.Colors.hairline, lineWidth: 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(Theme.Font.bodyStrong())
                    .foregroundStyle(dimmed ? Theme.Colors.ash : Theme.Colors.ink)
                    .lineLimit(1).truncationMode(.middle)
                Text(state)
                    .font(Theme.Font.caption())
                    .foregroundStyle(Theme.Colors.mute)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .background(selected ? Theme.Colors.primary.opacity(0.10) : .clear)
        .overlay(selected ? RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
            .strokeBorder(Theme.Colors.primary, lineWidth: 1.5) : nil)
        .contentShape(Rectangle())
    }
}

/// The rows inside one hairline-edged box.
struct DeviceListBox<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) { content() }
            .background(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .fill(Theme.Colors.surface))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Colors.hairline, lineWidth: 1))
    }
}

/// The steps for the one thing standing in the way.
struct DeviceHintBox: View {
    let title: String
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(title)
                .font(Theme.Font.bodyStrong())
                .foregroundStyle(Theme.Colors.ink)
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                Text(steps.count > 1 ? "\(i + 1). \(step)" : step)
                    .font(Theme.Font.body())
                    .foregroundStyle(Theme.Colors.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
            .fill(Theme.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
            .strokeBorder(Theme.Colors.hairline, lineWidth: 1))
    }
}

/// Reads the device list through the engine, installing the engine first on
/// a Mac that doesn't have it yet.
@MainActor
final class DeviceListModel: ObservableObject {
    @Published private(set) var list: DeviceList?
    @Published private(set) var loading = false
    private let sync: DeviceSync

    init(sync: DeviceSync) { self.sync = sync }

    var devices: [Device] {
        if case .devices(let devices)? = list { return devices }
        return []
    }

    var error: String? {
        if case .failed(let message)? = list { return message }
        return nil
    }

    func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        await ConverterViewModel.shared.ensureCLIInstalled()
        list = await sync.listDevices()
    }
}

/// The refresh glyph every device list carries.
struct RefreshDevicesButton: View {
    @ObservedObject var model: DeviceListModel

    var body: some View {
        if model.loading {
            ProgressView().controlSize(.small).frame(width: 28, height: 28)
        } else {
            Button { Task { await model.load() } } label: {
                Image(systemName: "arrow.clockwise").foregroundStyle(Theme.Colors.primary)
            }
            .buttonStyle(.raycastGhost)
            .help("Look again")
        }
    }
}

// MARK: - Install one extension

/// "Install on iPhone or iPad…" for one extension: pick a device, install,
/// and say how it went.
struct DeviceInstallSheet: View {
    let record: ConversionRecord
    @ObservedObject var sync: DeviceSync
    let canSign: Bool
    let dismiss: () -> Void

    @StateObject private var model: DeviceListModel
    @State private var selected: String?
    @State private var stage = Stage.picking

    enum Stage: Equatable {
        case picking
        case installing(Device)
        case done(Device)
        case failed(String)
    }

    init(record: ConversionRecord, sync: DeviceSync, canSign: Bool, dismiss: @escaping () -> Void) {
        self.record = record
        self.sync = sync
        self.canSign = canSign
        self.dismiss = dismiss
        _model = StateObject(wrappedValue: DeviceListModel(sync: sync))
    }

    private var ready: [Device] { model.devices.filter { $0.blocker == nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            switch stage {
            case .picking: picking
            case .installing(let device): installing(device)
            case .done(let device): done(device)
            case .failed(let error): failed(error)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 420)
        .task { await reload() }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: stage)
    }

    private var title: some View {
        Text("Install \(record.resolvedAppName) on iPhone or iPad")
            .font(Theme.Font.headingMD())
            .foregroundStyle(Theme.Colors.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var picking: some View {
        HStack(alignment: .firstTextBaseline) {
            title
            Spacer(minLength: Theme.Space.sm)
            RefreshDevicesButton(model: model)
        }
        if model.list == nil {
            HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                .frame(height: 60)
        } else if let error = model.error {
            Text(error)
                .font(Theme.Font.body())
                .foregroundStyle(Theme.Colors.accentRed)
                .fixedSize(horizontal: false, vertical: true)
        } else if let hint = DeviceText.hint(model.devices, canSign: canSign) {
            DeviceHintBox(title: hint.title, steps: hint.steps)
        } else {
            DeviceListBox {
                ForEach(model.devices) { device in
                    if device.id != model.devices.first?.id {
                        Rectangle().fill(Theme.Colors.hairlineSoft).frame(height: 1)
                    }
                    let usable = device.blocker == nil
                    DeviceRow(name: device.name, model: device.model, state: DeviceText.state(device),
                              dimmed: !usable, selected: selected == device.id) {
                        Image(systemName: selected == device.id ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(selected == device.id ? Theme.Colors.primary : Theme.Colors.ash)
                    }
                    .onTapGesture { if usable { selected = device.id } }
                    .accessibilityAddTraits(selected == device.id ? .isSelected : [])
                }
            }
        }
        HStack(spacing: Theme.Space.sm) {
            Spacer()
            Button("Cancel", action: dismiss)
                .buttonStyle(.raycastGhost)
                .keyboardShortcut(.cancelAction)
            Button("Install", action: install)
                .buttonStyle(.raycastPrimary)
                .disabled(selected == nil || !canSign)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func installing(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            title
            VStack(spacing: Theme.Space.xs) {
                Text("Installing on \(device.name)…")
                    .font(Theme.Font.bodyStrong())
                    .foregroundStyle(Theme.Colors.ink)
                Text("This takes a minute or two. You can close this; it keeps going.")
                    .font(Theme.Font.caption())
                    .foregroundStyle(Theme.Colors.mute)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            ProgressView()
                .progressViewStyle(.linear)
                .tint(Theme.Colors.accentGreen)
            HStack {
                Spacer()
                Button("Close", action: dismiss)
                    .buttonStyle(.raycastTertiary)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func done(_ device: Device) -> some View {
        outcome(symbol: "checkmark.circle.fill", color: Theme.Colors.accentGreen,
                title: "\(record.resolvedAppName) is on \(device.name)",
                body: "Turn it on in Settings › Apps › Safari › Extensions on your \(DeviceText.kind(device.model)).") {
            Button("Done", action: dismiss)
                .buttonStyle(.raycastPrimary)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func failed(_ error: String) -> some View {
        outcome(symbol: "xmark.octagon.fill", color: Theme.Colors.accentRed,
                title: "Couldn't install \(record.resolvedAppName)", body: error) {
            Button("Close", action: dismiss)
                .buttonStyle(.raycastGhost)
                .keyboardShortcut(.cancelAction)
            Button("Try Again") {
                stage = .picking
                Task { await reload() }
            }
            .buttonStyle(.raycastPrimary)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func outcome<Buttons: View>(symbol: String, color: Color, title: String, body: String,
                                        @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(spacing: Theme.Space.lg) {
            VStack(spacing: Theme.Space.sm) {
                Image(systemName: symbol)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(color)
                Text(title)
                    .font(Theme.Font.headingSM())
                    .foregroundStyle(Theme.Colors.ink)
                    .multilineTextAlignment(.center)
                Text(body)
                    .font(Theme.Font.body())
                    .foregroundStyle(Theme.Colors.mute)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: Theme.Space.sm) {
                Spacer()
                buttons()
            }
        }
    }

    private func reload() async {
        await model.load()
        // The device every extension goes to comes first, then the first
        // one that can take it.
        if selected.map({ id in ready.contains { $0.id == id } }) != true {
            selected = (ready.first { sync.isSynced($0.udid) } ?? ready.first)?.id
        }
    }

    private func install() {
        guard let device = ready.first(where: { $0.id == selected }) else { return }
        stage = .installing(device)
        Task {
            let result = await sync.installNow(record, udid: device.udid, deviceName: device.name)
            stage = result.ok ? .done(device) : .failed(result.error ?? "The install stopped without saying why.")
        }
    }
}

// MARK: - Every extension on these devices

/// The devices every extension goes to, as a checkbox per device. Used by
/// setup and by Settings, which each put `RefreshDevicesButton(model:)` in
/// their own header. Devices already chosen stay listed while they're away,
/// so they can be turned off.
struct DeviceSyncPicker: View {
    @ObservedObject var sync: DeviceSync
    @ObservedObject var model: DeviceListModel

    private struct Entry: Identifiable {
        let id: String
        let name: String
        let model: String
        let state: String
    }

    private var entries: [Entry] {
        let listed = model.devices.map { Entry(id: $0.udid, name: $0.name, model: $0.model, state: DeviceText.state($0)) }
        let away = sync.syncedDevices
            .filter { synced in !model.devices.contains { $0.udid == synced.udid } }
            .map { Entry(id: $0.udid, name: $0.name, model: $0.name, state: "Not connected") }
        return listed + away
    }

    var body: some View {
        Group {
            if model.list == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 44)
            } else if let error = model.error {
                Text(error)
                    .font(Theme.Font.caption())
                    .foregroundStyle(Theme.Colors.accentRed)
                    .fixedSize(horizontal: false, vertical: true)
            } else if entries.isEmpty {
                DeviceHintBox(title: "Connect your iPhone or iPad",
                              steps: ["Plug it into this Mac with a cable.", "Unlock it and tap Trust."])
            } else {
                DeviceListBox {
                    ForEach(entries) { entry in
                        if entry.id != entries.first?.id {
                            Rectangle().fill(Theme.Colors.hairlineSoft).frame(height: 1)
                        }
                        DeviceRow(name: entry.name, model: entry.model, state: entry.state) {
                            Toggle("", isOn: Binding(
                                get: { sync.isSynced(entry.id) },
                                set: { sync.setSynced($0, udid: entry.id, name: entry.name) }))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .accessibilityLabel("Install every extension on \(entry.name)")
                        }
                    }
                }
            }
        }
        .task { await model.load() }
    }
}
