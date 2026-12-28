import Foundation
import MLX
import MLXAudioSTT
import TranscriberCore
import TranscriptionPipeline

/// Serializes access to the MLX model, one audio window at a time.
actor MLXGroupRecognizer {
    private let generate: (MLXArray, Bool, String) throws -> GroupTranscript?

    private init(generate: sending @escaping (MLXArray, Bool, String) throws -> GroupTranscript?) {
        self.generate = generate
    }

    static func load(qwen settings: RecognitionModel.Qwen3ASR) async throws -> MLXGroupRecognizer {
        let model = try await Qwen3ASRModel.fromModelDirectory(settings.directory)
        return MLXGroupRecognizer { audio, dropsRepetitionLoops, context in
            let text = try QwenGroupDecoding.transcribe(dropsRepetitionLoops: dropsRepetitionLoops) { penalty in
                model.generate(
                    audio: audio, maxTokens: settings.maximumGeneratedTokenCount, context: context,
                    language: settings.languageCode, repetitionPenalty: penalty
                ).text
            }
            return text.map { GroupTranscript(text: $0) }
        }
    }

    static func load(cohere settings: RecognitionModel.CohereTranscribe2) async throws -> MLXGroupRecognizer {
        let model = try await CohereTranscribe2Model.fromModelDirectory(settings.directory)
        let parameters = STTGenerateParameters(
            maxTokens: settings.maximumGeneratedTokenCount, temperature: 0, language: settings.languageCode
        )
        let options = CohereTranscribe2Options(
            transcriptMode: settings.transcriptMode == .clean ? .clean : .verbatim,
            wordTimestamps: model.supportsWordTimestamps
        )
        return MLXGroupRecognizer { audio, _, _ in
            let output: STTOutput
            do {
                output = try model.generate(audio: audio, generationParameters: parameters, options: options)
            } catch STTError.invalidInput(let reason) where reason.contains("CTC") || reason.contains("word boundary") {
                // MLX Audio throws before returning the transcript when alignment is impossible.
                try Task.checkCancellation()
                var textOnly = options
                textOnly.wordTimestamps = false
                output = try model.generate(audio: audio, generationParameters: parameters, options: textOnly)
            }
            var words: [TimedText] = []
            for segment in output.segments ?? [] {
                // MLX includes the segment offset in every word time.
                for word in segment["words"] as? [[String: Any]] ?? [] {
                    guard let text = word["word"] as? String,
                          let start = word["start"] as? Double, let end = word["end"] as? Double else { continue }
                    words.append(TimedText(start: AudioTime(seconds: start), end: AudioTime(seconds: end), text: text))
                }
            }
            return GroupTranscript(text: output.text, words: words)
        }
    }

    func transcribe(_ samples: [Float], dropsRepetitionLoops: Bool, context: String) throws -> GroupTranscript? {
        try Task.checkCancellation()
        let transcript = try generate(MLXArray(samples), dropsRepetitionLoops, context)
        try Task.checkCancellation()
        return transcript
    }
}
