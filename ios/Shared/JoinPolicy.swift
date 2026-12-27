import Foundation
import Security
import NetworkExtension

// A late callback must not resume the continuation a second time.
@MainActor final class ProviderReply {
    private var waiting: CheckedContinuation<Data?, Error>?
    private var timer: Task<Void, Never>?

    private func finish(_ result: Result<Data?, Error>) {
        guard let continuation = waiting else { return }
        waiting = nil
        timer?.cancel()
        timer = nil
        continuation.resume(with: result)
    }

    static func request(milliseconds: UInt64, send: (@escaping (Data?) -> Void) throws -> Void) async throws -> Data? {
        let box = ProviderReply()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                box.waiting = continuation
                box.timer = Task {
                    do { try await Task.sleep(nanoseconds: milliseconds * 1_000_000) } catch { return }
                    box.finish(.success(nil))
                }
                do {
                    try send { [weak box] data in
                        Task { @MainActor in box?.finish(.success(data)) }
                    }
                } catch { box.finish(.failure(error)) }
            }
        }, onCancel: {
            Task { @MainActor in box.finish(.failure(CancellationError())) }
        })
    }
}

// Only pass the launch token in start options; never use preferences or a shared file.
struct LaunchSession {
    static let key = "flcLaunchToken"
    let token: String

    init() throws {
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
        guard join else { return try await send() }
        func attempt() async throws -> Data? {
            try Task.checkCancellation()
            do { return try await send() }
            catch is CancellationError { throw CancellationError() }
            catch { if !active() { throw error }; return nil }
        }
        if let data = try await attempt() { return data }
        for ms: UInt64 in [100, 250, 500] {
            guard active() else { break }
            try await Task.sleep(nanoseconds: ms * 1_000_000)
            guard active() else { break }
            if let data = try await attempt() { return data }
        }
        return nil
    }
}
