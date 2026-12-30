import ArgumentParser
import Foundation
import JobQueue
import WhisperDecoding
import WhisperMLX

struct InspectModelCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "inspect-model",
        abstract: "Load an MLX Whisper model and print its architecture."
    )

    @Argument(help: "Whisper model folder, converted MLX directory or model.safetensors file.")
    var modelPath: String

    func run() throws {
        let path = try WhisperModelPath(modelPath)
        let configuration = try WhisperMLXConfiguration.load(from: path.directory)
        let multilingual: String
        if let url = path.tokenizer {
            let tokenizer = try TranscriptionEngine.whisperTokenizer(
                at: url, matching: configuration, languageCode: path.decoding?.languageCode
            )
            let tokens = tokenizer.specialTokens
            // Whisper's language tokens occupy the interval between SOT and the task tokens.
            multilingual = String(tokens.translate - tokens.startOfTranscript > 1)
        } else {
            multilingual = "unknown (no tokenizer)"
        }
        let loadStart = ContinuousClock.now
        let backend = try WhisperMLXBackend(modelDirectory: path.directory, configuration: configuration)
        let loadDuration = ContinuousClock.now - loadStart
        print("""
            type:           Whisper (MLX)
            mel bands:      \(backend.melBandCount)
            vocabulary:     \(backend.vocabularySize)
            encoder layers: \(backend.encoderLayerCount)
            decoder layers: \(backend.decoderLayerCount)
            multilingual:   \(multilingual)
            precision:      \(backend.weightPrecision)
            device:         \(WhisperMLXRuntime.device)
            load time:      \(loadDuration)
            """)
    }
}
