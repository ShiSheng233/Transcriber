import Foundation
import SpeechDetection
import TranscriberCore
import TranscriptionPipeline
import WhisperDecoding
import WhisperMLX

public enum TranscriptionEngineError: LocalizedError, Equatable {
    case missingModel(URL)
    case missingWhisperDirectory(model: String)
    case vocabularyMismatch(tokenizer: Int, model: Int)

    public var errorDescription: String? {
        switch self {
        case .missingModel(let url): "Model not found: \(url.path)"
        case .vocabularyMismatch(let tokenizer, let model):
            "Tokenizer vocabulary (\(tokenizer)) does not match the Whisper model (\(model))."
        case .missingWhisperDirectory(let model): "\(model) has no MLX model directory configured."
        }
    }
}

/// Builds pipelines on demand and keeps the most recent one loaded, since a
/// model takes seconds and gigabytes to load.
public actor TranscriptionEngine {
    private struct PipelineKey: Hashable {
        let settings: EngineSettings
        let model: RecognitionModel
    }

    private var loaded: (key: PipelineKey, pipeline: TranscriptionPipeline)?
    private var loadGeneration = 0
    private let makePipeline: @Sendable (RecognitionModel, EngineSettings) async throws -> TranscriptionPipeline

    public init() {
        makePipeline = Self.makePipeline
    }

    package init(makePipeline: @escaping @Sendable (RecognitionModel, EngineSettings) async throws -> TranscriptionPipeline) {
        self.makePipeline = makePipeline
    }

    /// Release weights before clearing MLX's reusable GPU buffers. Don't
    /// initialize MLX when an idle queue is closed without loading a model.
    public func unload() {
        loadGeneration += 1
        guard loaded != nil else { return }
        loaded = nil
        WhisperMLXMemory.releaseCachedBuffers()
    }

    /// Whether any model is loaded.
    public var isLoaded: Bool {
        loaded != nil
    }

    /// Whether `pipeline(for:settings:)` would return without loading.
    public func isLoaded(_ model: RecognitionModel, settings: EngineSettings) -> Bool {
        loaded?.key == PipelineKey(settings: settings, model: model)
    }

    public func pipeline(for model: RecognitionModel, settings: EngineSettings) async throws -> TranscriptionPipeline {
        let key = PipelineKey(settings: settings, model: model)
        if let loaded, loaded.key == key {
            return loaded.pipeline
        }
        unload()  // release the previous model before loading the next
        let generation = loadGeneration
        let pipeline = try await makePipeline(model, settings)
        if generation == loadGeneration {
            loaded = (key, pipeline)
        }
        return pipeline
    }

    private static func makePipeline(for model: RecognitionModel, settings: EngineSettings) async throws -> TranscriptionPipeline {
        let vadURL = settings.modelsDirectory.appendingPathComponent("vad/\(model.vadModelName).onnx")
        switch model.decoding {
        case .whisper(let decoding):
            return try makeWhisperPipeline(decoding: decoding, model: model, settings: settings, vadURL: existing(vadURL))
        case .qwen3ASR(let decoding):
            return try await makeGroupPipeline(model: model, vadURL: existing(vadURL), missingFile: decoding.firstMissingFile) {
                try await MLXGroupRecognizer.load(qwen: decoding)
            }
        case .cohereTranscribe2(let decoding):
            let detector = decoding.usesVAD ? try existing(vadURL) : nil
            return try await makeGroupPipeline(model: model, vadURL: detector, missingFile: decoding.firstMissingFile) {
                try await MLXGroupRecognizer.load(cohere: decoding)
            }
        }
    }

    /// The command-line tools and the queue must agree on token IDs before
    /// either loads model weights or allocates decoder slots.
    package static func whisperTokenizer(
        at url: URL, matching configuration: WhisperMLXConfiguration, languageCode: String? = nil
    ) throws -> WhisperTokenizer {
        let tokenizer = try WhisperTokenizer(contentsOf: url)
        guard tokenizer.vocabularySize == configuration.vocabularySize else {
            throw TranscriptionEngineError.vocabularyMismatch(
                tokenizer: tokenizer.vocabularySize, model: configuration.vocabularySize
            )
        }
        if let languageCode, tokenizer.specialTokens.language(languageCode) == nil {
            throw WindowDecoderError.unknownLanguage(languageCode)
        }
        return tokenizer
    }

    private static func makeWhisperPipeline(
        decoding: DecodingSettings, model: RecognitionModel, settings: EngineSettings, vadURL: URL
    ) throws -> TranscriptionPipeline {
        guard let directory = model.files.mlx else {
            throw TranscriptionEngineError.missingWhisperDirectory(model: model.displayName)
        }
        if let missing = model.files.firstMissingWhisperFile {
            throw TranscriptionEngineError.missingModel(missing)
        }
        try Task.checkCancellation()
        let configuration = try WhisperMLXConfiguration.load(from: directory)
        let tokenizer = try whisperTokenizer(
            at: model.files.tokenizer, matching: configuration, languageCode: decoding.languageCode
        )
        try Task.checkCancellation()
        let backend = try WhisperMLXBackend(modelDirectory: directory, configuration: configuration)
        try Task.checkCancellation()
        let decoder = FallbackDecoder(windowDecoder: WindowDecoder(
            tokenizer: tokenizer, settings: decoding
        ))
        var pipelineSettings = TranscriptionPipeline.Settings(model: model, concurrentChunkCount: settings.concurrentChunkCount)
        if settings.retryCollapsedChunks { pipelineSettings.alignmentSentinel = .default }
        return TranscriptionPipeline(
            vadModel: try WhisperVADModel(contentsOf: vadURL),
            segmentGenerator: SegmentGenerator(backend: backend, decoder: decoder),
            settings: pipelineSettings
        )
    }

    private static func makeGroupPipeline(
        model: RecognitionModel, vadURL: URL?, missingFile: URL?, load: () async throws -> MLXGroupRecognizer
    ) async throws -> TranscriptionPipeline {
        if let missingFile {
            throw TranscriptionEngineError.missingModel(missingFile)
        }
        let vadModel = try vadURL.map { try WhisperVADModel(contentsOf: $0) }
        try Task.checkCancellation()
        let recognizer = try await load()
        return TranscriptionPipeline(
            vadModel: vadModel,
            settings: .init(model: model, concurrentChunkCount: 1),
            recognizeGroup: { samples, dropsRepetitionLoops, context in
                try await recognizer.transcribe(samples, dropsRepetitionLoops: dropsRepetitionLoops, context: context)
            }
        )
    }

    private static func existing(_ url: URL) throws -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptionEngineError.missingModel(url)
        }
        return url
    }
}
