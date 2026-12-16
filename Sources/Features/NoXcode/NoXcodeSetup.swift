import SwiftUI

/// The popups that take a Mac onto the no-Xcode route, in order: what Xcode
/// would give, Accessibility, then the Mac password. One sheet on the main
/// window shows whichever is up.
@MainActor
final class NoXcodeSetup: ObservableObject {
    static let shared = NoXcodeSetup()

    enum Page: Equatable {
        case whyXcode
        case accessibility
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

    /// Continue Without Xcode on the Xcode step.
    func begin(getXcode: @escaping () -> Void, finished: @escaping () -> Void) {
        self.getXcode = getXcode
        self.finished = finished
        isActive = true
        page = .whyXcode
    }

    /// Accessibility was turned off since the user chose this route, or
    /// narrowed to Safari only. Without full access the agent can't load
    /// anything, so ask again.
    func askForAccessibilityIfNeeded(vm: ConverterViewModel) {
        guard page == nil, vm.noXcodeChosen, vm.history.records.contains(where: { $0.temporary == true }),
              AccessibilityAccess.grant != .full else { return }
        finished = nil
        page = .accessibility
    }

    func chooseXcode() {
        let action = getXcode
        close()
        action?()
    }

    func continueWithoutXcode() {
        ConverterViewModel.shared.noXcodeChosen = true
        if AccessibilityAccess.grant == .full {
            askForPasswordOrFinish()
        } else {
            page = .accessibility
        }
    }

    func accessibilityGranted() {
        // Asked again at launch, where Accessibility was all that was missing.
        if finished == nil {
            close()
        } else {
            askForPasswordOrFinish()
        }
    }

    /// Someone who already saved the password, say before running setup
    /// again, isn't asked for it a second time.
    private func askForPasswordOrFinish() {
        if NoXcodeState.shared.passwords.hasPassword {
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
