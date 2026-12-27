import Foundation
import Security

// No shared group, no synchronization or backups. One entry, replaced on each new session.
enum TicketStore {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "SwiftFlClash") + ".vpn.resume",
         kSecAttrAccount as String: "current"]
    }

    static func clear() { SecItemDelete(query as CFDictionary) }

    static func save(_ ticket: ResumeTicket) {
        guard let data = try? JSONEncoder().encode(ticket) else { return }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        clear()
        SecItemAdd(item as CFDictionary, nil)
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
