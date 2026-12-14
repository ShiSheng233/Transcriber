import Foundation
import MLX
import MLXAudioSTT
import TranscriberCore

/// Serializes access to the MLX model. The pipeline gives it one short VAD group at a time.
actor MLXGroupRecognizer {
    private let generate: (MLXArray) throws -> String

    private init(generate: sending @escaping (MLXArray) throws -> String) {
        self.generate = generate
    }

    static func load(qwen settings: RecognitionModel.Qwen3ASR) async throws -> MLXGroupRecognizer {
        let model = try await Qwen3ASRModel.fromModelDirectory(settings.directory)
        return MLXGroupRecognizer { audio in
            model.generate(audio: audio, maxTokens: settings.maximumGeneratedTokenCount, language: settings.languageCode).text
        }
    }

    static func load(cohere settings: RecognitionModel.CohereTranscribe2) async throws -> MLXGroupRecognizer {
        let model = try await CohereTranscribe2Model.fromModelDirectory(settings.directory)
        let parameters = STTGenerateParameters(
            maxTokens: settings.maximumGeneratedTokenCount, temperature: 0, language: settings.languageCode
        )
        // Each group already has a subtitle interval from VAD. Skip word alignment.
        let options = CohereTranscribe2Options(transcriptMode: settings.transcriptMode == .clean ? .clean : .verbatim)
        return MLXGroupRecognizer { audio in
            try model.generate(audio: audio, generationParameters: parameters, options: options).text
        }
    }

    func transcribe(_ samples: [Float]) throws -> String {
        try Task.checkCancellation()
        let text = try generate(MLXArray(samples))
        try Task.checkCancellation()
        return text
    }
}
