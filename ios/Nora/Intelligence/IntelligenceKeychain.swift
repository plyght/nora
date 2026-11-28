import Foundation
import Security

/// Keychain storage for Nora Intelligence: the ChatGPT credentials, the issued
/// `oaiapp_…` client id, and this install's stable host id. This device only,
/// available after first unlock (so a background refresh can read it), never in
/// defaults or on disk.
nonisolated enum IntelligenceKeychain {
    private static let service = "com.plyght.nora.chatgpt"

    enum Item: String {
        case credentials
        case clientID = "client-id"
        case hostID = "host-id"
        /// Email from the last validated ID token, kept after sign-out as `login_hint`.
        case loginHint = "login-hint"
    }

    static func data(_ item: Item) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    @discardableResult
    static func set(_ data: Data, for item: Item) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ item: Item) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
        ] as CFDictionary)
    }

    static func string(_ item: Item) -> String? { data(item).flatMap { String(data: $0, encoding: .utf8) } }
    static func setString(_ s: String, for item: Item) { set(Data(s.utf8), for: item) }

    static func credentials() -> ChatGPTCredentials? {
        data(.credentials).flatMap { try? JSONDecoder().decode(ChatGPTCredentials.self, from: $0) }
    }

    static func setCredentials(_ c: ChatGPTCredentials) {
        if let d = try? JSONEncoder().encode(c) { set(d, for: .credentials) }
    }

    /// The stable, opaque, non-identifying `ext_agent_host_id` for this install.
    static func hostID() -> String {
        if let id = string(.hostID) { return id }
        let id = "urn:uuid:" + UUID().uuidString.lowercased()
        setString(id, for: .hostID)
        return id
    }
}
