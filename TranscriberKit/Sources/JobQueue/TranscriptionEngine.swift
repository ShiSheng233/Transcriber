import Foundation
import SpeechDetection
import TranscriberCore
import TranscriptionPipeline
import WhisperCpp
import WhisperDecoding
import WhisperMLX

public enum TranscriptionEngineError: LocalizedError, Equatable {
    case missingModel(URL)
    /// The model's configuration names no files for the chosen engine.
    case unsupportedBackend(model: String, backend: EngineSettings.Backend)

    public var errorDescription: String? {
        switch self {
        case .missingModel(let url): "Model not found: \(url.path)"
        case .unsupportedBackend(let model, let backend): "\(model) has no \(backend.displayName) weights."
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

    /// Frees the loaded model. ggml's Metal device checks at process exit
    /// that every buffer was freed, so call this before quitting.
    public func unload() {
        loadGeneration += 1
        let usesMLX = loaded.map { entry in
            switch entry.key.model.decoding {
            case .whisper: entry.key.settings.backend == .mlx
            case .qwen3ASR, .cohereTranscribe2: true
            }
        } ?? false
        loaded = nil
        // Only after MLX ran: touching MLX otherwise would start it up.
        if usesMLX {
            WhisperMLXMemory.releaseCachedBuffers()
        }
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

    private static func makeWhisperPipeline(
        decoding: DecodingSettings, model: RecognitionModel, settings: EngineSettings, vadURL: URL
    ) throws -> TranscriptionPipeline {
        let backend: any WhisperBackend
        switch settings.backend {
        case .whisperCpp, .whisperCppCPU:
            guard let weights = model.files.whisperCpp else {
                throw TranscriptionEngineError.unsupportedBackend(model: model.displayName, backend: settings.backend)
            }
            backend = WhisperCppBackend(model: try WhisperModel(
                contentsOf: try existing(weights), usesGPU: settings.backend == .whisperCpp
            ))
        case .mlx:
            guard let weights = model.files.mlx else {
                throw TranscriptionEngineError.unsupportedBackend(model: model.displayName, backend: settings.backend)
            }
            backend = try WhisperMLXBackend(modelDirectory: try existing(weights))
        }

        let tokenizer = try WhisperTokenizer(contentsOf: try existing(model.files.tokenizer))
        let decoder = FallbackDecoder(windowDecoder: WindowDecoder(
            tokenizer: tokenizer, settings: decoding
        ))
        // Never block extra cooperative threads waiting for an MLX decoder slot.
        let chunks = settings.backend == .mlx
            ? min(settings.concurrentChunkCount, WhisperMLXBackend.slotCount) : settings.concurrentChunkCount
        let pipelineSettings = TranscriptionPipeline.Settings(model: model, concurrentChunkCount: chunks)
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
