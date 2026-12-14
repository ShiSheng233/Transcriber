import Foundation
import Testing
@testable import SpeechDetection

/// Compares our log-mel + VAD with the original Python pipeline's probabilities
/// (fixture from Tools/parity/make_vad_fixture.py). Needs the ONNX model
/// from `make vad-model`, so it is skipped when Models/ is empty.
struct WhisperVADModelTests {
    private static let modelURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // SpeechDetectionTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // TranscriberKit
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("Models/vad/whisper-vad-asmr.onnx")

    private static let maximumProbabilityError: Float = 0.01

    @Test(.enabled(if: FileManager.default.fileExists(atPath: modelURL.path)))
    func matchesOnnxRuntimeProbabilities() throws {
        let model = try WhisperVADModel(contentsOf: Self.modelURL)

        let samples = try Self.loadFloats("speech-samples")
        let expected = try Self.loadFloats("speech-probabilities")
        let probabilities = try model.frameProbabilities(for: samples)

        #expect(probabilities.count == expected.count)
        let largestError = zip(probabilities, expected).map { abs($0 - $1) }.max() ?? .infinity
        #expect(largestError < Self.maximumProbabilityError, "largest error \(largestError)")
    }

    private static func loadFloats(_ name: String) throws -> [Float] {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "f32", subdirectory: "Fixtures"))
        return try Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}
