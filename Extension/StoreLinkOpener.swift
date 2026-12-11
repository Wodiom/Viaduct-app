import AppKit

/// Hands the store page's Add and Remove clicks to the Viaduct app as
/// viaduct:// links. The app only runs links that come from this extension
/// without asking, and it tells by checking the signature of the process that
/// opened the link.
enum StoreLinkOpener {
    /// The app's `LinkSender.received`: posted with the link as its object
    /// once the app has checked who sent it.
    static let received = Notification.Name("com.magicelk235.viaduct.link.received")

    /// viaduct://install?id=…[&name=…] or viaduct://remove?id=…; nil for any
    /// other action, or an id that isn't a Chrome Web Store id.
    static func link(action: String?, id: String?, name: String?) -> URL? {
        guard let id, isChromeId(id), action == "install" || action == "remove" else { return nil }
        var items = [URLQueryItem(name: "id", value: id)]
        if action == "install", let name, !name.isEmpty {
            // URLComponents leaves "+" alone, and anything reading the query as
            // a form would turn it into a space, so the name gets stricter escaping.
            items.append(URLQueryItem(name: "name", value: name.addingPercentEncoding(withAllowedCharacters: valueAllowed)))
        }
        var components = URLComponents()
        components.scheme = "viaduct"
        components.host = action
        components.percentEncodedQueryItems = items
        return components.url
    }

    /// Opens `link`, then calls `done` once the app says it has it, or with the
    /// error. The app can only check this process while it runs, so it waits
    /// up to `timeout`; a link the app gets later still arrives, and asks
    /// before doing anything. The sandbox doesn't let the extension pick an
    /// app by path, so the link goes to whichever app owns viaduct://.
    static func open(_ link: URL, timeout: TimeInterval = 10, done: @escaping ([String: Any]) -> Void) {
        let center = DistributedNotificationCenter.default()
        let lock = NSLock()
        var finished = false
        var observer: NSObjectProtocol?
        let finish: ([String: Any]) -> Void = { reply in
            lock.lock()
            let first = !finished
            finished = true
            lock.unlock()
            guard first else { return }
            if let observer { center.removeObserver(observer) }
            done(reply)
        }
        observer = center.addObserver(forName: received, object: nil, queue: nil) { note in
            guard note.object as? String == link.absoluteString else { return }
            finish(["ok": true])
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.open(link, configuration: configuration) { _, error in
            if let error { finish(["ok": false, "error": error.localizedDescription]) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(["ok": true]) }
    }

    /// The app's `ExtensionIdentity.isChromeId`: 32 letters a–p.
    private static func isChromeId(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { (UInt8(ascii: "a")...UInt8(ascii: "p")).contains($0) }
    }

    private static let valueAllowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))
}
