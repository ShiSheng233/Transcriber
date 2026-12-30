import AudioFeatures
import Foundation

/// mlx-whisper's `ModelDimensions`, read from the model directory's config.json.
package struct WhisperMLXConfiguration: Decodable, Sendable {
    let melBandCount: Int
    let audioContextLength: Int
    let audioStateSize: Int
    let audioHeadCount: Int
    let audioLayerCount: Int
    package let vocabularySize: Int
    let textContextLength: Int
    let textStateSize: Int
    let textHeadCount: Int
    let textLayerCount: Int

    enum CodingKeys: String, CodingKey {
        case melBandCount = "n_mels"
        case audioContextLength = "n_audio_ctx"
        case audioStateSize = "n_audio_state"
        case audioHeadCount = "n_audio_head"
        case audioLayerCount = "n_audio_layer"
        case vocabularySize = "n_vocab"
        case textContextLength = "n_text_ctx"
        case textStateSize = "n_text_state"
        case textHeadCount = "n_text_head"
        case textLayerCount = "n_text_layer"
    }

    package static func load(from directory: URL) throws -> WhisperMLXConfiguration {
        let url = directory.appendingPathComponent("config.json")
        let dimensions = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        // Both attention reshapes need integral head sizes. Cross attention
        // consumes encoder states, and the stride-2 convolution halves the window.
        // MLX's shape and position indices are signed 32-bit integers.
        let sizes = [dimensions.audioStateSize, dimensions.audioLayerCount, dimensions.textLayerCount,
                     dimensions.textContextLength, dimensions.vocabularySize, dimensions.melBandCount]
        guard sizes.allSatisfy({ $0 > 0 && $0 <= Int32.max }),
              dimensions.audioHeadCount > 0, dimensions.textHeadCount > 0,
              dimensions.audioStateSize > 2, dimensions.audioStateSize.isMultiple(of: 2),
              dimensions.audioStateSize.isMultiple(of: dimensions.audioHeadCount),
              dimensions.textStateSize == dimensions.audioStateSize,
              dimensions.textStateSize.isMultiple(of: dimensions.textHeadCount),
              dimensions.audioContextLength == LogMelSpectrogram.windowFrameCount / 2 else {
            throw WhisperMLXError.invalidDimensions(url)
        }
        return dimensions
    }
}
