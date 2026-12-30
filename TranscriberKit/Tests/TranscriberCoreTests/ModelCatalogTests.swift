import Foundation
import Testing
@testable import TranscriberCore

struct ModelCatalogTests {
    private func makeModelsFolder(_ configurations: [String: String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for (name, json) in configurations {
            let modelFolder = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: modelFolder, withIntermediateDirectories: true)
            try Data(json.utf8).write(to: modelFolder.appendingPathComponent(ModelCatalog.configurationFileName))
        }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("vad"), withIntermediateDirectories: true)
        return folder
    }

    @Test func missingSettingsTakeTheChickenRiceDefaults() throws {
        let folder = try makeModelsFolder([
            "minimal": #"{"id": "minimal", "name": "Minimal", "language": "ja", "task": "transcribe", "llm_mode": "translate"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        let catalog = ModelCatalog.scan(folder)
        let model = try #require(catalog.model(withID: "minimal"))

        #expect(catalog.models.count == 1)  // vad/ has no model.json
        #expect(model.decoding == .whisper(ChickenRiceDefaults.decoding(task: .transcribe)))
        #expect(model.vad == ChickenRiceDefaults.vad)
        #expect(model.chunking == ChickenRiceDefaults.chunking)
        #expect(model.merge == ChickenRiceDefaults.merge)
        #expect(model.vadModelName == "whisper-vad-asmr")
        #expect(model.weightsURL?.lastPathComponent == "model.safetensors")
        #expect(model.files.firstMissingWhisperFile?.lastPathComponent == "config.json")
        #expect(model.files.mlx?.lastPathComponent == "mlx")
        #expect(model.files.tokenizer.deletingLastPathComponent().lastPathComponent == "minimal")
    }

    @Test func readsOverridesInSnakeCase() throws {
        let folder = try makeModelsFolder([
            "custom": """
            {
              "id": "custom", "name": "Custom", "language": "en", "task": "transcribe", "llm_mode": "polish",
              "files": { "mlx": "" },
              "decoding": { "temperatures": [0.0], "repetition_penalty": 1.1, "max_initial_timestamp": 0.5 },
              "vad": { "threshold": 0.4, "speech_pad_ms": 100 },
              "chunking": { "enabled": false },
              "merge": { "max_gap_ms": 300 }
            }
            """,
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        let model = try #require(ModelCatalog.scan(folder).model(withID: "custom"))

        guard case .whisper(let decoding) = model.decoding else {
            Issue.record("Expected Whisper decoding for custom")
            return
        }
        #expect(decoding.languageCode == "en")
        #expect(decoding.temperatures == [0.0])
        #expect(decoding.repetitionPenalty == 1.1)
        #expect(decoding.maximumInitialTimestampSeconds == 0.5)
        #expect(decoding.bestOf == ChickenRiceDefaults.decoding(task: .transcribe).bestOf)
        #expect(model.vad.threshold == 0.4)
        #expect(model.vad.speechPadding == AudioTime(milliseconds: 100))
        #expect(!model.chunking.isEnabled)
        #expect(model.merge.maximumGap == AudioTime(milliseconds: 300))
        #expect(model.files.mlx == nil)
        #expect(model.llmMode == .polish)
    }

    @Test func cohereTranscribesInTheRequestedLanguageAndModeWithoutWhisperFiles() throws {
        let folder = try makeModelsFolder([
            "custom": """
            {
              "id": "custom", "name": "Custom", "language": "fr", "llm_mode": "translate",
              "files": { "cohere_transcribe_2": "weights" },
              "decoding": { "transcript_mode": "verbatim", "max_new_tokens": 256 }
            }
            """,
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        let model = try #require(ModelCatalog.scan(folder).model(withID: "custom"))
        let settings = try #require(model.cohereTranscribe2)
        #expect(settings.languageCode == "fr")
        #expect(settings.transcriptMode == .verbatim)
        #expect(settings.maximumGeneratedTokenCount == 256)
        #expect(model.segmentation.mode == .vadGroups)
        #expect(model.files.mlx == nil)

        let weights = folder.appendingPathComponent("custom/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: false)
        for name in ["model.safetensors", "config.json", "tokenizer.json"] {
            try Data().write(to: weights.appendingPathComponent(name))
        }
        #expect(settings.firstMissingFile?.lastPathComponent == "tokenizer_config.json")
        try Data().write(to: weights.appendingPathComponent("tokenizer_config.json"))
        #expect(settings.firstMissingFile == nil)
    }

    @Test func rejectsAmbiguousRecognizersAndUnknownCohereTranscriptModes() throws {
        let folder = try makeModelsFolder([
            "ambiguous": """
            {
              "id": "ambiguous", "name": "Ambiguous", "language": "ja", "llm_mode": "translate",
              "files": { "qwen3_asr": "qwen", "cohere_transcribe_2": "cohere" }
            }
            """,
            "invalid": """
            {
              "id": "invalid", "name": "Invalid", "language": "auto", "llm_mode": "translate",
              "files": { "cohere_transcribe_2": "cohere" }, "decoding": { "transcript_mode": "unknown" }
            }
            """,
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        let catalog = ModelCatalog.scan(folder)
        #expect(catalog.models.isEmpty)
        #expect(catalog.problems.map { $0.configurationURL.deletingLastPathComponent().lastPathComponent } == ["ambiguous", "invalid"])
    }

    @Test func reportsUnreadableConfigurations() throws {
        let folder = try makeModelsFolder([
            "broken": #"{"id": "broken"}"#,
            "whisper-without-task": #"{"id": "whisper-without-task", "name": "Whisper without task", "language": "ja", "llm_mode": "translate"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        let catalog = ModelCatalog.scan(folder)

        #expect(catalog.models.isEmpty)
        #expect(catalog.problems.map { $0.configurationURL.deletingLastPathComponent().lastPathComponent } == ["broken", "whisper-without-task"])
    }

    @Test func distinguishesAnEmptyFolderFromMissingAndUnreadableFiles() throws {
        let folder = try makeModelsFolder([:])
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("README"))
        #expect(ModelCatalog.scan(folder).problems.isEmpty)

        let badFile = folder.appendingPathComponent("bad/model.json", isDirectory: true)
        try FileManager.default.createDirectory(at: badFile, withIntermediateDirectories: true)
        #expect(ModelCatalog.scan(folder).problems.map(\.configurationURL.standardizedFileURL.path) == [badFile.standardizedFileURL.path])
        try FileManager.default.removeItem(at: folder)
        #expect(ModelCatalog.scan(folder).problems.map(\.configurationURL) == [folder])
        let empty = ModelCatalog.scan(folder, missingDirectoryIsEmpty: true)
        #expect(empty.models.isEmpty)
        #expect(empty.problems.isEmpty)
    }

    @Test func duplicateIDsDoNotCreateUnselectableModels() throws {
        let configuration = #"{"id":"same","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate"}"#
        let folder = try makeModelsFolder(["a": configuration, "b": configuration])
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = ModelCatalog.scan(folder)
        #expect(catalog.models.map { $0.directory.lastPathComponent } == ["a"])
        #expect(catalog.problems.map { $0.configurationURL.deletingLastPathComponent().lastPathComponent } == ["b"])
    }

    @Test(arguments: [
        #""decoding":{"temperatures":[]}"#, #""decoding":{"best_of":0}"#,
        #""decoding":{"max_new_tokens":-1}"#, #""decoding":{"max_initial_timestamp":1e40}"#,
        #""chunking":{"target_chunk_duration_s":0}"#, #""chunking":{"split_window_factor":2}"#,
        #""vad":{"max_speech_duration_s":1e40}"#, #""merge":{"max_gap_ms":9223372036854775807}"#,
        #""segmentation":{"leading_silence_ms":-1}"#,
    ])
    func unsafeParametersAreReportedBeforeInference(field: String) throws {
        let required = #""id":"test","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate""#
        let folder = try makeModelsFolder(["bad": "{\(required),\(field)}", "good": "{\(required)}"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = ModelCatalog.scan(folder)
        #expect(catalog.models.map { $0.directory.lastPathComponent } == ["good"])
        #expect(catalog.problems.map { $0.configurationURL.deletingLastPathComponent().lastPathComponent } == ["bad"])
    }

    @Test func theRepositoryConfigurationsAreValid() throws {
        let configurations = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ModelConfigurations")
        let files = try FileManager.default.contentsOfDirectory(at: configurations, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        var installed: [String: String] = [:]
        for file in files {
            installed[file.deletingPathExtension().lastPathComponent] = try String(contentsOf: file, encoding: .utf8)
        }
        let folder = try makeModelsFolder(installed)
        defer { try? FileManager.default.removeItem(at: folder) }

        let catalog = ModelCatalog.scan(folder)

        #expect(catalog.problems.isEmpty)
        #expect(Set(catalog.models.map(\.id)) == Set(installed.keys))  // folder name == id
        let chickenRice = try #require(catalog.model(withID: "chickenrice-v0.2"))
        var overrides = ChickenRiceDefaults.decoding(task: .translate)
        #expect(overrides.logProbabilityThreshold == -1)
        overrides.logProbabilityThreshold = -1.1
        #expect(chickenRice.decoding == .whisper(overrides))
        #expect(chickenRice.llmMode == .polish)
        #expect(catalog.model(withID: "whisper-ja-1.5b")?.decoding == .whisper(ChickenRiceDefaults.decoding(task: .transcribe)))
        let qwen = try #require(catalog.model(withID: "qwen3-asr-1.7b-ja-anime-galgame"))
        let qwenDecoding = try #require(qwen.qwen3ASR)
        #expect(qwenDecoding.directory.lastPathComponent == "qwen3-asr")
        #expect(qwenDecoding.languageCode == "ja")
        #expect(qwenDecoding.maximumGeneratedTokenCount == 128)
        #expect(qwen.llmMode == .translate)
        #expect(qwen.files.mlx == nil)
        #expect(qwen.segmentation.mode == .vadGroups)
        let cohere = try #require(catalog.model(withID: "cohere-transcribe-2.0-bf16"))
        let cohereDecoding = try #require(cohere.cohereTranscribe2)
        #expect(cohereDecoding.directory.lastPathComponent == "cohere-transcribe-2")
        #expect(cohereDecoding.languageCode == "auto")
        #expect(cohereDecoding.transcriptMode == .clean)
        #expect(cohereDecoding.maximumGeneratedTokenCount == 1024)
        #expect(cohere.llmMode == .translate)
        #expect(cohere.segmentation.mode == .vadGroups)
        #expect(cohere.segmentation.groupMaximumDuration == AudioTime(seconds: 6))
        #expect(cohere.vad.maximumSpeechDuration == cohere.segmentation.groupMaximumDuration)
        #expect(!cohere.merge.isEnabled)
    }
}
