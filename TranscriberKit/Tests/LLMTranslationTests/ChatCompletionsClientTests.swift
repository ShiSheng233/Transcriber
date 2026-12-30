import Foundation
import Synchronization
import Testing
import TranscriberCore
@testable import LLMTranslation

/// Serves canned HTTP responses in order and records requests.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    struct Response {
        let status: Int
        let body: String
        var contentType = "application/json"
        var networkError: URLError.Code?
        var retryAfter: String?
    }

    static let state = Mutex<(responses: [Response], requests: [URLRequest])>(([], []))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var recorded = request
        if let stream = request.httpBodyStream {
            stream.open()
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
            recorded.httpBody = body
        }
        let response = Self.state.withLock { state -> Response in
            state.requests.append(recorded)
            return state.responses.isEmpty ? Response(status: 500, body: "{}") : state.responses.removeFirst()
        }
        if let error = response.networkError {
            client?.urlProtocol(self, didFailWithError: URLError(error))
            return
        }
        var headers = ["Content-Type": response.contentType]
        headers["Retry-After"] = response.retryAfter
        let http = HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized)
struct ChatCompletionsClientTests {
    private func client(
        _ responses: [MockURLProtocol.Response],
        baseURL: URL = LLMProvider.openRouter.baseURL!,
        apiKey: String = "sk-test",
        retryDelays: [Duration] = [.zero, .zero],
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> ChatCompletionsClient {
        MockURLProtocol.state.withLock { $0 = (responses, []) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return ChatCompletionsClient(baseURL: baseURL, apiKey: apiKey, session: URLSession(configuration: configuration), retryDelays: retryDelays, sleep: sleep)
    }

    private func requestBodies() throws -> [[String: Any]] {
        try MockURLProtocol.state.withLock { $0.requests }.map {
            try #require(try JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any])
        }
    }

    private func complete(_ client: ChatCompletionsClient, model: String = "test/model") async throws -> Data {
        try await client.completeJSON(
            model: model,
            messages: [ChatMessage(role: .user, content: "hi")],
            schemaName: SubtitlePrompt.schemaName,
            schema: SubtitlePrompt.schema(),
            temperature: 0.3
        )
    }

    @Test func onlyUsesProviderEnvironmentKeysAtTheirOwnSecureOrigin() {
        var environment = ["OPENROUTER_API_KEY": "router", "OPENAI_API_KEY": "openai"]
        #expect(LLMProvider.apiKey(for: LLMProvider.openRouter.baseURL!, environment: environment) == "router")
        #expect(LLMProvider.apiKey(for: LLMProvider.openAI.baseURL!, environment: environment) == "openai")
        for address in ["http://localhost:11434/v1", "https://notopenrouter.ai/v1", "https://api.openai.com.example/v1",
                        "http://api.openai.com/v1", "https://api.openai.com:8443/v1", "https://openrouter.ai@example.com/v1"] {
            #expect(LLMProvider.apiKey(for: URL(string: address)!, environment: environment).isEmpty)
        }
        environment["LLM_API_KEY"] = "explicit"
        #expect(LLMProvider.apiKey(for: LLMProvider.ollama.baseURL!, environment: environment) == "explicit")
        #expect(LLMProvider.apiKey(for: LLMProvider.openAI.baseURL!, environment: environment) == "explicit")
    }

    @Test func rejectsInvalidEndpointsAndMalformedKeysBeforeSending() async {
        for address in ["file:///tmp/llm", "https://user@example.com/v1", "https://example.com:65536/v1", "https://example.com/#fragment"] {
            let invalid = client([], baseURL: URL(string: address)!)
            await #expect(throws: URLError.self) { try await complete(invalid) }
            await #expect(throws: URLError.self) { try await invalid.models() }
            #expect(MockURLProtocol.state.withLock { $0.requests.isEmpty })
        }
        for key in ["  ", "https://example.com", "one\r\ntwo"] {
            let invalid = client([], apiKey: key)
            await #expect(throws: LLMServiceError.invalidAPIKey) { try await complete(invalid) }
            #expect(MockURLProtocol.state.withLock { $0.requests.isEmpty })
        }
    }

    @Test func anUnrelatedDomainCanListModelsWithoutOpenRouterMetadata() async throws {
        let service = client([.init(status: 200, body: #"{"data":[{"id":"local"}]}"#)],
                             baseURL: URL(string: "https://notopenrouter.ai/v1")!, apiKey: "")
        #expect(try await service.models().map(\.id) == ["local"])
    }

    @Test func sendsStructuredOutputRequestAndReturnsContent() async throws {
        let content = #"{\"lines\":[{\"id\":0,\"text\":\"你好\"}]}"#
        let client = client([.init(status: 200, body: #"{"choices":[{"message":{"content":"\#(content)"}}]}"#)])

        let data = try await complete(client)

        #expect(String(decoding: data, as: UTF8.self) == #"{"lines":[{"id":0,"text":"你好"}]}"#)
        let request = try #require(MockURLProtocol.state.withLock { $0.requests.first })
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        let format = try #require(body["response_format"] as? [String: Any])
        let schema = try #require(format["json_schema"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        #expect(schema["strict"] as? Bool == true)
        #expect((body["provider"] as? [String: Any])?["require_parameters"] as? Bool == true)
    }

    @Test func assemblesAStreamedReply() async throws {
        let stream = [
            #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#,
            ": keep-alive",
            #"data: {"choices":[{"delta":{"content":"{\"lines\":"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"[]}"}}]}"#,
            "data: [DONE]",
        ].joined(separator: "\n\n")
        let client = client([.init(status: 200, body: stream, contentType: "text/event-stream")])

        #expect(String(decoding: try await complete(client), as: UTF8.self) == #"{"lines":[]}"#)
        let body = try #require(try requestBodies().first)
        #expect(body["stream"] as? Bool == true)
    }

    @Test func extractsFencedJSONEvenInSchemaMode() async throws {
        let json = #"{"lines":[{"id":0,"text":"<think>literal dialogue</think>"}]}"#
        let fenced = "<THINK>\n{\"not\":\"the reply\"}\n</ThInK>\n```json\n\(json)\n```"
        let body = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": fenced]]]])
        let service = client([.init(status: 200, body: String(decoding: body, as: UTF8.self))])
        #expect(try await complete(service) == Data(json.utf8))
        let format = try #require(try requestBodies().first?["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
    }

    @Test func extractsFirstBalancedObjectFromProse() {
        let json = #"{"lines":[{"id":5,"text":"a } \"quote\" \\ { b"}]}"#
        let wrapped = "  Here you go:\n\(json)\nAnother object: {\"lines\":[]} done. "
        #expect(ChatCompletionsClient.extractingJSONObject(Data(wrapped.utf8)) == Data(json.utf8))
    }

    @Test func extractsObjectBeforeTrailingBracedCommentary() {
        let json = #"{"lines":[{"id":0,"text":"hello"}]}"#
        let wrapped = "\(json)\nNote: {done}"
        #expect(ChatCompletionsClient.extractingJSONObject(Data(wrapped.utf8)) == Data(json.utf8))
    }

    @Test func skipsBraceNotationBeforeJSONObject() {
        let json = #"{"lines":[{"id":0,"text":"hello"}]}"#
        let wrapped = "Here is {id, text}: \(json)"
        #expect(ChatCompletionsClient.extractingJSONObject(Data(wrapped.utf8)) == Data(json.utf8))
    }

    @Test func trimsUnwrappedAndIncompleteContent() {
        let json = #"{"lines":[]}"#
        #expect(ChatCompletionsClient.extractingJSONObject(Data("  \(json) \n".utf8)) == Data(json.utf8))
        #expect(ChatCompletionsClient.extractingJSONObject(Data("```\r\n\(json)\r\n```".utf8)) == Data(json.utf8))
        #expect(ChatCompletionsClient.extractingJSONObject(Data("<think>\nreasoning\n</think> \n".utf8)).isEmpty)
        #expect(ChatCompletionsClient.extractingJSONObject(Data("  reply: {\"lines\": [ \n".utf8)) == Data("reply: {\"lines\": [".utf8))
    }

    private func event(_ text: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": text]]]])
        return "data: \(String(decoding: data, as: UTF8.self))\n\n"
    }

    @Test func unfinishedReasoningNeverAnswersOrCachesABatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = client([
            .init(status: 200, body: #"{"choices":[{"message":{"content":"<think>draft: {\"lines\":[{\"id\":0,\"text\":\"draft\"}]}"}}]}"#),
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":0,\"text\":\"final\"}]}"}}]}"#),
        ])
        let refiner = SubtitleRefiner(client: service, configuration: .init(model: "test"), cache: .init(directory: directory))
        let input = [TimedText(start: .zero, end: AudioTime(seconds: 1), text: "original")]
        let first = try await refiner.refine(input, job: .polishChinese)
        let cached = try await refiner.refine(input, job: .polishChinese)
        #expect(first.answeredLines == [0: "final"])
        #expect(cached.answeredLines == first.answeredLines)
        #expect(cached.reusedBatchCount == 1)
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 2)
    }

    @Test func filtersReasoningAcrossEventsBeforePreviewAndResetsOnRetry() async throws {
        let draft = try event("<tHi") + event(#"Nk>{"lines":[{"id":0,"text":"draft"}]}"#)
        let final = try draft + event("</THI") + event(#"NK>{"lines":[{"id":"0","text":"你\"#)
            + event(#""<think>好</think>"}]}"#) + "data: [DONE]\n\n"
        let service = client([
            .init(status: 200, body: draft, contentType: "text/event-stream"),
            .init(status: 200, body: final, contentType: "text/event-stream"),
        ])
        let previews = Mutex<[[Int: String]]>([])
        let input = [TimedText(start: .zero, end: AudioTime(seconds: 1), text: "original")]
        let result = try await SubtitleRefiner(client: service, configuration: .init(model: "test"))
            .refine(input, job: .polishChinese) { batch in
                if batch.isPreview { previews.withLock { $0.append(batch.lines) } }
            }
        #expect(result.answeredLines == [0: "你\"<think>好</think>"])
        #expect(previews.withLock { $0 } == [result.answeredLines])
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 2)
    }

    @Test func previewsCompleteLinesAcrossFragmentsAndReplacesInterruptedResults() async throws {
        let interrupted = try event(#"{"lines":[{"id":0,"text":"暂定"},"#)
            + #"data: {"error":{"message":"overloaded","code":503}}"# + "\n\n"
        let stream = try event(#"{"lines":[{"id":0,"text":"你}\"#)
            + event(#""好"},{"id":1,"text":"再见"#)
            + event(#""}]}"#) + "data: [DONE]\n\n"
        let client = client([
            .init(status: 200, body: interrupted, contentType: "text/event-stream"),
            .init(status: 200, body: stream, contentType: "text/event-stream"),
        ])
        let progress = Mutex<[SubtitleRefiner.BatchProgress]>([])
        let segments = ["Hi", "Bye"].enumerated().map { i, text in
            TimedText(start: AudioTime(seconds: Double(i)), end: AudioTime(seconds: Double(i + 1)), text: text)
        }
        let result = try await SubtitleRefiner(client: client, configuration: .init(model: "test/model"))
            .refine(segments, job: .translateSubtitles(targetLanguage: "Chinese")) { batch in
                progress.withLock { $0.append(batch) }
            }
        let events = progress.withLock { $0 }
        #expect(events.filter(\.isPreview).map(\.lines) == [[0: "暂定"], [0: "你}\"好"], [1: "再见"]])
        #expect(events.map(\.completed) == [0, 0, 0, 1])
        #expect(events.last?.lines == result.answeredLines)
        #expect(result.segments.map(\.text) == ["你}\"好", "再见"])
    }

    @Test func reportsAnErrorSentInsideTheStream() async throws {
        let stream = #"data: {"error":{"message":"upstream overloaded","code":503}}"# + "\n\n"
        await #expect(throws: LLMServiceError.self) {
            try await complete(client([.init(status: 200, body: stream, contentType: "text/event-stream")]))
        }
    }

    @Test func preservesTheServerDiagnosticWhenChangingFormatsDoesNotHelp() async {
        let rejection = MockURLProtocol.Response(status: 400, body: #"{"error":{"message":"context length exceeded"}}"#)
        let service = client([rejection, rejection, rejection])
        await #expect(throws: LLMServiceError.requestFailed(status: 400, message: "context length exceeded")) {
            try await complete(service)
        }
    }

    @Test func oneEmptyCompletionCanBeRepaired() async throws {
        let service = client([
            .init(status: 200, body: #"{"choices":[]}"#),
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":0,\"text\":\"valid\"}]}"}}]}"#),
        ])
        let input = [TimedText(start: .zero, end: AudioTime(seconds: 1), text: "a")]
        let result = try await SubtitleRefiner(client: service, configuration: .init(model: "test")).refine(input, job: .polishChinese)
        #expect(result.answeredLines == [0: "valid"])
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 2)
    }

    @Test(arguments: [#"{"choices":[]}"#, #"{"choices":[{"message":{"content":"truncated"}}]}"#, #"{"choices":["#])
    func repairsFormatFailuresTwiceBeforeSucceeding(_ badBody: String) async throws {
        let invalid = MockURLProtocol.Response(status: 200, body: badBody)
        let service = client([
            invalid, invalid,
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":0,\"text\":\"valid\"}]}"}}]}"#),
        ])
        let input = [TimedText(start: .zero, end: AudioTime(seconds: 1), text: "a")]
        let result = try await SubtitleRefiner(client: service, configuration: .init(model: "test")).refine(input, job: .polishChinese)
        #expect(result.answeredLines == [0: "valid"])
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 3)
    }

    @Test func malformedEventAndEnvelopeShareTheRemainingRepairBudget() async throws {
        let service = client([
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":0,\"text\":\"first\"}]}"}}]}"#),
            .init(status: 200, body: "data: {\"choices\":[\n\n", contentType: "text/event-stream"),
            .init(status: 200, body: #"{"choices":["#),
        ])
        let input = ["a", "b"].map { TimedText(start: .zero, end: AudioTime(seconds: 1), text: $0) }
        let result = try await SubtitleRefiner(client: service, configuration: .init(model: "test")).refine(input, job: .polishChinese)
        #expect(result.segments.map(\.text) == ["first", "b"])
        #expect(result.firstFailure != nil)
        let requests = try requestBodies()
        #expect(requests.count == 3)
        for request in requests.dropFirst() {
            let messages = try #require(request["messages"] as? [[String: Any]])
            let content = try #require(messages.last?["content"] as? String)
            let payload = try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
            #expect((payload["lines"] as? [[String: Any]])?.compactMap { $0["id"] as? Int } == [1])
        }
    }

    @Test func retriesBothTransportAndServiceTimeouts() async throws {
        let service = client([
            .init(status: 0, body: "", networkError: .timedOut),
            .init(status: 408, body: "Request timed out"),
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{}"}}]}"#),
        ])
        #expect(try await complete(service) == Data("{}".utf8))
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 3)
    }

    @Test func mapsErrorsInsideSuccessfulHTTPResponses() async throws {
        let service = client([
            .init(status: 200, body: #"data: {"error":{"message":"wait","code":429}}"# + "\n\n", contentType: "text/event-stream"),
            .init(status: 200, body: #"{"error":{"message":"rejected","code":"invalid_api_key"}}"#),
            .init(status: 200, body: #"{"error":{"message":"empty","code":402}}"#),
        ])
        await #expect(throws: LLMServiceError.invalidAPIKey) { try await complete(service) }
        await #expect(throws: LLMServiceError.insufficientCredits) { try await service.models() }
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 3)
    }

    @Test func doesNotRetryExhaustedCreditsAsARateLimit() async {
        let service = client([.init(status: 429, body: #"{"error":{"message":"billing","type":"insufficient_quota"}}"#)])
        await #expect(throws: LLMServiceError.insufficientCredits) { try await complete(service) }
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 1)
    }

    @Test func modelFallbackDoesNotDisableSchemasForOtherModels() async throws {
        let ok = MockURLProtocol.Response(status: 200, body: #"{"choices":[{"message":{"content":"{}"}}]}"#)
        let service = client([.init(status: 422, body: "Unsupported JSON schema"), ok, ok])
        _ = try await complete(service, model: "legacy")
        _ = try await complete(service, model: "modern")
        let last = try #require(try requestBodies().last)
        #expect((last["response_format"] as? [String: Any])?["type"] as? String == "json_schema")
    }

    @Test func cacheDistinguishesIdenticallyNamedModelsAcrossServicesAndTemperatures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LLMReplyCache(directory: directory)
        let input = [TimedText(start: .zero, end: AudioTime(seconds: 1), text: "Hello")]
        func refine(at url: URL, temperature: Double, reply: String) async throws -> String? {
            let body = #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":0,\"text\":\"\#(reply)\"}]}"}}]}"#
            let service = client([.init(status: 200, body: body)], baseURL: url)
            var configuration = SubtitleRefiner.Configuration(model: "local")
            configuration.temperature = temperature
            return try await SubtitleRefiner(client: service, configuration: configuration, cache: cache)
                .refine(input, job: .polishChinese).answeredLines[0]
        }
        #expect(try await refine(at: LLMProvider.ollama.baseURL!, temperature: 0, reply: "A") == "A")
        #expect(try await refine(at: LLMProvider.lmStudio.baseURL!, temperature: 0, reply: "B") == "B")
        #expect(try await refine(at: LLMProvider.lmStudio.baseURL!, temperature: 1, reply: "C") == "C")
        #expect(try await refine(at: LLMProvider.lmStudio.baseURL!, temperature: 1, reply: "D") == "C")
    }

    @Test func malformedLineDoesNotDiscardValidNeighbors() async throws {
        let service = client([
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":0,\"text\":\"first\"},{\"id\":1,\"text\":null}]}"}}]}"#),
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":1,\"text\":\"second\"}]}"}}]}"#),
        ])
        let input = ["a", "b"].map { TimedText(start: .zero, end: AudioTime(seconds: 1), text: $0) }
        let result = try await SubtitleRefiner(client: service, configuration: .init(model: "test")).refine(input, job: .polishChinese)
        #expect(result.answeredLines == [0: "first", 1: "second"])
        let messages = try #require(try requestBodies().last?["messages"] as? [[String: Any]])
        let content = try #require(messages.last?["content"] as? String)
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        #expect((payload["lines"] as? [[String: Any]])?.compactMap { $0["id"] as? Int } == [1])
    }

    @Test func invalidJSONAfterRepairFailsTheBatch() async {
        let invalid = MockURLProtocol.Response(status: 200, body: #"{"choices":[{"message":{"content":"truncated"}}]}"#)
        let service = client([invalid, invalid, invalid])
        let input = [TimedText(start: .zero, end: AudioTime(seconds: 1), text: "a")]
        await #expect(throws: DecodingError.self) {
            try await SubtitleRefiner(client: service, configuration: .init(model: "test")).refine(input, job: .polishChinese)
        }
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 3)
    }

    @Test func partialResultSurvivesRepairFailureAndReportsItsCause() async throws {
        let service = client([
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[{\"id\":0,\"text\":\"first\"}]}"}}]}"#),
            .init(status: 404, body: "no such model"),
        ])
        let input = ["a", "b"].map { TimedText(start: .zero, end: AudioTime(seconds: 1), text: $0) }
        let result = try await SubtitleRefiner(client: service, configuration: .init(model: "test")).refine(input, job: .polishChinese)
        #expect(result.segments.map(\.text) == ["first", "b"])
        #expect(result.firstFailure?.contains("no such model") == true)
    }

    @Test func retriesRateLimitsThenSucceeds() async throws {
        let client = client([
            .init(status: 429, body: #"{"error":{"message":"slow down"}}"#),
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{\"lines\":[]}"}}]}"#),
        ])
        _ = try await complete(client)
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 2)
    }

    @Test(arguments: [
        ("7", Duration.seconds(7)),
        ("600", .seconds(60)),
        ("not a delay", .seconds(1)),
    ])
    func usesRetryAfterOrBackoff(_ header: String, expected: Duration) async throws {
        let delays = Mutex<[Duration]>([])
        let service = client([
            .init(status: 429, body: #"{"error":{"message":"slow down","code":"rate_limit_exceeded"}}"#, retryAfter: header),
            .init(status: 200, body: #"{"choices":[{"message":{"content":"{}"}}]}"#),
        ], baseURL: LLMProvider.openAI.baseURL!, retryDelays: [.seconds(1)]) { delay in
            delays.withLock { $0.append(delay) }
        }
        #expect(try await complete(service) == Data("{}".utf8))
        #expect(delays.withLock { $0 } == [expected])
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 2)
    }

    @Test func exhaustedRateLimitKeepsTheServiceError() async {
        let service = client([.init(status: 429, body: "slow down", retryAfter: "60")], retryDelays: [])
        await #expect(throws: LLMServiceError.rateLimited) { try await complete(service) }
        #expect(MockURLProtocol.state.withLock { $0.requests.count } == 1)
    }

    @Test func mapsAuthenticationAndCreditErrors() async throws {
        await #expect(throws: LLMServiceError.invalidAPIKey) {
            try await complete(client([.init(status: 401, body: #"{"error":{"message":"bad key"}}"#)]))
        }
        await #expect(throws: LLMServiceError.insufficientCredits) {
            try await complete(client([.init(status: 402, body: #"{"error":{"message":"no credits"}}"#)]))
        }
    }

    @Test func reportsServerErrorMessages() async throws {
        await #expect(throws: LLMServiceError.requestFailed(status: 404, message: "no such model")) {
            try await complete(client([.init(status: 404, body: #"{"error":{"message":"no such model","code":404}}"#)]))
        }
    }

    @Test func stepsDownWhenTheServerRejectsJSONSchemas() async throws {
        let ok = #"{"choices":[{"message":{"content":"```json\n{\"lines\":[]}\n```"}}]}"#
        let client = client([
            .init(status: 400, body: #"{"error":{"message":"response_format json_schema not supported"}}"#),
            .init(status: 400, body: #"{"error":{"message":"json_object not supported"}}"#),
            .init(status: 200, body: ok),
            .init(status: 200, body: ok),
        ], baseURL: LLMProvider.ollama.baseURL!, apiKey: "")

        #expect(String(decoding: try await complete(client), as: UTF8.self) == #"{"lines":[]}"#)
        _ = try await complete(client)  // remembers the mode that worked

        let bodies = try requestBodies()
        #expect(bodies.count == 4)
        #expect((bodies[0]["response_format"] as? [String: Any])?["type"] as? String == "json_schema")
        #expect((bodies[1]["response_format"] as? [String: Any])?["type"] as? String == "json_object")
        #expect(bodies[2]["response_format"] == nil && bodies[3]["response_format"] == nil)
        // The schema moves into the prompt; no OpenRouter-only fields elsewhere.
        #expect((bodies[2]["messages"] as? [[String: Any]])?.contains { ($0["content"] as? String)?.contains("JSON schema") == true } == true)
        #expect(bodies.allSatisfy { $0["provider"] == nil })
        let request = try #require(MockURLProtocol.state.withLock { $0.requests.first })
        #expect(request.url?.absoluteString == "http://localhost:11434/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func listsModelsAndFiltersOpenRouterToStructuredOutput() async throws {
        let openRouter = client([.init(status: 200, body: #"{"data":[{"id":"a/x","name":"X","supported_parameters":["structured_outputs"]},{"id":"b/y","name":"Y","supported_parameters":[]}]}"#)])
        #expect(try await openRouter.models().map(\.id) == ["a/x"])

        let local = client([.init(status: 200, body: #"{"object":"list","data":[{"id":"qwen3:8b","object":"model"}]}"#)], baseURL: LLMProvider.ollama.baseURL!, apiKey: "")
        #expect(try await local.models() == [LLMModel(id: "qwen3:8b", name: "qwen3:8b")])
    }
}
