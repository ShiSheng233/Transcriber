import Foundation
import LLMTranslation
import Testing
import TranscriberCore
@testable import JobQueue

struct QwenContextTests {
    @Test func onlyQwenReceivesSourceTermsEvenWithTheLanguageModelOff() throws {
        let configurations = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ModelConfigurations")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for id in ["qwen3-asr-1.7b-ja-anime-galgame", "whisper-ja-1.5b", "cohere-transcribe-2.0-bf16"] {
            let modelDirectory = directory.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: configurations.appendingPathComponent("\(id).json"), to: modelDirectory.appendingPathComponent("model.json")
            )
        }
        let catalog = ModelCatalog.scan(directory)
        let qwen = try #require(catalog.model(withID: "qwen3-asr-1.7b-ja-anime-galgame"))
        let whisper = try #require(catalog.model(withID: "whisper-ja-1.5b"))
        let cohere = try #require(catalog.model(withID: "cohere-transcribe-2.0-bf16"))
        var settings = LLMSettings.defaults
        settings.glossary = "  星野 = Hoshino\nmissing separator\nアクア = Aqua\nignored =  "
        var configuration = JobQueue.Configuration(
            engine: .init(modelsDirectory: directory, backend: .whisperCpp, concurrentChunkCount: 1),
            output: .init(formats: [.srt], directory: nil),
            llm: .init(settings: settings, apiKey: "")
        )
        #expect(configuration.recognitionOptions(for: qwen).qwenContext == "星野, アクア")
        #expect(configuration.recognitionOptions(for: whisper).qwenContext.isEmpty)
        #expect(configuration.recognitionOptions(for: cohere).qwenContext.isEmpty)

        configuration.llm?.settings.glossary = ""
        #expect(configuration.recognitionOptions(for: qwen).qwenContext.isEmpty)
    }
}
