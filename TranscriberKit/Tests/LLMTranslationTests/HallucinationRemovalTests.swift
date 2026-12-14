import Foundation
import Synchronization
import Testing
import TranscriberCore
@testable import LLMTranslation

/// Marks lines containing "ご視聴" as not speech, optionally returns a
/// corrected original, and records what it was sent.
private final class DroppingModel: StructuredChatCompleting {
    private let returnsSources: Bool
    private let requests = Mutex<[(messages: [ChatMessage], schema: [String: any Sendable])]>([])

    init(returnsSources: Bool = false) {
        self.returnsSources = returnsSources
    }

    var recorded: [(messages: [ChatMessage], schema: [String: any Sendable])] {
        requests.withLock { $0 }
    }

    func completeJSON(model: String, messages: [ChatMessage], schemaName: String, schema: [String: any Sendable], temperature: Double, onDelta: (String?) -> Void) async throws -> Data {
        requests.withLock { $0.append((messages, schema)) }
        let payload = try JSONSerialization.jsonObject(with: Data(messages[1].content.utf8)) as? [String: Any]
        let lines = payload?["lines"] as? [[String: Any]] ?? []
        let reply = lines.map { line -> [String: Any] in
            let text = line["text"] as? String ?? ""
            var reply: [String: Any] = ["id": line["id"] ?? 0, "text": "fixed " + text, "drop": text.contains("ご視聴")]
            if returnsSources {
                reply["source"] = "source " + text
            }
            return reply
        }
        return try JSONSerialization.data(withJSONObject: ["lines": reply])
    }
}

struct HallucinationRemovalTests {
    private static let doubtful = RecognitionConfidence(averageLogProbability: -1.4, noSpeechProbability: 0.6, compressionRatio: 1.1, isDoubtful: true)

    private static let lines = [
        TimedText(start: .zero, end: AudioTime(seconds: 1), text: "おはよう"),
        TimedText(start: AudioTime(seconds: 2), end: AudioTime(seconds: 3), text: "ご視聴ありがとうございました", confidence: doubtful),
    ]

    @Test func reportsLinesMarkedAsNotSpeech() async throws {
        let model = DroppingModel()
        var configuration = SubtitleRefiner.Configuration(model: "test/model")
        configuration.marksHallucinations = true
        let result = try await SubtitleRefiner(client: model, configuration: configuration).refine(Self.lines, job: .polishChinese)

        #expect(result.droppedLines == [1])
        #expect(result.segments.map(\.text) == ["fixed おはよう", "ご視聴ありがとうございました"])  // a dropped line keeps its text
        let request = try #require(model.recorded.first)
        #expect(request.messages[0].content.contains("\"drop\""))
        #expect(request.messages[1].content.contains("\"doubtful\":true"))
        let items = ((request.schema["properties"] as? [String: any Sendable])?["lines"] as? [String: any Sendable])?["items"] as? [String: any Sendable]
        #expect((items?["required"] as? [String]) == ["id", "text", "drop"])
    }

    @Test func ignoresDropMarksUnlessAskedFor() async throws {
        let model = DroppingModel()
        let result = try await SubtitleRefiner(client: model, configuration: SubtitleRefiner.Configuration(model: "test/model"))
            .refine(Self.lines, job: .polishChinese)
        #expect(result.droppedLines.isEmpty)
        #expect(result.segments[1].text == "fixed ご視聴ありがとうございました")
        #expect(result.segments[1].confidence == Self.doubtful)  // the refiner keeps what it does not change
        #expect(!(model.recorded.first?.messages[0].content.contains("\"drop\"") ?? true))
    }

    @Test func translationReturnsCorrectedOriginalsWhenAsked() async throws {
        let model = DroppingModel(returnsSources: true)
        var configuration = SubtitleRefiner.Configuration(model: "test/model")
        configuration.correctsSources = true
        let result = try await SubtitleRefiner(client: model, configuration: configuration)
            .refine(Self.lines, job: .translate(targetLanguage: "简体中文"))

        #expect(result.correctedSources == [0: "source おはよう", 1: "source ご視聴ありがとうございました"])
        let request = try #require(model.recorded.first)
        #expect(request.messages[0].content.contains("\"source\""))
        let items = ((request.schema["properties"] as? [String: any Sendable])?["lines"] as? [String: any Sendable])?["items"] as? [String: any Sendable]
        #expect((items?["required"] as? [String]) == ["id", "text", "source"])
    }

    @Test func onlyTranslationsCorrectOriginals() async throws {
        let model = DroppingModel(returnsSources: true)
        var configuration = SubtitleRefiner.Configuration(model: "test/model")
        configuration.correctsSources = true
        let result = try await SubtitleRefiner(client: model, configuration: configuration).refine(Self.lines, job: .polishChinese)
        #expect(result.correctedSources.isEmpty)
        #expect(!(model.recorded.first?.messages[0].content.contains("\"source\"") ?? true))
    }
}
