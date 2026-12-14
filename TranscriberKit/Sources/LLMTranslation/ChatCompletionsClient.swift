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
    /// A nil delta resets an incomplete preview before a transport retry.
    func completeJSON(model: String, messages: [ChatMessage], schemaName: String, schema: [String: any Sendable], temperature: Double, onDelta: (String?) -> Void) async throws -> Data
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
    private let openAI: OpenAI?
    private let retryDelays: [Duration]
    private let workingMode = Mutex(OutputMode.jsonSchema)
    /// Longest silence between two pieces of a reply.
    static let idleTimeout: TimeInterval = 120

    public init(baseURL: URL, apiKey: String, session: URLSession = .shared, retryDelays: [Duration] = defaultRetryDelays) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = session
        // MacPaw's stream creates its own URLSession, ignores an injected session,
        // and requires OpenAI's full event schema. Other providers may send just
        // a delta, plain JSON or numeric errors, and need their HTTP status intact.
        openAI = LLMProvider.matching(baseURL) == .openAI && session === URLSession.shared
            ? OpenAI(configuration: .init(token: apiKey.isEmpty ? nil : apiKey, timeoutInterval: Self.idleTimeout))
            : nil
        self.retryDelays = retryDelays
    }

    var isOpenRouter: Bool {
        baseURL.host()?.hasSuffix("openrouter.ai") == true
    }

    public func completeJSON(
        model: String,
        messages: [ChatMessage],
        schemaName: String,
        schema: [String: any Sendable],
        temperature: Double,
        onDelta: (String?) -> Void = { _ in }
    ) async throws -> Data {
        var mode = workingMode.withLock { $0 }
        while true {
            do {
                let query = try makeQuery(model: model, messages: messages, schemaName: schemaName, schema: schema, temperature: temperature, mode: mode)
                let content: Data
                if let openAI {
                    content = try await withRetries {
                        onDelta(nil)
                        return try await Self.stream(query, using: openAI, onDelta: onDelta)
                    }
                } else {
                    let request = try compatibleRequest(query, requiresSchema: mode == .jsonSchema)
                    content = try await streamedContent(of: request, onDelta: onDelta)
                }
                workingMode.withLock { $0 = mode }
                return mode == .jsonSchema ? content : Self.strippingCodeFence(content)
            } catch LLMServiceError.requestFailed(let status, _) where [400, 422].contains(status) {
                // Most likely the output format: step down and try again.
                guard let next = OutputMode(rawValue: mode.rawValue + 1) else {
                    throw LLMServiceError.requestFailed(status: status, message: "the server rejected every JSON output mode")
                }
                mode = next
            }
        }
    }

    /// The models the server lists. On OpenRouter, only interactive models
    /// whose providers support structured output (no ":batch" variants).
    public func models() async throws -> [LLMModel] {
        if let openAI {
            let result = try await withRetries {
                do { return try await openAI.models() }
                catch { throw Self.serviceError(error) }
            }
            return result.data.filter { !$0.id.hasSuffix(":batch") }
                .map { LLMModel(id: $0.id, name: $0.id) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("models"))
        authorize(&request)
        let data = try await send(request)
        let list = try JSONDecoder().decode(ModelList.self, from: data)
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

    private func compatibleRequest(_ query: ChatQuery, requiresSchema: Bool) throws -> URLRequest {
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

    /// Models without a JSON mode sometimes wrap the object in ```json … ```.
    static func strippingCodeFence(_ content: Data) -> Data {
        let text = String(decoding: content, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("```"), let start = text.firstIndex(of: "\n"), let end = text.range(of: "```", options: .backwards), end.lowerBound > start else {
            return Data(text.utf8)
        }
        return Data(text[text.index(after: start)..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        try await withRetries {
            let (data, response) = try await self.session.data(for: request)
            try Self.check(response, data: data)
            return data
        }
    }

    private static func stream(_ query: ChatQuery, using client: OpenAI, onDelta: (String?) -> Void) async throws -> Data {
        var content = Data()
        do {
            for try await chunk in client.chatsStream(query: query) {
                guard let text = chunk.choices.first?.delta.content, !text.isEmpty else { continue }
                content.append(contentsOf: text.utf8)
                onDelta(text)
            }
            try Task.checkCancellation()
        } catch {
            throw serviceError(error)
        }
        guard !content.isEmpty else { throw LLMServiceError.emptyResponse }
        return content
    }

    // MacPaw returns either the decoded OpenAI error or a bare HTTP status.
    static func serviceError(_ error: any Error) -> any Error {
        if case OpenAIError.statusError(_, let status) = error {
            return failure(status: status, message: HTTPURLResponse.localizedString(forStatusCode: status))
        }
        guard let api = (error as? APIErrorResponse)?.error else { return error }
        switch api.code ?? api.type {
        case "invalid_api_key", "authentication_error": return LLMServiceError.invalidAPIKey
        case "insufficient_quota", "billing_hard_limit_reached": return LLMServiceError.insufficientCredits
        case "rate_limit_exceeded", "rate_limit_error": return LLMServiceError.rateLimited
        case "model_not_found": return failure(status: 404, message: api.message)
        default:
            let status = api.type == "server_error" ? 500 : (api.type == "invalid_request_error" ? 400 : 0)
            return failure(status: status, message: api.message)
        }
    }

    /// The message text of a streamed (server-sent events) or plain reply.
    private func streamedContent(of request: URLRequest, onDelta: (String?) -> Void) async throws -> Data {
        try await withRetries {
            onDelta(nil)
            let (bytes, response) = try await self.session.bytes(for: request)
            let isEventStream = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true
            guard isEventStream, (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else {
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                }
                try Self.check(response, data: data)
                return try Self.messageContent(from: data)
            }
            var content = Data()
            let decoder = JSONDecoder()
            for try await line in bytes.lines {
                guard line.hasPrefix("data:") else {
                    continue  // comments (": keep-alive"), event names, blank lines
                }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" {
                    break
                }
                let chunk = try decoder.decode(StreamChunk.self, from: Data(payload.utf8))
                if let error = chunk.error {
                    throw LLMServiceError.requestFailed(status: error.code ?? 0, message: error.message)
                }
                if let text = chunk.choices?.first?.delta?.content, !text.isEmpty {
                    content.append(contentsOf: text.utf8)
                    onDelta(text)
                }
            }
            guard !content.isEmpty else {
                throw LLMServiceError.emptyResponse
            }
            return content
        }
    }

    private func withRetries<Result>(_ attempt: () async throws -> Result) async throws -> Result {
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await attempt()
            } catch where Task.isCancelled {
                throw CancellationError()
            } catch where Self.isRetryable(error) && retries < retryDelays.count {
                try await Task.sleep(for: retryDelays[retries])
                retries += 1
            }
        }
    }

    private static func isRetryable(_ error: any Error) -> Bool {
        switch error {
        case LLMServiceError.rateLimited: true
        case LLMServiceError.requestFailed(let status, _): status >= 500
        case let error as URLError: [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet].contains(error.code)
        default: false
        }
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) else {
            return
        }
        let message = (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error.message
            ?? String(decoding: data.prefix(300), as: UTF8.self)
        throw failure(status: status, message: message)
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
            throw LLMServiceError.requestFailed(status: error.code ?? 0, message: error.message)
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
        let code: Int?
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
