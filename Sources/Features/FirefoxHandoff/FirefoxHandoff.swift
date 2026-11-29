import AppKit
import ServiceManagement
import SwiftUI

/// Viaduct's sibling app for Firefox.
enum Lavaduct {
    static let pageURL = URL(string: "https://wodiom.com/lavaduct")!
}

/// Viaduct 1.5's Firefox launch agent behind a protocol, so tests can stand
/// in a fake.
protocol LegacyFirefoxAgent {
    var status: SMAppService.Status { get }
    func unregister() throws
}

/// The launch agent Viaduct 1.5 registered to keep Firefox add-ons loading.
/// It ran `Contents/Helpers/ViaductHelper agent`, which became the bundled
/// node running persist. The plist stays in `Contents/Library/LaunchAgents`
/// only so this can still unregister it.
struct ViaductFirefoxAgent: LegacyFirefoxAgent {
    static let plistName = "com.magicelk235.viaduct.firefox-agent.plist"

    private let service = SMAppService.agent(plistName: Self.plistName)

    var status: SMAppService.Status { service.status }

    func unregister() throws { try service.unregister() }
}

/// Firefox moved to Lavaduct. The first launch of this version stops what 1.5
/// left running for Firefox: it unregisters 1.5's agent, which launchd then
/// stops, and deletes the Add to Firefox button's native messaging manifest,
/// whose helper is gone from the app. Persist's state folder and the add-ons
/// it keeps stay as they are: Lavaduct reads the same folder and loads them
/// again with an agent of its own, so the two must never run at once.
///
/// The add-ons were loaded as temporary add-ons, so a Firefox that's open
/// keeps them until it quits; after that they're back only once Lavaduct runs.
struct FirefoxHandoff {
    var agent: LegacyFirefoxAgent
    /// Persist's state folder, `~/Library/Application Support/lavaduct`. Only read.
    var stateDir: URL
    /// Where 1.5 put the Add to Firefox button's native messaging host.
    var hostManifest: URL
    var defaults: UserDefaults

    /// The Add to Firefox button, which persist keeps like any add-on. It
    /// isn't something the user converted, so it doesn't count as theirs.
    static let storeButtonId = "store-button@viaduct.magicelklabs.com"

    private static let doneKey = "firefoxHandoffDone"
    private static let noticeKey = "firefoxMovedNoticePending"
    /// What 1.5 kept for Firefox in the app's defaults.
    static let legacyKeys = ["targetBrowser", "firefoxProfilePath", "firefoxPendingSince",
                             "firefoxAgentBuild", "firefoxDisclosureAccepted"]

    static var live: FirefoxHandoff {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return FirefoxHandoff(
            agent: ViaductFirefoxAgent(),
            stateDir: support.appendingPathComponent("lavaduct", isDirectory: true),
            hostManifest: support.appendingPathComponent("Mozilla/NativeMessagingHosts/com.magicelk235.viaduct.json"),
            defaults: .standard)
    }

    /// Does the handoff once per Mac. True when the user had add-ons Viaduct
    /// kept in Firefox, so they should hear where Firefox went. An agent that
    /// won't unregister is tried again on the next launch, and says nothing
    /// until then.
    func run() -> Bool {
        guard !defaults.bool(forKey: Self.doneKey) else { return false }
        switch agent.status {
        case .enabled, .requiresApproval:
            do {
                try agent.unregister()
            } catch {
                NSLog("Viaduct: couldn't unregister the Firefox agent: %@", error.localizedDescription)
                return false
            }
        default:
            break
        }
        try? FileManager.default.removeItem(at: hostManifest)
        Self.legacyKeys.forEach(defaults.removeObject)
        defaults.set(true, forKey: Self.doneKey)
        return keptAddonCount() > 0
    }

    /// The add-ons persist keeps, the store button aside. Persist lists them
    /// in `persistent.json`, one entry per add-on and profile.
    func keptAddonCount() -> Int {
        struct Kept: Decodable { let id: String }
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("persistent.json")),
              let kept = try? JSONDecoder().decode([Kept].self, from: data) else { return 0 }
        return kept.filter { $0.id != Self.storeButtonId }.count
    }

    static func noticePending(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: noticeKey)
    }

    static func setNoticePending(_ pending: Bool, in defaults: UserDefaults) {
        defaults.set(pending, forKey: noticeKey)
    }
}

/// The one-time notice that Firefox moved to Lavaduct.
private struct FirefoxMovedNotice: ViewModifier {
    @ObservedObject var vm: ConverterViewModel
    /// Something else holds the window (setup, the batch sheet), so this waits.
    let blocked: Bool

    static let title = "Firefox moved to Lavaduct"
    static let message = "Your Firefox add-ons stay on until Firefox quits. Install Lavaduct to keep them, with nothing to convert again."

    private var showing: Binding<Bool> {
        Binding(get: { vm.showFirefoxMovedNotice && !vm.showPaywall && !blocked },
                set: { if !$0 { vm.showFirefoxMovedNotice = false } })
    }

    func body(content: Content) -> some View {
        content.alert(Self.title, isPresented: showing) {
            Button("Get Lavaduct") {
                vm.showFirefoxMovedNotice = false
                NSWorkspace.shared.open(Lavaduct.pageURL)
            }
            Button("Not Now", role: .cancel) { vm.showFirefoxMovedNotice = false }
        } message: {
            Text(Self.message)
        }
    }
}

extension View {
    /// The main window's "Firefox moved to Lavaduct" notice.
    func firefoxMovedNotice(vm: ConverterViewModel, blocked: Bool) -> some View {
        modifier(FirefoxMovedNotice(vm: vm, blocked: blocked))
    }
}
