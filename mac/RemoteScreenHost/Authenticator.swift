import Foundation
import OpenDirectory
import SystemConfiguration

enum Authenticator {
    enum Result {
        case success(shortName: String)
        case failure(String)
    }

    static let genericFailure = "Invalid username or password."

    /// Verifies a local macOS account's password. Slow by design (password hashing); call off the main thread.
    static func verify(username: String, password: String, requireConsoleUser: Bool) -> Result {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else { return .failure(genericFailure) }
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: name, attributes: nil)
            try record.verifyPassword(password)
            let shortName = record.recordName ?? name
            if requireConsoleUser, let console = consoleUser(), console != shortName {
                return .failure("Only \(console), who is logged in on this Mac, may connect.")
            }
            return .success(shortName: shortName)
        } catch {
            return .failure(genericFailure)
        }
    }

    static func consoleUser() -> String? {
        var uid: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?, name != "loginwindow" else { return nil }
        return name
    }
}
