import ArgumentParser
import Foundation
import Testing
@testable import transcriber_cli

struct WhisperCommandsTests {
    private let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    @Test(arguments: [false, true])
    func overwritingRequiresAnExplicitFlag(_ enabled: Bool) throws {
        let flags = enabled ? ["--overwrite"] : []
        let media = try TranscriberCLI.parseAsRoot(["transcribe"] + flags + ["movie.mkv"])
        let subtitles = try TranscriberCLI.parseAsRoot(["translate", "--llm-model", "test"] + flags + ["movie.srt"])
        #expect((media as? TranscribeCommand)?.overwrite == enabled)
        #expect((subtitles as? TranslateCommand)?.overwrite == enabled)
    }

    @Test func transcriptionKeepsPipelineOptionsWithoutRequiringAnEngine() throws {
        let parsed = try TranscriberCLI.parseAsRoot([
            "transcribe", "--model", "whisper-ja-1.5b", "--models-directory", "local",
            "--concurrency", "2", "--retry-collapsed-chunks", "--enhance-vad", "--formats", "srt,ass", "movie.mkv",
        ])
        let command = try #require(parsed as? TranscribeCommand)
        #expect(command.model == "whisper-ja-1.5b")
        #expect(command.modelsDirectory == "local")
        #expect(command.concurrency == 2)
        #expect(command.retryCollapsedChunks)
        #expect(command.enhanceVAD)
        #expect(command.formats == "srt,ass")
        #expect(command.inputs == ["movie.mkv"])
    }

    @Test(arguments: [["--backend", "mlx"], ["--cpu"], ["--flash-attention"], ["--ggml-file", "weights.bin"]])
    func obsoleteEngineOptionsAreRejected(_ options: [String]) {
        #expect(throws: (any Error).self) {
            try TranscriberCLI.parseAsRoot(["transcribe"] + options + ["movie.mkv"])
        }
    }

    @Test func diagnosticsAcceptMLXPaths() throws {
        #expect(try TranscriberCLI.parseAsRoot(["runtime-info"]) is RuntimeInfoCommand)
        let inspection = try TranscriberCLI.parseAsRoot(["inspect-model", "local/weights"])
        #expect((inspection as? InspectModelCommand)?.modelPath == "local/weights")
        let decoding = try TranscriberCLI.parseAsRoot([
            "decode-window", "--model", "local/weights", "--tokenizer", "local/tokenizer.json",
            "--task", "transcribe", "audio.f32",
        ])
        let command = try #require(decoding as? DecodeWindowCommand)
        #expect(command.model == "local/weights")
        #expect(command.tokenizer == "local/tokenizer.json")
        #expect(command.task == "transcribe")
        #expect(command.samplesPath == "audio.f32")
    }

    @Test func diagnosticsResolveCatalogOrDirectWeightsAndRejectMissingFiles() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let weights = folder.appendingPathComponent("converted", isDirectory: true)
        let tensors = weights.appendingPathComponent("model.safetensors")
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: true)
        let configuration = #"{"id":"test","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate","decoding":{"log_prob_threshold":-1.1},"files":{"mlx":"converted","tokenizer":"custom.json"}}"#
        try Data(configuration.utf8).write(to: folder.appendingPathComponent("model.json"))
        try Data().write(to: weights.appendingPathComponent("config.json"))
        #expect(throws: ValidationError.self) { try WhisperModelPath(folder.path) }
        try Data().write(to: tensors)
        let catalogPath = try WhisperModelPath(folder.path)
        #expect(catalogPath.tokenizer?.lastPathComponent == "custom.json")
        for path in [folder, weights, tensors] {
            let resolved = try WhisperModelPath(path.path)
            #expect(resolved.directory.standardizedFileURL.path == weights.standardizedFileURL.path)
            #expect(resolved.tokenizer?.lastPathComponent == "custom.json")
            #expect(resolved.decoding?.task.rawValue == "transcribe")
            #expect(resolved.decoding?.logProbabilityThreshold == -1.1)
        }
        #expect(throws: ValidationError.self) { try WhisperModelPath(weights.appendingPathComponent("config.json").path) }
    }
}
