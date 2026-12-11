import SwiftUI

/// Asks before acting on a viaduct:// link that didn't come from the store
/// page's buttons. Any web page or app can open one, so the user confirms
/// what it asks for.
@MainActor
final class StoreLinkPrompt: ObservableObject {
    static let shared = StoreLinkPrompt()

    struct Question: Identifiable {
        let id = UUID()
        let request: StoreRequest
        /// For an install, the name the link gave; for a removal, the name of
        /// what would be removed.
        let name: String?
        let confirm: () -> Void
    }

    @Published var question: Question?

    /// One question at a time: links that arrive while it's up are dropped.
    func ask(_ request: StoreRequest, name: String?, confirm: @escaping () -> Void) {
        guard question == nil else { return }
        // The question is an alert on the main window, which is usually closed.
        MainWindow.show()
        question = Question(request: request, name: name, confirm: confirm)
    }
}

extension View {
    /// Hosts the link question on the main window.
    func storeLinkPrompt() -> some View {
        modifier(StoreLinkPromptHost())
    }
}

private struct StoreLinkPromptHost: ViewModifier {
    @ObservedObject private var prompt = StoreLinkPrompt.shared

    func body(content: Content) -> some View {
        content.alert(item: $prompt.question) { q in
            let quoted = q.name.map { "“\($0)”" }
            switch q.request.action {
            case .install:
                return Alert(title: Text("Install \(quoted ?? "this extension") in Safari?"),
                             message: Text("This didn't come from the Add to Safari button. Install it only if you meant to."),
                             primaryButton: .default(Text("Install")) { confirm(q) },
                             secondaryButton: .cancel())
            case .remove:
                return Alert(title: Text("Remove \(quoted ?? "this extension") from Safari?"),
                             message: Text("This didn't come from the Remove from Safari button. Remove it only if you meant to."),
                             primaryButton: .destructive(Text("Remove")) { confirm(q) },
                             secondaryButton: .cancel())
            }
        }
    }

    /// The install checks that no question is up, so this one goes first.
    private func confirm(_ q: StoreLinkPrompt.Question) {
        prompt.question = nil
        q.confirm()
    }
}
