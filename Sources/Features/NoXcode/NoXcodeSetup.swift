import SwiftUI

/// The popups that take a Mac onto the no-Xcode route, in order: what Xcode
/// would give, Accessibility, Full Disk Access, then the Mac password. One
/// sheet on the main window shows whichever is up.
@MainActor
final class NoXcodeSetup: ObservableObject {
    static let shared = NoXcodeSetup(accessibility: { AccessibilityAccess.grant },
                                     canReadSafariState: { DiskAccess.canReadSafariState },
                                     hasPassword: { NoXcodeState.shared.passwords.hasPassword },
                                     chooseNoXcode: { ConverterViewModel.shared.noXcodeChosen = true })

    enum Page: Equatable {
        case whyXcode
        case accessibility
        case diskAccess
        case password
    }

    @Published var page: Page?
    /// From Continue Without Xcode until the last popup closes. Setup holds
    /// its place meanwhile.
    @Published private(set) var isActive = false

    /// Back to the Xcode step's own fix, when the user picks Xcode after all.
    private var getXcode: (() -> Void)?
    /// Setup moves on once the last popup closes.
    private var finished: (() -> Void)?

    private let accessibility: () -> AccessibilityAccess.Grant
    private let canReadSafariState: () -> Bool
    private let hasPassword: () -> Bool
    private let chooseNoXcode: () -> Void

    init(accessibility: @escaping () -> AccessibilityAccess.Grant, canReadSafariState: @escaping () -> Bool,
         hasPassword: @escaping () -> Bool, chooseNoXcode: @escaping () -> Void) {
        self.accessibility = accessibility
        self.canReadSafariState = canReadSafariState
        self.hasPassword = hasPassword
        self.chooseNoXcode = chooseNoXcode
    }

    /// Continue Without Xcode on the Xcode step.
    func begin(getXcode: @escaping () -> Void, finished: @escaping () -> Void) {
        self.getXcode = getXcode
        self.finished = finished
        isActive = true
        page = .whyXcode
    }

    /// At launch, for access turned off since the user chose this route.
    func askForAccessIfNeeded(vm: ConverterViewModel) {
        askForAccessIfNeeded(runsWithoutXcode: vm.noXcodeChosen
            && vm.history.records.contains(where: { $0.temporary == true }))
    }

    /// Without full Accessibility (off, or narrowed to Safari only) the agent
    /// can't load anything. Without Full Disk Access it still loads, but
    /// can't tell what Safari already has or what the user removed.
    func askForAccessIfNeeded(runsWithoutXcode: Bool) {
        guard page == nil, runsWithoutXcode else { return }
        if accessibility() != .full {
            finished = nil
            page = .accessibility
        } else if !canReadSafariState() {
            finished = nil
            page = .diskAccess
        }
    }

    func chooseXcode() {
        let action = getXcode
        close()
        action?()
    }

    func continueWithoutXcode() {
        chooseNoXcode()
        if accessibility() == .full {
            askForDiskAccessOrGoOn()
        } else {
            page = .accessibility
        }
    }

    func accessibilityGranted() {
        askForDiskAccessOrGoOn()
    }

    func diskAccessGranted() {
        goOn()
    }

    private func askForDiskAccessOrGoOn() {
        if canReadSafariState() {
            goOn()
        } else {
            page = .diskAccess
        }
    }

    /// When asked again at launch, access was all that was missing, so the
    /// popup just closes. In setup the password comes next.
    private func goOn() {
        if finished == nil {
            close()
        } else {
            askForPasswordOrFinish()
        }
    }

    /// Someone who already saved the password, say before running setup
    /// again, isn't asked for it a second time.
    private func askForPasswordOrFinish() {
        if hasPassword() {
            passwordDone()
        } else {
            page = .password
        }
    }

    func passwordDone() {
        let action = finished
        close()
        action?()
    }

    private func close() {
        page = nil
        isActive = false
        getXcode = nil
        finished = nil
    }
}

extension View {
    /// The no-Xcode popups, hosted on the main window.
    func noXcodeSetupSheet(_ setup: NoXcodeSetup) -> some View {
        modifier(NoXcodeSetupSheet(setup: setup))
    }
}

private struct NoXcodeSetupSheet: ViewModifier {
    @ObservedObject var setup: NoXcodeSetup

    private var showing: Binding<Bool> {
        // Every page ends through its own buttons, never by dismissing.
        Binding(get: { setup.page != nil }, set: { _ in })
    }

    func body(content: Content) -> some View {
        content.sheet(isPresented: showing) {
            Group {
                switch setup.page {
                case .whyXcode?:
                    WhyXcodeSheet(getXcode: setup.chooseXcode, continueWithout: setup.continueWithoutXcode)
                case .accessibility?:
                    AccessibilityGate(granted: setup.accessibilityGranted)
                case .diskAccess?:
                    DiskAccessGate(granted: setup.diskAccessGranted)
                case .password?:
                    PasswordSheet(verifier: LocalAccountVerifier(), store: KeychainPasswordStore.live(),
                                  done: setup.passwordDone)
                case nil:
                    EmptyView()
                }
            }
            .interactiveDismissDisabled()
            .tint(Theme.Colors.primary)
        }
    }
}
