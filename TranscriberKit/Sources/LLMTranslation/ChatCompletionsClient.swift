import Foundation
import OpenAI
import Synchronization

public enum LLMServiceError: LocalizedError, Equatable {
    case invalidAPIKey
    case insufficientCredits
    case rateLimited
    case requestFailed(status: Int, message: String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .invalidAPIKey: "The API key was rejected."
        case .insufficientCredits: "The account has no credits left."
        case .rateLimited: "The service is rate limiting requests; try again later."
        case .requestFailed(let status, let message): "The request failed (\(status)): \(message)"
        case .emptyResponse: "The model returned no content."
        }
    }
}

/// Something that answers a chat with JSON matching a schema. `ChatCompletionsClient`
/// in the app, a stub in tests.
public protocol StructuredChatCompleting: Sendable {
    /// Model ids are local to a service. Never put credentials in this URL.
    var cacheEndpoint: URL? { get }

    /// A nil delta resets an incomplete preview before a transport retry.
    func completeJSON(model: String, messages: [ChatMessage], schemaName: String, schema: [String: any Sendable], temperature: Double, onDelta: (String?) -> Void) async throws -> Data
}

extension StructuredChatCompleting {
    public var cacheEndpoint: URL? { nil }
}

public struct ChatMessage: Sendable, Equatable {
    public enum Role: String, Sendable {
        case system, user, assistant
    }

    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

/// Any OpenAI-compatible chat API (OpenRouter, OpenAI, DeepSeek, Ollama,
/// LM Studio, …) asked for JSON that matches a schema.
///
/// Not every server supports strict JSON schemas, so the request steps down
/// when a server rejects one: `json_schema`, then `json_object` with the
/// schema in the prompt, then the prompt alone. The step that worked is
/// remembered. On OpenRouter, requests set `provider.require_parameters` so
/// they only reach providers that honor the schema. Rate limits and server
/// errors are retried with backoff, and so are timeouts and dropped
/// connections.
///
/// Replies are streamed (`stream: true`): a long answer arrives token by token,
/// so the connection is never idle long enough to time out, however long the
/// whole answer takes. A server that ignores `stream` answers with plain JSON,
/// which is read the same way.
public final class ChatCompletionsClient: StructuredChatCompleting {
    public static let defaultRetryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(8)]

    enum OutputMode: Int, CaseIterable {
        case jsonSchema
        case jsonObject
        case promptOnly
    }

    private let baseURL: URL
    private let apiKey: String
    private let session: URLSession
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let workingModes = Mutex<[String: OutputMode]>([:])
    /// Longest silence between two pieces of a reply.
    static let idleTimeout: TimeInterval = 120

    public convenience init(baseURL: URL, apiKey: String, session: URLSession = .shared, retryDelays: [Duration] = defaultRetryDelays) {
        self.init(baseURL: baseURL, apiKey: apiKey, session: session, retryDelays: retryDelays) {
            try await Task.sleep(for: $0)
        }
    }

    init(baseURL: URL, apiKey: String, session: URLSession, retryDelays: [Duration], sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.baseURL = baseURL
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
        self.retryDelays = retryDelays
        self.sleep = sleep
    }

    public var cacheEndpoint: URL? { baseURL }

    var isOpenRouter: Bool {
        guard let host = baseURL.host()?.lowercased() else { return false }
        return host == "openrouter.ai" || host.hasSuffix(".openrouter.ai")
    }

    private func validateEndpoint() throws {
        try Task.checkCancellation()
        guard LLMProvider.isValidBaseURL(baseURL) else { throw URLError(.badURL) }
        let lowercased = apiKey.lowercased()
        guard apiKey.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !lowercased.hasPrefix("https://"), !lowercased.hasPrefix("http://") else {
            throw LLMServiceError.invalidAPIKey
        }
    }

    public func completeJSON(
        model: String,
        messages: [ChatMessage],
        schemaName: String,
        schema: [String: any Sendable],
        temperature: Double,
        onDelta: (String?) -> Void = { _ in }
    ) async throws -> Data {
        try validateEndpoint()
        let provider = LLMProvider.matching(baseURL)
        if apiKey.isEmpty && provider != .custom && provider.needsAPIKey { throw LLMServiceError.invalidAPIKey }
        var mode = workingModes.withLock { $0[model] ?? .jsonSchema }
        while true {
            do {
                let query = try makeQuery(model: model, messages: messages, schemaName: schemaName, schema: schema, temperature: temperature, mode: mode)
                let request = try completionRequest(query, requiresSchema: mode == .jsonSchema)
                let content = try await streamedContent(of: request, onDelta: onDelta)
                guard !content.isEmpty else { throw LLMServiceError.emptyResponse }
                workingModes.withLock { $0[model] = mode }
                return content
            } catch let error as LLMServiceError {
                guard case .requestFailed(let status, _) = error, [400, 422].contains(status),
                      let next = OutputMode(rawValue: mode.rawValue + 1) else { throw error }
                // Keep the server's diagnostic if even a plain prompt fails.
                mode = next
            }
        }
    }

    /// The models the server lists. On OpenRouter, only interactive models
    /// whose providers support structured output (no ":batch" variants).
    public func models() async throws -> [LLMModel] {
        try validateEndpoint()
        var request = URLRequest(url: baseURL.appendingPathComponent("models"))
        if LLMProvider.matching(baseURL) == .openAI { request.timeoutInterval = Self.idleTimeout }
        authorize(&request)
        let list = try await withRetries {
            let (data, response) = try await self.session.data(for: request)
            try Self.check(response, data: data)
            let decoder = JSONDecoder()
            do { return try decoder.decode(ModelList.self, from: data) }
            catch {
                if let envelope = try? decoder.decode(ErrorEnvelope.self, from: data) { throw envelope.error.failure() }
                throw error
            }
        }
        return list.data
            .filter { !isOpenRouter || ($0.supportedParameters?.contains("structured_outputs") ?? false) }
            .filter { !$0.id.hasSuffix(":batch") }
            .map { LLMModel(id: $0.id, name: $0.name ?? $0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func makeQuery(
        model: String,
        messages: [ChatMessage],
        schemaName: String,
        schema: [String: any Sendable],
        temperature: Double,
        mode: OutputMode
    ) throws -> ChatQuery {
        var messages = messages
        if mode != .jsonSchema {
            let schemaText = String(decoding: try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]), as: UTF8.self)
            messages.insert(ChatMessage(role: .system, content: "Reply with only a JSON object (no prose, no code fence) matching this JSON schema:\n\(schemaText)"), at: messages.firstIndex { $0.role != .system } ?? messages.endIndex)
        }
        let format: ChatQuery.ResponseFormat?
        switch mode {
        case .jsonSchema:
            let definition = try JSONDecoder().decode(JSONSchema.self, from: JSONSerialization.data(withJSONObject: schema))
            format = .jsonSchema(.init(name: schemaName, schema: .jsonSchema(definition), strict: true))
        case .jsonObject: format = .jsonObject
        case .promptOnly: format = nil
        }
        return ChatQuery(messages: messages.map { message in
            switch message.role {
            case .system: .system(.init(content: .textContent(message.content)))
            case .user: .user(.init(content: .string(message.content)))
            case .assistant: .assistant(.init(content: .textContent(message.content)))
            }
        }, model: model, responseFormat: format, temperature: temperature, stream: true)
    }

    private func completionRequest(_ query: ChatQuery, requiresSchema: Bool) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        request.timeoutInterval = Self.idleTimeout
        request.httpMethod = "POST"
        authorize(&request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if isOpenRouter {
            request.setValue("Transcriber", forHTTPHeaderField: "X-Title")
        }
        let data = try JSONEncoder().encode(query)
        if isOpenRouter && requiresSchema, var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body["provider"] = ["require_parameters": true]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else {
            request.httpBody = data
        }
        return request
    }

    private func authorize(_ request: inout URLRequest) {
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
    }

    static func extractingJSONObject(_ content: Data) -> Data {
        var filter = ReasoningFilter()
        let visible = filter.append(String(decoding: content, as: UTF8.self))
        return extractObject(from: visible + filter.remainder)
    }

    private static func extractObject(from visible: String) -> Data {
        var text = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```"),
           let openingLine = text.firstIndex(where: \.isNewline), openingLine < text.index(text.endIndex, offsetBy: -3) {
            text = text[text.index(after: openingLine)..<text.index(text.endIndex, offsetBy: -3)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let data = Data(text.utf8)
        if text.hasPrefix("{"), text.hasSuffix("}"), (try? JSONSerialization.jsonObject(with: data)) != nil {
            return data
        }

        var start: Data.Index?
        var depth = 0
        var quoted = false
        var escaped = false
        for (index, byte) in data.enumerated() {
            if quoted {
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { quoted = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "{"):
                if depth == 0 { start = index }
                depth += 1
            case UInt8(ascii: "}") where depth > 0:
                depth -= 1
                if depth == 0, let candidateStart = start {
                    let candidate = Data(data[candidateStart...index])
                    if (try? JSONSerialization.jsonObject(with: candidate)) != nil { return candidate }
                    start = nil
                }
            case UInt8(ascii: "\"") where depth > 0:
                quoted = true
            default:
                break
            }
        }
        return data
    }

    private static func failure(code: String?, type: String?, message: String, status: Int?) -> LLMServiceError {
        switch code ?? type {
        case "invalid_api_key", "authentication_error": return LLMServiceError.invalidAPIKey
        case "insufficient_quota", "billing_hard_limit_reached": return LLMServiceError.insufficientCredits
        case "rate_limit_exceeded", "rate_limit_error": return LLMServiceError.rateLimited
        case "model_not_found": return failure(status: 404, message: message)
        default:
            let fallback = type == "server_error" ? 500 : (type == "invalid_request_error" ? 400 : 0)
            return failure(status: status ?? code.flatMap(Int.init) ?? fallback, message: message)
        }
    }

    /// Extract the object from a streamed (server-sent events) or plain reply.
    private func streamedContent(of request: URLRequest, onDelta: (String?) -> Void) async throws -> Data {
        try await withRetries {
            onDelta(nil)
            let (bytes, response) = try await self.session.bytes(for: request)
            defer { bytes.task.cancel() }  // [DONE] or an error can precede the end of the connection.
            let isEventStream = (response as? HTTPURLResponse)?.mimeType?.lowercased() == "text/event-stream"
            guard isEventStream, (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else {
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                }
                try Self.check(response, data: data)
                return Self.extractingJSONObject(try Self.messageContent(from: data))
            }
            var filter = ReasoningFilter()
            var content = ""
            let decoder = JSONDecoder()
            // SSE keep-alives reset URLSession's idle timeout even when the
            // provider stops sending events. Count only data as progress.
            var lastEvent = ContinuousClock.now
            for try await line in bytes.lines {
                try Task.checkCancellation()
                let now = ContinuousClock.now
                if now - lastEvent >= .seconds(Self.idleTimeout) { throw URLError(.timedOut) }
                guard line.hasPrefix("data:") else {
                    continue  // comments (": keep-alive"), event names, blank lines
                }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard !payload.isEmpty else { continue }
                lastEvent = now
                if payload == "[DONE]" {
                    break
                }
                let chunk = try decoder.decode(StreamChunk.self, from: Data(payload.utf8))
                if let error = chunk.error {
                    throw error.failure()
                }
                if let text = chunk.choices?.first?.delta?.content, !text.isEmpty {
                    let visible = filter.append(text)
                    guard !visible.isEmpty else { continue }
                    content += visible
                    onDelta(visible)
                }
            }
            if !filter.remainder.isEmpty {
                content += filter.remainder
                onDelta(filter.remainder)
            }
            return Self.extractObject(from: content)
        }
    }

    private func withRetries<Result>(_ attempt: () async throws -> Result) async throws -> Result {
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                let result = try await attempt()
                try Task.checkCancellation()
                return result
            } catch where Task.isCancelled {
                throw CancellationError()
            } catch let limit as RateLimit {
                guard retries < retryDelays.count else { throw LLMServiceError.rateLimited }
                try await sleep(limit.delay)
                retries += 1
            } catch where Self.isRetryable(error) && retries < retryDelays.count {
                try await sleep(retryDelays[retries])
                retries += 1
            }
        }
    }

    private static func isRetryable(_ error: any Error) -> Bool {
        switch error {
        case LLMServiceError.rateLimited: true
        case LLMServiceError.requestFailed(let status, _): status == 408 || (500..<600).contains(status)
        case let error as URLError: [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet].contains(error.code)
        default: false
        }
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        guard let response = response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) else {
            return
        }
        let status = response.statusCode
        let error = (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error.failure(httpStatus: status)
            ?? failure(status: status, message: String(decoding: data.prefix(300), as: UTF8.self))
        if status == 429, error == .rateLimited,
           let header = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = Double(header.trimmingCharacters(in: .whitespaces)),
           seconds.isFinite, seconds >= 0 {
            throw RateLimit(delay: .seconds(min(seconds, 60)))
        }
        throw error
    }

    private struct RateLimit: Error {
        let delay: Duration
    }

    private static func failure(status: Int, message: String) -> LLMServiceError {
        switch status {
        case 401: .invalidAPIKey
        case 402: .insufficientCredits
        case 429: .rateLimited
        default: .requestFailed(status: status, message: message)
        }
    }

    private static func messageContent(from data: Data) throws -> Data {
        let completion = try JSONDecoder().decode(ChatCompletion.self, from: data)
        if let error = completion.error {
            throw error.failure()
        }
        guard let content = completion.choices?.first?.message.content, !content.isEmpty else {
            throw LLMServiceError.emptyResponse
        }
        return Data(content.utf8)
    }

    private struct ChatCompletion: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }

            let message: Message
        }

        let choices: [Choice]?
        let error: ErrorBody?
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
            }

            let delta: Delta?
        }

        let choices: [Choice]?
        let error: ErrorBody?
    }

    private struct ErrorEnvelope: Decodable {
        let error: ErrorBody
    }

    private struct ErrorBody: Decodable {
        let message: String
        let code: String?
        let type: String?

        private enum CodingKeys: CodingKey { case message, code, type }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            message = try fields.decode(String.self, forKey: .message)
            type = try? fields.decode(String.self, forKey: .type)
            if let number = try? fields.decode(Int.self, forKey: .code) {
                code = String(number)
            } else {
                code = try? fields.decode(String.self, forKey: .code)
            }
        }

        func failure(httpStatus: Int? = nil) -> LLMServiceError {
            ChatCompletionsClient.failure(code: code, type: type, message: message, status: httpStatus)
        }
    }

    private struct ModelList: Decodable {
        struct Entry: Decodable {
            let id: String
            let name: String?
            let supportedParameters: [String]?

            enum CodingKeys: String, CodingKey {
                case id, name
                case supportedParameters = "supported_parameters"
            }
        }

        let data: [Entry]
    }
}

public struct LLMModel: Hashable, Sendable {
    public let id: String
    /// The server's display name, or the id.
    public let name: String
}
