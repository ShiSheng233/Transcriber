import Foundation
import WhisperMLX

/// Model location and shared inference limits for the queue and editor.
public struct EngineSettings: Hashable, Sendable, Codable {
    public static let maximumConcurrentChunks = WhisperMLXBackend.slotCount
    public static let maximumConcurrentFiles = 2

    public var modelsDirectory: URL
    public let concurrentChunkCount: Int
    public let concurrentFileCount: Int
    public let retryCollapsedChunks: Bool

    public init(
        modelsDirectory: URL, concurrentChunkCount: Int,
        concurrentFileCount: Int = 1, retryCollapsedChunks: Bool = false
    ) {
        self.modelsDirectory = modelsDirectory
        // Additional tasks would only block waiting for a decoder slot.
        self.concurrentChunkCount = min(max(1, concurrentChunkCount), Self.maximumConcurrentChunks)
        self.concurrentFileCount = min(max(1, concurrentFileCount), Self.maximumConcurrentFiles, self.concurrentChunkCount)
        self.retryCollapsedChunks = retryCollapsedChunks
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            modelsDirectory: try values.decode(URL.self, forKey: .modelsDirectory),
            concurrentChunkCount: try values.decode(Int.self, forKey: .concurrentChunkCount),
            concurrentFileCount: try values.decodeIfPresent(Int.self, forKey: .concurrentFileCount) ?? 1,
            retryCollapsedChunks: try values.decodeIfPresent(Bool.self, forKey: .retryCollapsedChunks) ?? false
        )
    }
}
