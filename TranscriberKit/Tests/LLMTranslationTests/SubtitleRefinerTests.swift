import Foundation
import Synchronization
import Testing
import TranscriberCore
@testable import LLMTranslation

/// A model stand-in that records requests and answers with a closure.
final class StubModel: StructuredChatCompleting {
    private let requests = Mutex<[[ChatMessage]]>([])
    private let answer: @Sendable (_ lines: [(id: Int, text: String)], _ attempt: Int) -> [(id: Int, text: String)]

    init(answer: @escaping @Sendable (_ lines: [(id: Int, text: String)], _ attempt: Int) -> [(id: Int, text: String)]) {
        self.answer = answer
    }

    var recordedRequests: [[ChatMessage]] {
        requests.withLock { $0 }
    }

    func completeJSON(model: String, messages: [ChatMessage], schemaName: String, schema: [String: any Sendable], temperature: Double, onDelta: (String?) -> Void) async throws -> Data {
        let attempt = requests.withLock { requests in
            requests.append(messages)
            return requests.count
        }
        let payload = try JSONSerialization.jsonObject(with: Data(messages[1].content.utf8)) as? [String: Any]
        let lines = (payload?["lines"] as? [[String: Any]] ?? []).compactMap { line -> (id: Int, text: String)? in
            guard let id = line["id"] as? Int, let text = line["text"] as? String else { return nil }
            return (id, text)
        }
        let reply = ["lines": answer(lines, attempt).map { ["id": $0.id, "text": $0.text] }]
        return try JSONSerialization.data(withJSONObject: reply)
    }
}

struct SubtitleRefinerTests {
    private static func segments(_ count: Int) -> [TimedText] {
        (0..<count).map { TimedText(start: AudioTime(seconds: Double($0)), end: AudioTime(seconds: Double($0) + 0.8), text: "line \($0)") }
    }

    private static func configuration(batchSize: Int, context: Int = 2) -> SubtitleRefiner.Configuration {
        var configuration = SubtitleRefiner.Configuration(model: "test/model")
        configuration.batchSize = batchSize
        configuration.contextLineCount = context
        return configuration
    }

    @Test func replacesTextAndKeepsTimes() async throws {
        let model = StubModel { lines, _ in lines.map { ($0.id, $0.text.uppercased()) } }
        let segments = Self.segments(5)
        let refined = try await SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 2))
            .refine(segments, job: .polishChinese).segments

        #expect(refined.map(\.text) == segments.map { $0.text.uppercased() })
        #expect(refined.map(\.start) == segments.map(\.start))
        #expect(refined.map(\.end) == segments.map(\.end))
        #expect(model.recordedRequests.count == 3)  // batches of 2, 2, 1
    }

    @Test func sendsOriginalContextOnBothSides() async throws {
        let model = StubModel { lines, _ in lines.map { ($0.id, "R\($0.id)") } }
        _ = try await SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 2, context: 2))
            .refine(Self.segments(6), job: .translate(targetLanguage: "English")).segments

        // Batches run in parallel, so they arrive in any order.
        let bodies = try model.recordedRequests.map { try JSONSerialization.jsonObject(with: Data($0[1].content.utf8)) as? [String: Any] }
        let secondBatch = bodies.first { (($0?["lines"] as? [[String: Any]])?.first?["id"] as? Int) == 2 } ?? nil
        #expect((secondBatch?["context_before"] as? [[String: Any]])?.map { $0["text"] as? String } == ["line 0", "line 1"])
        #expect((secondBatch?["context_after"] as? [[String: Any]])?.map { $0["text"] as? String } == ["line 4", "line 5"])
        #expect(model.recordedRequests[0][0].content.contains("into English"))
    }

    @Test func retriesOnceWhenIDsDoNotMatch() async throws {
        let model = StubModel { lines, attempt in
            attempt == 1 ? Array(lines.map { ($0.id, "partial") }.dropLast()) : lines.map { ($0.id, "complete") }
        }
        let refined = try await SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 10))
            .refine(Self.segments(3), job: .polishChinese).segments
        #expect(refined.map(\.text) == ["partial", "partial", "complete"])
        let retry = try #require(model.recordedRequests.last?.last?.content)
        let payload = try JSONSerialization.jsonObject(with: Data(retry.utf8)) as? [String: Any]
        #expect((payload?["lines"] as? [[String: Any]])?.compactMap { $0["id"] as? Int } == [2])
        #expect((payload?["context_before"] as? [[String: Any]])?.compactMap { $0["output"] as? String } == ["partial", "partial"])
        #expect(model.recordedRequests.count == 2)
    }

    @Test func repairsAMissingLineTwiceAndCachesAllThreeReplies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = StubModel { lines, attempt in
            switch attempt {
            case 1: lines.dropLast(2).map { ($0.id, "[0:00.0] 10:30 meeting") }
            case 2: [(0, "do not replace"), (18, "second reply")]
            default: lines.map { ($0.id, "third reply") }
            }
        }
        let refiner = SubtitleRefiner(
            client: model, configuration: .init(model: "test/model"), cache: LLMReplyCache(directory: directory)
        )
        let input = Self.segments(20)
        let first = try await refiner.refine(input, job: .polishChinese)
        #expect(first.segments.map(\.text) == Array(repeating: "10:30 meeting", count: 18) + ["second reply", "third reply"])
        let requestedIDs = try model.recordedRequests.map { messages in
            let payload = try JSONSerialization.jsonObject(with: Data(messages[1].content.utf8)) as? [String: Any]
            return (payload?["lines"] as? [[String: Any]])?.compactMap { $0["id"] as? Int }
        }
        #expect(requestedIDs == [Array(0..<20), [18, 19], [19]])
        let replay = try await refiner.refine(input, job: .polishChinese)
        #expect(replay.reusedBatchCount == 1)
        #expect(replay.answeredLines == first.answeredLines)
        #expect(model.recordedRequests.count == 3)
    }

    @Test func negativeFormatRetryLimitUsesOneAttempt() async throws {
        let model = StubModel { _, _ in [] }
        var configuration = Self.configuration(batchSize: 2)
        configuration.maxFormatRetries = -1
        let input = Self.segments(2)
        let result = try await SubtitleRefiner(client: model, configuration: configuration).refine(input, job: .polishChinese)
        #expect(result.answeredLines.isEmpty)
        #expect(result.segments == input)
        #expect(model.recordedRequests.count == 1)
    }

    @Test func decodesNumericStringIDsButStillRejectsInvalidLines() throws {
        let json = #"{"lines":[{"id":"5","text":"translated","source":"original","drop":false},{"id":6,"text":"integer"},{"id":"bad","text":"invalid ID"},{"id":"7","text":null}]}"#
        let reply = try JSONDecoder().decode(SubtitlePrompt.Reply.self, from: Data(json.utf8))
        #expect(reply.lines.map(\.id) == [5, 6])
        #expect(reply.lines.first?.text == "translated")
        #expect(reply.lines.first?.source == "original")
        #expect(reply.lines.first?.drop == false)
        #expect(reply.lines.last?.source == nil)
        #expect(reply.lines.last?.drop == nil)
    }

    @Test func keepsOriginalTextForLinesTheModelNeverReturns() async throws {
        // Always drops the last line and invents an id that was not asked for.
        let model = StubModel { lines, _ in Array(lines.map { ($0.id, "new") }.dropLast()) + [(999, "invented")] }
        let refined = try await SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 10))
            .refine(Self.segments(3), job: .polishChinese).segments
        #expect(refined.map(\.text) == ["new", "new", "line 2"])
    }

    @Test func blankRepliesKeepTheOriginal() async throws {
        let model = StubModel { lines, _ in lines.map { ($0.id, "  ") } }
        let refined = try await SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 10))
            .refine(Self.segments(2), job: .polishChinese).segments
        #expect(refined.map(\.text) == ["line 0", "line 1"])
    }

    @Test func retriesEchoedJapaneseAndKeepsOnlyTheTranslation() async throws {
        var segments = Self.segments(4)
        segments[0].text = "こんにちは"
        segments[1].text = "またね\n元気で"
        segments[2].text = "ありがとう"
        segments[3].text = "東京"
        let model = StubModel { lines, attempt in
            lines.map { line in
                let text = switch line.id {
                case 0: attempt == 1 ? line.text : line.text + #"\n你好"#
                case 1: "再见\n保重\r\n" + line.text
                case 2: "谢谢你，不用客气"
                default: line.text
                }
                return (line.id, text)
            }
        }
        let result = try await SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 10))
            .refine(segments, job: .translate(targetLanguage: "简体中文"))

        #expect(model.recordedRequests.count == 2)
        #expect(result.answeredLines == [0: "你好", 1: "再见\n保重", 2: "谢谢你，不用客气", 3: "東京"])
        #expect(result.segments.map(\.text) == ["你好", "再见\n保重", "谢谢你，不用客气", "東京"])
    }

    @Test func cancellationDuringTheFinalReplyDoesNotPublishOrCacheIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LLMReplyCache(directory: directory)
        let model = StubModel { lines, attempt in
            if attempt == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            return lines.map { ($0.id, "response \(attempt)") }
        }
        let refiner = SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 1), cache: cache)
        let progress = Mutex<[SubtitleRefiner.BatchProgress]>([])
        await #expect(throws: CancellationError.self) {
            try await refiner.refine(Self.segments(1), job: .polishChinese) { batch in progress.withLock { $0.append(batch) } }
        }
        #expect(progress.withLock { $0.isEmpty })
        let resumed = try await refiner.refine(Self.segments(1), job: .polishChinese)
        #expect(resumed.answeredLines == [0: "response 2"])
        #expect(resumed.reusedBatchCount == 0)
    }

    @Test func replayOfRepairedLinesCleansTextOnlyOnceAndSurvivesAnEditorRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = StubModel { lines, attempt in
            if attempt == 1 { return [(0, "[0:00.0] 10:30 meeting")] }
            return lines.map { ($0.id, "response \(attempt)") }
        }
        let refiner = SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 2), cache: LLMReplyCache(directory: directory))
        let input = Self.segments(2)
        let first = try await refiner.refine(input, job: .polishChinese)
        #expect(first.answeredLines == [0: "10:30 meeting", 1: "response 2"])
        let replay = try await refiner.refine(input, job: .polishChinese)
        #expect(replay.answeredLines == first.answeredLines && replay.reusedBatchCount == 1)
        let editor = try await refiner.refine(input, job: .polishChinese, reusesCachedReplies: false)
        #expect(editor.answeredLines[0] == "response 3")
        let resumed = try await refiner.refine(input, job: .polishChinese)
        #expect(resumed.answeredLines == first.answeredLines)
    }

    @Test func cleanupOnlyDeletesExpiredReplyFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent(String(repeating: "a", count: 64) + ".json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unrelated = directory.appendingPathComponent("notes.json")
        let reply = directory.appendingPathComponent(String(repeating: "b", count: 64) + ".json")
        for file in [unrelated, reply] { try Data("saved".utf8).write(to: file) }
        for file in [folder, unrelated, reply] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
        }
        _ = LLMReplyCache(directory: directory)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "saved")
        #expect(!FileManager.default.fileExists(atPath: reply.path))
    }

    @Test func invalidContextLengthsCannotCreateInvalidRanges() async throws {
        var configuration = Self.configuration(batchSize: 1, context: -1)
        configuration.earlierBatchSummaryCount = -1
        let model = StubModel { lines, _ in lines.map { ($0.id, "done") } }
        let result = try await SubtitleRefiner(client: model, configuration: configuration).refine(Self.segments(2), job: .polishChinese)
        #expect(result.answeredLines == [0: "done", 1: "done"])
    }

    @Test func glossaryReachesTheInstructions() async throws {
        let model = StubModel { lines, _ in lines }
        var settings = LLMSettings.defaults
        settings.glossary = "お兄ちゃん = 哥哥\nbroken line\n先輩=前辈"
        _ = try await SubtitleRefiner(client: model, configuration: Self.configuration(batchSize: 10))
            .refine(Self.segments(1), job: .polishChinese, glossary: settings.glossaryEntries).segments
        let system = model.recordedRequests[0][0].content
        #expect(system.contains("お兄ちゃん → 哥哥"))
        #expect(system.contains("先輩 → 前辈"))
        #expect(settings.glossaryEntries.count == 2)
    }

}

/// Fails the batches whose first id is listed, with `error`.
final class FailingModel: StructuredChatCompleting {
    let failingFirstIDs: Set<Int>
    let error: LLMServiceError

    init(failingFirstIDs: Set<Int>, error: LLMServiceError) {
        self.failingFirstIDs = failingFirstIDs
        self.error = error
    }

    func completeJSON(model: String, messages: [ChatMessage], schemaName: String, schema: [String: any Sendable], temperature: Double, onDelta: (String?) -> Void) async throws -> Data {
        let payload = try JSONSerialization.jsonObject(with: Data(messages[1].content.utf8)) as? [String: Any]
        let lines = payload?["lines"] as? [[String: Any]] ?? []
        if let first = lines.first?["id"] as? Int, failingFirstIDs.contains(first) {
            throw error
        }
        return try JSONSerialization.data(withJSONObject: ["lines": lines.map { ["id": $0["id"] ?? 0, "text": "ok"] }])
    }
}

struct SubtitleRefinerFailureTests {
    private static let segments = (0..<6).map { TimedText(start: AudioTime(seconds: Double($0)), end: AudioTime(seconds: Double($0) + 0.5), text: "line \($0)") }

    private func refiner(_ model: some StructuredChatCompleting) -> SubtitleRefiner {
        var configuration = SubtitleRefiner.Configuration(model: "test/model")
        configuration.batchSize = 2
        return SubtitleRefiner(client: model, configuration: configuration)
    }

    @Test func aFailedBatchKeepsItsLinesAndTheRestGoesOn() async throws {
        let result = try await refiner(FailingModel(failingFirstIDs: [2], error: .requestFailed(status: 504, message: "timeout")))
            .refine(Self.segments, job: .translateSubtitles(targetLanguage: "English"))
        #expect(result.segments.map(\.text) == ["ok", "ok", "line 2", "line 3", "ok", "ok"])
        #expect(result.failedBatchCount == 1 && result.batchCount == 3)
        #expect(result.firstFailure?.contains("504") == true)
    }

    @Test func aRejectedKeyEndsTheRun() async throws {
        await #expect(throws: LLMServiceError.invalidAPIKey) {
            try await refiner(FailingModel(failingFirstIDs: [2], error: .invalidAPIKey))
                .refine(Self.segments, job: .translateSubtitles(targetLanguage: "English"))
        }
    }

    @Test func everyBatchFailingFailsTheRun() async throws {
        await #expect(throws: LLMServiceError.requestFailed(status: 500, message: "down")) {
            try await refiner(FailingModel(failingFirstIDs: [0, 2, 4], error: .requestFailed(status: 500, message: "down")))
                .refine(Self.segments, job: .translateSubtitles(targetLanguage: "English"))
        }
    }
}
