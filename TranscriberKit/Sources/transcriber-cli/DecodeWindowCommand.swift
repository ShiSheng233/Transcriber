import ArgumentParser
import AudioFeatures
import Foundation
import TranscriberCore
import WhisperDecoding
import WhisperMLX

struct DecodeWindowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "decode-window",
        abstract: "Decode the first 30 s window of raw 16 kHz float32 samples, faster-whisper style."
    )

    @Option(help: "Whisper model folder, converted MLX directory or model.safetensors file.")
    var model: String

    @Option(help: "Override the tokenizer.json located beside the model.")
    var tokenizer: String?

    @Option(help: "Override the model's task (translate or transcribe).")
    var task: String?

    @Argument(help: "Raw little-endian float32 samples, 16 kHz mono.")
    var samplesPath: String

    func run() throws {
        let path = try WhisperModelPath(model)
        var settings = path.decoding ?? ChickenRiceDefaults.decoding(task: .translate)
        if let task {
            guard let selectedTask = TranscriptionTask(rawValue: task) else {
                throw ValidationError("task must be translate or transcribe")
            }
            settings.task = selectedTask
        }
        guard let tokenizerURL = tokenizer.map({ URL(fileURLWithPath: $0) }) ?? path.tokenizer else {
            throw ValidationError("Cannot find tokenizer.json. Specify --tokenizer explicitly.")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: samplesPath))
        let sampleSize = MemoryLayout<Float>.stride
        guard data.count.isMultiple(of: sampleSize), data.count >= LogMelSpectrogram.minimumWholeSignalSampleCount * sampleSize else {
            throw ValidationError("Expected at least \(LogMelSpectrogram.minimumWholeSignalSampleCount) complete float32 samples")
        }
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let whisperTokenizer = try WhisperTokenizer(contentsOf: tokenizerURL)
        let backend = try WhisperMLXBackend(modelDirectory: path.directory)
        guard whisperTokenizer.vocabularySize == backend.vocabularySize else {
            throw ValidationError("Tokenizer vocabulary (\(whisperTokenizer.vocabularySize)) does not match model (\(backend.vocabularySize))")
        }
        let features = LogMelSpectrogram(melBandCount: backend.melBandCount, framing: .wholeSignal).features(for: samples)

        let start = ContinuousClock.now
        let contentFrameCount = features.frameCount - 1
        let window = features.paddedWindow(startingAt: 0, frameCount: min(contentFrameCount, LogMelSpectrogram.windowFrameCount))
        let session = try backend.makeSession(window: window)
        let decoder = FallbackDecoder(windowDecoder: WindowDecoder(
            tokenizer: whisperTokenizer, settings: settings
        ))
        var generator = SystemRandomNumberGenerator()
        let result = try decoder.decode(session, generator: &generator)
        let duration = ContinuousClock.now - start

        let decoding = result.decoding
        print("T=\(decoding.temperature) avg=\(decoding.averageLogProbability) no_speech=\(decoding.noSpeechProbability) compression=\(result.compressionRatio) in \(duration)")
        print("tokens=\(decoding.tokens)")
        print("text=\(whisperTokenizer.decode(decoding.tokens))")
    }
}
