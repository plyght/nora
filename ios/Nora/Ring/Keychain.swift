import Foundation
import Security

/// The ring's 16-byte auth key is the only credential Nora holds. It lives in the
/// Keychain (this device only, available after first unlock so background syncs
/// work), never in the database or defaults.
enum Keychain {
    private static let service = "com.plyght.nora.ring"
    private static let account = "auth-key"

    static func saveKey(_ hex: String) throws {
        let data = Data(hex.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func loadKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteKey() {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }

    /// Accepts "00112233…", with or without spaces/colons; returns 32 lowercase hex chars.
    static func normalize(_ input: String) -> String? {
        let hex = input.lowercased().filter { "0123456789abcdef".contains($0) }
        return hex.count == 32 ? hex : nil
    }
}
