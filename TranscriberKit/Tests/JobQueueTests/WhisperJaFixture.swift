import Foundation
import TranscriberCore

/// Missing local model data skips only integration tests that need it.
enum WhisperJaFixture {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let models = root.appendingPathComponent("Models")
    static let sample = root.appendingPathComponent("ParityMedia/tts-long.wav")
    static let model = ModelCatalog.scan(models).model(withID: "whisper-ja-1.5b")

    static var isAvailable: Bool {
        guard let model, model.files.mlx != nil, model.files.firstMissingWhisperFile == nil else { return false }
        let vad = models.appendingPathComponent("vad/\(model.vadModelName).onnx")
        return [sample, vad].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }
}
