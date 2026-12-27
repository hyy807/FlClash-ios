import Foundation
import Security
import os

// No shared group, no synchronization or backups. One entry, replaced on each new session.
enum TicketStore {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "SwiftFlClash") + ".vpn.resume",
         kSecAttrAccount as String: "current"]
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "app", category: "vpn-ticket")

    static func clear() {
        let code = SecItemDelete(query as CFDictionary)
        if code != errSecSuccess && code != errSecItemNotFound { log.error("ticket delete: \(code)") }
    }

    static func save(_ ticket: ResumeTicket) {
        guard let data = try? JSONEncoder().encode(ticket) else { return }
        let values: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var code = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if code == errSecItemNotFound {
            let item = query.merging(values) { _, value in value }
            code = SecItemAdd(item as CFDictionary, nil)
        }
        if code != errSecSuccess { log.error("ticket save: \(code)") }
    }

    static func load() -> ResumeTicket? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ResumeTicket.self, from: data)
    }
}
