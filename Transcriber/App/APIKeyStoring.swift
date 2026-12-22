import Foundation

/// Where LLM API keys are kept. The app uses the Keychain (`APIKeyStore`);
/// the ViewModel tests are built without that file and use a store in
/// memory, so they can never touch the user's stored keys.
protocol APIKeyStoring: AnyObject {
    /// A missing item is an empty key. A failed read throws.
    func read(for baseURL: URL) throws -> String
    /// An empty key deletes the stored one.
    func save(_ key: String, for baseURL: URL) throws
}

enum APIKeyError: LocalizedError {
    case readFailed(Int32)
    case saveFailed(Int32)
    case deleteFailed(Int32)
    case invalidService
    case invalidKey
    case urlAsKey

    var errorDescription: String? {
        switch self {
        case .readFailed(let status): String(localized: "Could not read the API key from Keychain (\(status)).")
        case .saveFailed(let status): String(localized: "Keychain could not save the API key (\(status)).")
        case .deleteFailed(let status): String(localized: "Keychain could not delete the API key (\(status)).")
        case .invalidService: String(localized: "Invalid API service address.")
        case .invalidKey: String(localized: "Invalid API key. Paste the key as a single line.")
        case .urlAsKey: String(localized: "That is a URL, not an API key")
        }
    }

    static func validate(_ key: String) throws {
        let lowercase = key.lowercased()
        if lowercase.hasPrefix("http://") || lowercase.hasPrefix("https://") { throw Self.urlAsKey }
        if key.rangeOfCharacter(from: .controlCharacters) != nil { throw Self.invalidKey }
    }
}

enum APIKeyAccount {
    static func name(for baseURL: URL) throws -> String {
        guard let host = baseURL.host()?.lowercased(), !host.isEmpty,
              let scheme = baseURL.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw APIKeyError.invalidService
        }
        // Only the official HTTPS origin owns the original account name.
        if scheme == "https", host == "openrouter.ai", baseURL.port == nil || baseURL.port == 443 {
            return "openrouter"
        }
        let authority = baseURL.port.map { "\(host):\($0)" } ?? host
        // Preserve HTTPS account names, but never send their keys over HTTP
        // or give a single-label host access to the legacy account.
        return scheme == "http" || authority == "openrouter" ? "\(scheme)://\(authority)" : authority
    }
}
