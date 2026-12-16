import Foundation
import OpenDirectory

/// Checks a password before Viaduct saves it, so the agent never types a
/// wrong one into Safari.
protocol PasswordVerifying {
    func verify(_ password: String) -> Bool
}

/// Checks the password against the current user's local account. A wrong
/// password counts as a failed login attempt, like one typed at the login
/// window, so call it only with something the user entered.
struct LocalAccountVerifier: PasswordVerifying {
    func verify(_ password: String) -> Bool {
        do {
            let node = try ODNode(session: ODSession.default(), name: "/Local/Default")
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch {
            return false
        }
    }
}
