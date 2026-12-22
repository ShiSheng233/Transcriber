import Foundation

/// Well-known OpenAI-compatible services, to fill in the base URL. Any other
/// server that speaks `/chat/completions` works as `.custom`.
public enum LLMProvider: String, CaseIterable, Hashable, Sendable, Codable {
    case openRouter
    case openAI
    case deepSeek
    case ollama
    case lmStudio
    case custom

    public var displayName: String {
        switch self {
        case .openRouter: "OpenRouter"
        case .openAI: "OpenAI"
        case .deepSeek: "DeepSeek"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .custom: "Custom"
        }
    }

    /// `nil` for `.custom`. Constant, well-formed literals: the unwraps cannot fail.
    public var baseURL: URL? {
        switch self {
        case .openRouter: URL(string: "https://openrouter.ai/api/v1")!
        case .openAI: URL(string: "https://api.openai.com/v1")!
        case .deepSeek: URL(string: "https://api.deepseek.com/v1")!
        case .ollama: URL(string: "http://localhost:11434/v1")!
        case .lmStudio: URL(string: "http://localhost:1234/v1")!
        case .custom: nil
        }
    }

    /// Local servers run without a key.
    public var needsAPIKey: Bool {
        switch self {
        case .ollama, .lmStudio: false
        case .openRouter, .openAI, .deepSeek, .custom: true
        }
    }

    /// Where to get a key, if the service has a page for it.
    public var keysPage: URL? {
        switch self {
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")!
        case .openAI: URL(string: "https://platform.openai.com/api-keys")!
        case .deepSeek: URL(string: "https://platform.deepseek.com/api_keys")!
        case .ollama, .lmStudio, .custom: nil
        }
    }

    /// An API root to which the client can append /models and /chat/completions.
    public static func isValidBaseURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host(percentEncoded: false), !host.isEmpty, !host.contains(where: \.isWhitespace),
              url.user() == nil, url.password() == nil, url.fragment() == nil else { return false }
        return url.port.map { (1...65535).contains($0) } ?? true
    }

    /// Only an explicit LLM_API_KEY may be sent to an arbitrary CLI endpoint.
    package static func apiKey(for url: URL, environment: [String: String]) -> String {
        if let key = environment["LLM_API_KEY"], !key.isEmpty { return key }
        guard isValidBaseURL(url), url.scheme?.lowercased() == "https", (url.port ?? 443) == 443 else { return "" }
        let host = url.host()?.lowercased()
        if host == openRouter.baseURL?.host() { return environment["OPENROUTER_API_KEY"] ?? "" }
        if host == openAI.baseURL?.host() { return environment["OPENAI_API_KEY"] ?? "" }
        return ""
    }

    /// The preset whose base URL this is, or `.custom`.
    public static func matching(_ url: URL) -> LLMProvider {
        allCases.first { $0.baseURL == url } ?? .custom
    }
}
