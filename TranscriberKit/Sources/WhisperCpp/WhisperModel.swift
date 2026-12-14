import Foundation
import whisper

/// Owns a whisper.cpp context: the model weights, shared by all decoder states.
///
/// The context is created without a decoding state. Each concurrent decode will
/// own its own `whisper_state`, so one copy of the weights serves several chunks
/// at once (see docs/ARCHITECTURE.md §5.1).
public final class WhisperModel: @unchecked Sendable {
    // @unchecked: after loading, whisper.cpp only reads the context; all
    // mutable decoding data lives in per-decode states.
    let context: OpaquePointer

    public let info: WhisperModelInfo

    public init(
        contentsOf modelURL: URL,
        usesGPU: Bool = true,
        usesFlashAttention: Bool = false
    ) throws(WhisperModelError) {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw .fileNotFound(modelURL)
        }
        WhisperRuntime.reduceLoggingToErrors()

        var parameters = whisper_context_default_params()
        parameters.use_gpu = usesGPU
        // Off by default: Metal flash attention accumulates in f16, which moved
        // ChickenRice's timestamp tokens enough to split segments differently
        // from the original (see docs/ARCHITECTURE.md §9).
        parameters.flash_attn = usesGPU && usesFlashAttention

        guard let loadedContext = whisper_init_from_file_with_params_no_state(modelURL.path, parameters) else {
            throw .loadFailed(modelURL)
        }
        self.context = loadedContext
        self.info = WhisperModelInfo(
            typeName: String(cString: whisper_model_type_readable(loadedContext)),
            melBandCount: Int(whisper_model_n_mels(loadedContext)),
            vocabularySize: Int(whisper_model_n_vocab(loadedContext)),
            encoderLayerCount: Int(whisper_model_n_audio_layer(loadedContext)),
            decoderLayerCount: Int(whisper_model_n_text_layer(loadedContext)),
            isMultilingual: whisper_is_multilingual(loadedContext) != 0
        )
    }

    deinit {
        whisper_free(context)
    }
}
