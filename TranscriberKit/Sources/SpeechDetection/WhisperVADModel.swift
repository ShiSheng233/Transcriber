import AudioFeatures
import Foundation
import OnnxRuntimeBindings

public enum WhisperVADModelError: LocalizedError, Equatable {
    case invalidSignature

    public var errorDescription: String? {
        switch self {
        case .invalidSignature: "The voice activity model is not the expected one; download it again."
        }
    }
}

/// TransWithAI's Whisper-VAD-EncDec-ASMR model running on ONNX Runtime's CPU provider.
///
/// Mirrors `WhisperVADOnnxWrapper.audio_forward` in the original: the audio is
/// cut into back-to-back 30 s windows without overlap, the last one zero-padded,
/// and each window yields 1500 sigmoid probabilities (one per 20 ms). Frames in
/// the padded tail are kept, as in the original.
public final class WhisperVADModel: @unchecked Sendable {
    // ORTSession supports concurrent runs. Each run owns its input and output buffers.
    private let inputName: String
    private let outputName: String
    private static let framesPerWindow = 1_500
    private static let melBandCount = 80

    private let environment: ORTEnv
    private let session: ORTSession
    private let spectrogram = LogMelSpectrogram(melBandCount: melBandCount, framing: .thirtySecondWindow)

    public init(contentsOf modelURL: URL) throws {
        environment = try ORTEnv(loggingLevel: .warning)
        let options = try ORTSessionOptions()
        // Inner VAD runs concurrently across chunks. Leave cores for decoding.
        try options.setIntraOpNumThreads(4)
        try options.addConfigEntry(withKey: "session.intra_op.allow_spinning", value: "0")
        session = try ORTSession(env: environment, modelPath: modelURL.path, sessionOptions: options)
        guard let input = try session.inputNames().first, let output = try session.outputNames().first else {
            throw WhisperVADModelError.invalidSignature
        }
        inputName = input
        outputName = output
    }

    public func frameProbabilities(for samples: [Float]) throws -> [Float] {
        let windowLength = LogMelSpectrogram.windowSampleCount
        let windowCount = (samples.count + windowLength - 1) / windowLength
        var probabilities: [Float] = []
        probabilities.reserveCapacity(windowCount * Self.framesPerWindow)
        for start in stride(from: 0, to: samples.count, by: windowLength) {
            try Task.checkCancellation()
            let window = samples[start..<min(start + windowLength, samples.count)]
            try autoreleasepool {
                try appendProbabilities(for: window, to: &probabilities)
            }
        }
        return probabilities
    }

    private func appendProbabilities(for window: ArraySlice<Float>, to probabilities: inout [Float]) throws {
        let features = spectrogram.features(for: window)
        let shape: [NSNumber] = [1, NSNumber(value: features.melBandCount), NSNumber(value: features.frameCount)]
        let data = features.values.withUnsafeBytes { NSMutableData(bytes: $0.baseAddress, length: $0.count) }
        let input = try ORTValue(tensorData: data, elementType: .float, shape: shape)
        let outputs = try session.run(withInputs: [inputName: input], outputNames: [outputName], runOptions: nil)
        guard let output = outputs[outputName], try output.tensorTypeAndShapeInfo().elementType == .float else {
            throw WhisperVADModelError.invalidSignature
        }
        // tensorData borrows the runtime's buffer. Read it while the ORTValue is alive.
        try withExtendedLifetime(output) {
            let logits = try output.tensorData()
            guard logits.length == Self.framesPerWindow * MemoryLayout<Float>.stride else {
                throw WhisperVADModelError.invalidSignature
            }
            let values = UnsafeRawBufferPointer(start: logits.bytes, count: logits.length).bindMemory(to: Float.self)
            for logit in values { probabilities.append(1 / (1 + exp(-logit))) }
        }
    }
}
