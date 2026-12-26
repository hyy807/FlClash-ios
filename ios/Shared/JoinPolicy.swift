import Foundation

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
