import Foundation
import Security

/// Keeps LLM API keys in the login Keychain rather than in settings, one per
/// service, so switching services keeps each key.
final class APIKeyStore: APIKeyStoring {
    private let service = "dev.shisheng.Transcriber"

    func read(for baseURL: URL) throws -> String {
        var query = try baseQuery(for: baseURL)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess else { throw APIKeyError.readFailed(status) }
        guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw APIKeyError.invalidKey
        }
        return key
    }

    /// An empty key deletes the stored one.
    func save(_ key: String, for baseURL: URL) throws {
        let query = try baseQuery(for: baseURL)
        guard !key.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw APIKeyError.deleteFailed(status) }
            return
        }
        // An update failure must leave the previous key intact.
        let data = Data(key.utf8)
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw APIKeyError.saveFailed(status) }
    }

    private func baseQuery(for baseURL: URL) throws -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: try APIKeyAccount.name(for: baseURL),
        ]
    }
}
