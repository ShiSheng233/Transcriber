import Foundation

/// A speech model the app can run, as described by its `model.json`.
///
/// The configuration selects the recognizer, decoding and segmentation settings,
/// and the language-model step for the transcript.
public struct RecognitionModel: Hashable, Sendable, Identifiable {
    public enum LLMMode: String, Hashable, Sendable, Codable {
        /// Improve the model's own output language (e.g. ChickenRice's Chinese).
        case polish
        /// Translate the output into the user's target language.
        case translate
    }

    public struct Files: Hashable, Sendable {
        public let tokenizer: URL
        /// ggml weights for whisper.cpp, if converted.
        public let whisperCpp: URL?
        /// mlx-whisper model directory, if converted.
        public let mlx: URL?
    }

    public enum Decoding: Hashable, Sendable {
        case whisper(DecodingSettings)
        case qwen3ASR(Qwen3ASR)
        case cohereTranscribe2(CohereTranscribe2)
    }

    public struct Qwen3ASR: Hashable, Sendable {
        public let directory: URL
        /// Language of the transcript requested in the Qwen prompt.
        public let languageCode: String
        public let maximumGeneratedTokenCount: Int

        public var firstMissingFile: URL? {
            RecognitionModel.firstMissingMLXAudioFile(in: directory)
        }
    }

    public struct CohereTranscribe2: Hashable, Sendable {
        public enum TranscriptMode: String, Hashable, Sendable, Decodable {
            case clean
            case verbatim
        }

        public let directory: URL
        /// Spoken language, or "auto" for detection within each audio window.
        public internal(set) var languageCode: String
        public let transcriptMode: TranscriptMode
        public let maximumGeneratedTokenCount: Int
        public internal(set) var usesVAD = false

        public var firstMissingFile: URL? {
            RecognitionModel.firstMissingMLXAudioFile(in: directory)
        }
    }

    private static func firstMissingMLXAudioFile(in directory: URL) -> URL? {
        for name in ["model.safetensors", "config.json", "tokenizer.json", "tokenizer_config.json"] {
            let file = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    public let id: String
    public let displayName: String
    /// One line for menus and settings.
    public let summary: String
    public let source: String?
    public let license: String?
    public let llmMode: LLMMode
    public let directory: URL
    public let files: Files
    public internal(set) var decoding: Decoding

    public var qwen3ASR: Qwen3ASR? {
        guard case .qwen3ASR(let settings) = decoding else { return nil }
        return settings
    }

    public var cohereTranscribe2: CohereTranscribe2? {
        guard case .cohereTranscribe2(let settings) = decoding else { return nil }
        return settings
    }

    /// Overrides the spoken language on this copy of a Cohere model.
    public mutating func setCohereLanguageCode(_ code: String) {
        guard case .cohereTranscribe2(var settings) = decoding else { return }
        settings.languageCode = code
        decoding = .cohereTranscribe2(settings)
    }

    public mutating func setCohereVADEnabled(_ enabled: Bool) {
        guard case .cohereTranscribe2(var settings) = decoding else { return }
        settings.usesVAD = enabled
        decoding = .cohereTranscribe2(settings)
    }

    /// The VAD model's name: `vad/<name>.onnx` in the models folder.
    public let vadModelName: String
    public let vad: VADSettings
    public let chunking: ChunkingSettings
    public let segmentation: SegmentationSettings
    public let merge: MergeSettings
    public let cleanup: TextCleanupSettings
}
