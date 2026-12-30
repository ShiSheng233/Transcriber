import Foundation
import TranscriberCore

/// What the engine needs to run, chosen in the app's settings.
public struct EngineSettings: Hashable, Sendable, Codable {
    public enum Backend: String, CaseIterable, Hashable, Sendable, Codable {
        case whisperCpp
        case whisperCppCPU
        case mlx
    }

    /// One folder per model (each with a model.json) plus vad/, as
    /// `make whisper-models mlx-models vad-model` lays them out.
    public var modelsDirectory: URL
    public var backend: Backend
    public var concurrentChunkCount: Int
    public static let maximumConcurrentFiles = 2
    public let concurrentFileCount: Int

    public init(modelsDirectory: URL, backend: Backend, concurrentChunkCount: Int, concurrentFileCount: Int = 1) {
        self.modelsDirectory = modelsDirectory
        self.backend = backend
        self.concurrentChunkCount = concurrentChunkCount
        self.concurrentFileCount = min(max(1, concurrentFileCount), Self.maximumConcurrentFiles)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            modelsDirectory: try values.decode(URL.self, forKey: .modelsDirectory),
            backend: try values.decode(Backend.self, forKey: .backend),
            concurrentChunkCount: try values.decode(Int.self, forKey: .concurrentChunkCount),
            concurrentFileCount: try values.decodeIfPresent(Int.self, forKey: .concurrentFileCount) ?? 1
        )
    }
}

extension EngineSettings.Backend {
    public var displayName: String {
        switch self {
        case .whisperCpp: "whisper.cpp (Metal)"
        case .whisperCppCPU: "whisper.cpp (CPU)"
        case .mlx: "MLX"
        }
    }

    /// The weights this engine loads for `model`.
    public func weights(of model: RecognitionModel) -> URL? {
        switch model.decoding {
        case .qwen3ASR(let settings): settings.directory.appendingPathComponent("model.safetensors")
        case .cohereTranscribe2(let settings): settings.directory.appendingPathComponent("model.safetensors")
        case .whisper: self == .mlx ? model.files.mlx : model.files.whisperCpp
        }
    }
}
