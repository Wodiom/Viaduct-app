import AppKit
import Security

/// Who sent the viaduct:// link the app is handling. Any web page or local
/// process can open one, so only links from Viaduct's own Safari extension
/// run straight away; everything else asks first (`StoreLinkPrompt`).
enum LinkSender {
    /// The Safari extension, which opens store-page links for the Add and
    /// Remove buttons. Its copy of `received` lives in SafariWebExtensionHandler.
    static let extensionIdentifier = "com.magicelk235.viaduct.Extension"

    /// Posted with the link as its object once the app has checked who sent
    /// it. The extension waits for it, because the check needs the sender
    /// still running.
    static let received = Notification.Name("com.magicelk235.viaduct.link.received")

    /// True when the Apple event being handled came from Viaduct's Safari
    /// extension, signed by the same team as this app. Call it while that
    /// event is being handled.
    static func currentEventIsFromExtension() -> Bool {
        guard let requirement = extensionRequirement,
              let token = NSAppleEventManager.shared().currentAppleEvent?
                  .attributeDescriptor(forKeyword: AEKeyword(keySenderAuditTokenAttr))?.data
        else { return false }
        return process(auditToken: token, meets: requirement)
    }

    /// Nil when this app has no team (an ad hoc local build): then no sender
    /// passes and every link asks.
    private static let extensionRequirement: SecRequirement? =
        ownTeamIdentifier().flatMap { requirement(identifier: extensionIdentifier, team: $0) }

    /// Code with this identifier, signed through Apple by this team.
    static func requirement(identifier: String, team: String) -> SecRequirement? {
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(identifier)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    /// False when the process has exited, which is why senders wait for `received`.
    static func process(auditToken: Data, meets requirement: SecRequirement) -> Bool {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: auditToken] as CFDictionary,
                                             [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
