import Foundation
import Security
import NetworkExtension

struct HandoffGate {
    private var connectedSince: TimeInterval?

    mutating func ready(_ status: NEVPNStatus, at now: TimeInterval) -> Bool {
        guard status == .connected else {
            connectedSince = nil
            return false
        }
        guard let since = connectedSince else {
            connectedSince = now
            return false
        }
        return now - since >= 0.5
    }
}

// One app-initiated start only. Never put the token in preferences or a shared file.
struct LaunchSession {
    static let key = "flcLaunchToken"
    let token: String
    let options: String?
    let created = ProcessInfo.processInfo.systemUptime
    private let startedAt = Int(Date().timeIntervalSince1970 * 1000)

    init(options: String?) throws {
        self.options = options
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        token = bytes.map { String(format: "%02x", $0) }.joined()
    }

    var startOptions: [String: NSObject] { [Self.key: token as NSString] }

    static func received(_ values: [String: NSObject]?) -> String? {
        guard let value = values?[key] as? String, value.utf8.count == 32,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    func reply(path: String, connected: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [String: Any]? {
        guard connected, now >= created, now - created < 90 else { return nil }
        // No digest: the caller must reconcile its profile after authenticating the socket.
        var result: [String: Any] = ["path": path, "token": token, "startedAt": startedAt]
        result["options"] = options
        return result
    }
}

// Reuse only for the same system connection AND the same listener.
struct ResumeTicket: Codable {
    let date: Date
    let inode: UInt64
    let token: String

    func matches(_ date: Date?, _ inode: UInt64) -> Bool {
        self.date == date && self.inode == inode &&
            LaunchSession.received([LaunchSession.key: token as NSString]) != nil
    }
}

enum JoinPolicy {
    // A profile can narrow the search, never grant access to a container.
    static func groups(_ hint: String, _ allowed: [String]?) -> [String] {
        let valid = Set((allowed ?? [hint]).filter {
            $0.range(of: #"^group\.[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)*$"#, options: .regularExpression) != nil
        })
        return (valid.contains(hint) ? [hint] : []) + valid.subtracting([hint]).sorted()
    }

    // Only retry a missing read-only session response; never restart the VPN.
    @MainActor static func reply(join: Bool, active: () -> Bool,
                                 send: () async throws -> Data?) async throws -> Data? {
        if let data = try await send() { return data }
        guard join else { return nil }
        for ms: UInt64 in [100, 250, 500] {
            guard active() else { break }
            try await Task.sleep(nanoseconds: ms * 1_000_000)
            guard active() else { break }
            if let data = try await send() { return data }
        }
        return nil
    }
}
