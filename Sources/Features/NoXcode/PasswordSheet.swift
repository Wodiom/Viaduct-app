import SwiftUI

/// Asks for the Mac password ViaductAgent types when Safari wants it to load
/// the temporary extensions. Nothing is saved until the account accepts it.
struct PasswordSheet: View {
    let verifier: PasswordVerifying
    let store: PasswordStore
    /// Called once the password is in the keychain, before `done`.
    let saved: () -> Void
    /// Called after Save or Not Now.
    let done: () -> Void

    @State private var password: String
    @State private var problem: Problem?
    @State private var checking = false
    @FocusState private var focused: Bool

    enum Problem: Equatable {
        case wrong
        case notSaved

        var text: String {
            switch self {
            case .wrong:    return "That isn't your Mac password."
            case .notSaved: return "Viaduct couldn't save it. Try again."
            }
        }
    }

    init(verifier: PasswordVerifying, store: PasswordStore, password: String = "",
         problem: Problem? = nil, saved: @escaping () -> Void = {}, done: @escaping () -> Void) {
        self.verifier = verifier
        self.store = store
        self.saved = saved
        self.done = done
        _password = State(initialValue: password)
        _problem = State(initialValue: problem)
    }

    private var hasText: Bool { !password.isEmpty }

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            SheetGlyph(symbol: "lock.fill")
            SheetTitle(text: "Save your Mac password")
            SheetBody(text: "Without Xcode, Safari asks for it each time it opens. Viaduct can enter it for you.")
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                SecureField("The password you use to log in to this Mac", text: $password)
                    .textFieldStyle(.glass)
                    .overlay(problem == nil ? nil : RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                        .strokeBorder(Theme.Colors.accentRed, lineWidth: 1))
                    .focused($focused)
                    .disabled(checking)
                    .onChange(of: password) { _ in problem = nil }
                    .accessibilityLabel("Mac password")
                if let problem {
                    Text(problem.text)
                        .tracked()
                        .font(Theme.Font.caption())
                        .foregroundStyle(Theme.Colors.accentRed)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: Theme.Space.sm) {
                Button(action: save) {
                    HStack(spacing: 6) {
                        if checking { ProgressView().controlSize(.small) }
                        Text("Save")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.raycastPrimary)
                .disabled(!hasText || checking)
                // Return in the field lands here.
                .keyboardShortcut(hasText ? .defaultAction : nil)
                Button(action: done) {
                    Text("Not Now").frame(maxWidth: .infinity)
                }
                .buttonStyle(.raycastTertiary)
                .keyboardShortcut(.cancelAction)
                .disabled(checking)
            }
        }
        .centeredSheet()
        .onAppear { focused = true }
    }

    /// A wrong password counts as a failed login, so it's checked only when
    /// the user presses Save, never while typing.
    private func save() {
        guard hasText, !checking else { return }
        let typed = password
        let verifier = verifier
        checking = true
        Task {
            let ok = await Task.detached(priority: .userInitiated) { verifier.verify(typed) }.value
            checking = false
            guard ok else {
                problem = .wrong
                return
            }
            do {
                try store.save(typed)
                password = ""
                saved()
                done()
            } catch {
                problem = .notSaved
            }
        }
    }
}
