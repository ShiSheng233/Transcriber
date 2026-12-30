import Foundation
import MLX
import MLXFast
import MLXNN

/// Swift port of mlx-whisper's `whisper.py` (Apple, MIT). Property keys match
/// its weight names so models converted with mlx-whisper load as they are.

final class MultiHeadAttention: Module {
    @ModuleInfo var query: Linear
    @ModuleInfo var key: Linear
    @ModuleInfo var value: Linear
    @ModuleInfo var out: Linear
    let headCount: Int
    private let decoderScale: Float

    init(stateSize: Int, headCount: Int) {
        self.headCount = headCount
        decoderScale = pow(Float(stateSize / headCount), -0.25)
        _query.wrappedValue = Linear(stateSize, stateSize)
        _key.wrappedValue = Linear(stateSize, stateSize, bias: false)
        _value.wrappedValue = Linear(stateSize, stateSize)
        _out.wrappedValue = Linear(stateSize, stateSize)
    }

    /// Encoder attention may use the fused kernel. Using it for the decoder
    /// changed ChickenRice CER from 9.6% to 15.4%, so keep precise softmax there.
    func encode(_ input: MLXArray) -> MLXArray {
        let (batch, length, state) = (input.dim(0), input.dim(1), input.dim(2))
        let headSize = state / headCount
        func heads(_ projection: Linear) -> MLXArray {
            projection(input).reshaped(batch, length, headCount, headSize).transposed(0, 2, 1, 3)
        }
        let attended = MLXFast.scaledDotProductAttention(
            queries: heads(query), keys: heads(key), values: heads(value), scale: 1 / sqrt(Float(headSize)), mask: nil
        )
        return out(attended.transposed(0, 2, 1, 3).reshaped(batch, length, state))
    }

    /// Preserve mlx-whisper's separate Q and K scaling and rounding. Only
    /// scale K on insertion into the decoder cache, never on each reuse.
    func decoderKeys(_ input: MLXArray) -> MLXArray {
        key(input) * decoderScale
    }

    func decode(_ queries: MLXArray, scaledKeys: MLXArray, values: MLXArray, mask: MLXArray? = nil) -> MLXArray {
        let (batch, length, state) = (queries.dim(0), queries.dim(1), queries.dim(2))
        let headSize = state / headCount
        let q = queries.reshaped(batch, length, headCount, headSize).transposed(0, 2, 1, 3) * decoderScale
        let k = scaledKeys.reshaped(batch, scaledKeys.dim(1), headCount, headSize).transposed(0, 2, 3, 1)
        let v = values.reshaped(batch, values.dim(1), headCount, headSize).transposed(0, 2, 1, 3)
        var scores = matmul(q, k)
        if let mask { scores = scores + mask }
        let attended = matmul(softmax(scores, axis: -1, precise: true), v)
        return out(attended.transposed(0, 2, 1, 3).reshaped(batch, length, state))
    }
}

final class ResidualAttentionBlock: Module {
    @ModuleInfo(key: "attn") var attention: MultiHeadAttention
    @ModuleInfo(key: "attn_ln") var attentionNorm: LayerNorm
    @ModuleInfo(key: "cross_attn") var crossAttention: MultiHeadAttention?
    @ModuleInfo(key: "cross_attn_ln") var crossAttentionNorm: LayerNorm?
    @ModuleInfo var mlp1: Linear
    @ModuleInfo var mlp2: Linear
    @ModuleInfo(key: "mlp_ln") var mlpNorm: LayerNorm

    init(stateSize: Int, headCount: Int, hasCrossAttention: Bool) {
        _attention.wrappedValue = MultiHeadAttention(stateSize: stateSize, headCount: headCount)
        _attentionNorm.wrappedValue = LayerNorm(dimensions: stateSize)
        _crossAttention.wrappedValue = hasCrossAttention ? MultiHeadAttention(stateSize: stateSize, headCount: headCount) : nil
        _crossAttentionNorm.wrappedValue = hasCrossAttention ? LayerNorm(dimensions: stateSize) : nil
        _mlp1.wrappedValue = Linear(stateSize, stateSize * 4)
        _mlp2.wrappedValue = Linear(stateSize * 4, stateSize)
        _mlpNorm.wrappedValue = LayerNorm(dimensions: stateSize)
    }

    func feedForward(_ x: MLXArray) -> MLXArray {
        x + mlp2(gelu(mlp1(mlpNorm(x))))
    }
}

final class AudioEncoder: Module {
    @ModuleInfo var conv1: Conv1d
    @ModuleInfo var conv2: Conv1d
    @ModuleInfo var blocks: [ResidualAttentionBlock]
    @ModuleInfo(key: "ln_post") var finalNorm: LayerNorm
    // Computed, not loaded: MLX skips properties whose names start with an
    // underscore when matching weights, as in mlx-whisper's `_positional_embedding`.
    private let _positionalEmbedding: MLXArray

    init(configuration: WhisperMLXConfiguration, dtype: DType) {
        let state = configuration.audioStateSize
        _conv1.wrappedValue = Conv1d(inputChannels: configuration.melBandCount, outputChannels: state, kernelSize: 3, padding: 1)
        _conv2.wrappedValue = Conv1d(inputChannels: state, outputChannels: state, kernelSize: 3, stride: 2, padding: 1)
        _blocks.wrappedValue = (0..<configuration.audioLayerCount).map { _ in
            ResidualAttentionBlock(stateSize: state, headCount: configuration.audioHeadCount, hasCrossAttention: false)
        }
        _finalNorm.wrappedValue = LayerNorm(dimensions: state)
        _positionalEmbedding = Self.sinusoids(length: configuration.audioContextLength, channels: state).asType(dtype)
    }

    /// - Parameter mel: `[batch, frames, melBands]`.
    func callAsFunction(_ mel: MLXArray) -> MLXArray {
        var x = gelu(conv1(mel))
        x = gelu(conv2(x))
        x = x + _positionalEmbedding
        for block in blocks {
            let normalized = block.attentionNorm(x)
            let attention = block.attention
            x = x + attention.encode(normalized)
            x = block.feedForward(x)
        }
        return finalNorm(x)
    }

    /// Whisper's fixed sinusoidal positions (`sinusoids` in whisper.py).
    static func sinusoids(length: Int, channels: Int, maximumTimescale: Float = 10_000) -> MLXArray {
        let logIncrement = log(maximumTimescale) / Float(channels / 2 - 1)
        let inverseTimescales = exp(-logIncrement * MLXArray(0..<(channels / 2)).asType(.float32))
        let scaledTime = MLXArray(0..<length).asType(.float32).expandedDimensions(axis: 1) * inverseTimescales.expandedDimensions(axis: 0)
        return concatenated([sin(scaledTime), cos(scaledTime)], axis: 1)
    }
}

final class TextDecoder: Module {
    @ModuleInfo(key: "token_embedding") var tokenEmbedding: Embedding
    @ParameterInfo(key: "positional_embedding") var positionalEmbedding: MLXArray
    @ModuleInfo var blocks: [ResidualAttentionBlock]
    @ModuleInfo(key: "ln") var finalNorm: LayerNorm

    init(configuration: WhisperMLXConfiguration) {
        let state = configuration.textStateSize
        _tokenEmbedding.wrappedValue = Embedding(embeddingCount: configuration.vocabularySize, dimensions: state)
        _positionalEmbedding.wrappedValue = MLXArray.zeros([configuration.textContextLength, state])
        _blocks.wrappedValue = (0..<configuration.textLayerCount).map { _ in
            ResidualAttentionBlock(stateSize: state, headCount: configuration.textHeadCount, hasCrossAttention: true)
        }
        _finalNorm.wrappedValue = LayerNorm(dimensions: state)
    }
}

final class WhisperNetwork: Module {
    @ModuleInfo var encoder: AudioEncoder
    @ModuleInfo var decoder: TextDecoder

    init(configuration: WhisperMLXConfiguration, dtype: DType) {
        _encoder.wrappedValue = AudioEncoder(configuration: configuration, dtype: dtype)
        _decoder.wrappedValue = TextDecoder(configuration: configuration)
    }
}

