import AppKit
import os
import UserNotifications

private let log = Logger(subsystem: "com.magicelk235.viaduct.agent", category: "notifier")

/// Posts the agent's notifications. Clicking one opens Viaduct's Extensions
/// settings, where every one of them can be dealt with.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    enum Message: String {
        case newPassword = "Save your new Mac password in Viaduct."
        case failed = "Viaduct couldn't load your extensions."
        case accessibility = "Viaduct needs Accessibility access to load your extensions."
    }

    static let settingsURL = URL(string: "viaduct://settings?tab=extensions")!
    /// A message already shown this recently isn't shown again: a run that
    /// keeps failing the same way shouldn't post on every Safari launch.
    static let repeatInterval: TimeInterval = 10 * 60

    private let center = UNUserNotificationCenter.current()
    private var lastPosted: [Message: Date] = [:]
    private var askedForAuthorization = false

    /// Sets itself as the notification center's delegate, so create it before
    /// the app finishes launching: a click that launched the agent is
    /// delivered then.
    override init() {
        super.init()
        center.delegate = self
    }

    func post(_ message: Message, now: Date = Date()) {
        if let last = lastPosted[message], now.timeIntervalSince(last) < Self.repeatInterval { return }
        lastPosted[message] = now

        // Nothing to ask permission for until there's something to say.
        guard !askedForAuthorization else {
            add(message)
            return
        }
        askedForAuthorization = true
        center.requestAuthorization(options: [.alert]) { [weak self] granted, error in
            if let error {
                log.error("Notification permission request failed: \(error.localizedDescription, privacy: .public)")
            }
            if granted { self?.add(message) }
        }
    }

    private func add(_ message: Message) {
        let content = UNMutableNotificationContent()
        content.body = message.rawValue
        // One identifier per message, so a repeat replaces the one before it
        // in Notification Center instead of piling up.
        let request = UNNotificationRequest(identifier: "com.magicelk235.viaduct.agent.\(message)",
                                            content: content, trigger: nil)
        center.add(request) { error in
            if let error {
                log.error("Couldn't post a notification: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        NSWorkspace.shared.open(Self.settingsURL)
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
