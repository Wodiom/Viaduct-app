import Foundation

/// A store-page request sent to the app as a viaduct:// link: install or
/// remove one Chrome Web Store extension in Safari. Viaduct 1.5 also took
/// `browser=firefox` links from its Firefox add-on; those aren't for this app
/// any more and parse as nil.
struct StoreRequest: Equatable {
    enum Action: Equatable {
        case install(name: String?)
        case remove
    }

    var action: Action
    var storeId: String

    /// Nil when the link isn't viaduct://install or viaduct://remove, the id
    /// isn't a Chrome id, or `browser=` names anything but Safari.
    init?(url: URL) {
        guard url.scheme == "viaduct",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let storeId = items.first(where: { $0.name == "id" })?.value,
              ExtensionIdentity.isChromeId(storeId) else { return nil }
        if let item = items.first(where: { $0.name == "browser" }), item.value != "safari" { return nil }
        switch url.host {
        case "install": action = .install(name: items.first(where: { $0.name == "name" })?.value)
        case "remove": action = .remove
        default: return nil
        }
        self.storeId = storeId
    }
}

/// Distributed notification names the store-page extension polls progress on.
/// The Safari appex can't see app files and keeps its own copies of these, so
/// they never change.
enum ProgressBus {
    static let request = Notification.Name("com.magicelk235.viaduct.progress.request")
    static let state = Notification.Name("com.magicelk235.viaduct.progress.state")
}
