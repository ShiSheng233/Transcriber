import Foundation

/// The `model.json` file format. Every setting is optional; missing ones take
/// the original ChickenRice pipeline's values (`ChickenRiceDefaults`).
struct ModelConfiguration: Decodable {
    struct Files: Decodable {
        var tokenizer: String?
        var whisperCpp: String?
        var mlx: String?
        var qwen3Asr: String?
        var cohereTranscribe2: String?
    }

    struct Decoding: Decodable {
        var temperatures: [Float]?
        var compressionRatioThreshold: Double?
        var logProbThreshold: Double?
        var noSpeechThreshold: Double?
        var bestOf: Int?
        var repetitionPenalty: Float?
        var suppressBlank: Bool?
        var maxInitialTimestamp: Double?
        var maxNewTokens: Int?
        var transcriptMode: RecognitionModel.CohereTranscribe2.TranscriptMode?
        /// false for models trained without timestamp tokens.
        var timestamps: Bool?
        var noRepeatNgramSize: Int?
    }

    struct VAD: Decodable {
        var model: String?
        var threshold: Double?
        var negThreshold: Double?
        var minSpeechDurationMs: Int?
        var maxSpeechDurationS: Double?
        var minSilenceDurationMs: Int?
        var speechPadMs: Int?
        var splitAtDip: Bool?
    }

    struct Chunking: Decodable {
        var enabled: Bool?
        var targetChunkDurationS: Double?
        var splitWindowFactor: Double?
    }

    struct Segmentation: Decodable {
        var mode: SegmentationSettings.Mode?
        var groupGapMs: Int?
        var groupMaxMs: Int?
        var leadingSilenceMs: Int?
    }

    struct Merge: Decodable {
        var enabled: Bool?
        var maxGapMs: Int?
        var maxDurationMs: Int?
    }

    struct Cleanup: Decodable {
        var dropEllipsisOnly: Bool?
        var collapseRepeats: Bool?
        var appendPeriod: Bool?
    }

    var id: String
    var name: String
    var summary: String?
    var source: String?
    var license: String?
    var language: String
    var task: TranscriptionTask?
    var llmMode: RecognitionModel.LLMMode
    var files: Files?
    var decoding: Decoding?
    var vad: VAD?
    var chunking: Chunking?
    var segmentation: Segmentation?
    var merge: Merge?
    var cleanup: Cleanup?

    func model(in directory: URL) throws -> RecognitionModel {
        let files = files ?? Files()
        let mlxAudioDirectory: URL?
        let ggmlName = files.whisperCpp ?? "ggml.bin"
        let mlxName = files.mlx ?? "mlx"
        let modelDecoding: RecognitionModel.Decoding
        switch (files.qwen3Asr, files.cohereTranscribe2) {
        case (let name?, nil):
            let qwen3ASR = directory.appendingPathComponent(name, isDirectory: true)
            mlxAudioDirectory = qwen3ASR
            modelDecoding = .qwen3ASR(.init(
                directory: qwen3ASR, languageCode: language, maximumGeneratedTokenCount: decoding?.maxNewTokens ?? 128
            ))
        case (nil, let name?):
            let cohere = directory.appendingPathComponent(name, isDirectory: true)
            mlxAudioDirectory = cohere
            modelDecoding = .cohereTranscribe2(.init(
                directory: cohere, languageCode: language, transcriptMode: decoding?.transcriptMode ?? .clean,
                maximumGeneratedTokenCount: decoding?.maxNewTokens ?? 1024
            ))
        case (nil, nil):
            mlxAudioDirectory = nil
            guard let task else {
                throw DecodingError.keyNotFound(CodingKeys.task, .init(codingPath: [], debugDescription: "A Whisper model requires a task token"))
            }
            modelDecoding = .whisper(whisperDecoding(task: task))
        case (.some, .some):
            throw DecodingError.dataCorrupted(.init(
                codingPath: [CodingKeys.files], debugDescription: "Specify only one of qwen3_asr and cohere_transcribe_2"
            ))
        }
        let vadDefaults = ChickenRiceDefaults.vad
        let chunkingDefaults = ChickenRiceDefaults.chunking
        let mergeDefaults = ChickenRiceDefaults.merge
        // A Cohere window can span 35 s without VAD. Keep its full interval if
        // alignment fails, unless the model explicitly requests a duration cap.
        let defaultDuration = files.cohereTranscribe2 != nil && merge?.enabled == false
            ? AudioTime.zero : mergeDefaults.maximumSegmentDuration
        let segmentationDefaults = SegmentationSettings.chunks
        let cleanupDefaults = TextCleanupSettings.none

        return RecognitionModel(
            id: id,
            displayName: name,
            summary: summary ?? "",
            source: source,
            license: license,
            llmMode: llmMode,
            directory: directory,
            files: .init(
                tokenizer: (mlxAudioDirectory ?? directory).appendingPathComponent(files.tokenizer ?? "tokenizer.json"),
                whisperCpp: mlxAudioDirectory != nil || ggmlName.isEmpty ? nil : directory.appendingPathComponent(ggmlName),
                mlx: mlxAudioDirectory != nil || mlxName.isEmpty ? nil : directory.appendingPathComponent(mlxName, isDirectory: true)
            ),
            decoding: modelDecoding,
            vadModelName: vad?.model ?? "whisper-vad-asmr",
            vad: VADSettings(
                threshold: vad?.threshold ?? vadDefaults.threshold,
                negativeThreshold: vad?.negThreshold ?? vadDefaults.negativeThreshold,
                minimumSpeechDuration: vad?.minSpeechDurationMs.map { AudioTime(milliseconds: $0) } ?? vadDefaults.minimumSpeechDuration,
                maximumSpeechDuration: vad?.maxSpeechDurationS.map { AudioTime(seconds: $0) } ?? vadDefaults.maximumSpeechDuration,
                minimumSilenceDuration: vad?.minSilenceDurationMs.map { AudioTime(milliseconds: $0) } ?? vadDefaults.minimumSilenceDuration,
                speechPadding: vad?.speechPadMs.map { AudioTime(milliseconds: $0) } ?? vadDefaults.speechPadding,
                splitsAtProbabilityDip: vad?.splitAtDip ?? vadDefaults.splitsAtProbabilityDip
            ),
            chunking: ChunkingSettings(
                isEnabled: chunking?.enabled ?? chunkingDefaults.isEnabled,
                targetChunkDurationSeconds: chunking?.targetChunkDurationS ?? chunkingDefaults.targetChunkDurationSeconds,
                splitWindowFactor: chunking?.splitWindowFactor ?? chunkingDefaults.splitWindowFactor
            ),
            segmentation: SegmentationSettings(
                mode: mlxAudioDirectory != nil ? .vadGroups : (segmentation?.mode ?? segmentationDefaults.mode),
                groupGap: segmentation?.groupGapMs.map { AudioTime(milliseconds: $0) } ?? segmentationDefaults.groupGap,
                groupMaximumDuration: segmentation?.groupMaxMs.map { AudioTime(milliseconds: $0) } ?? segmentationDefaults.groupMaximumDuration,
                leadingSilence: segmentation?.leadingSilenceMs.map { AudioTime(milliseconds: $0) } ?? segmentationDefaults.leadingSilence
            ),
            merge: MergeSettings(
                isEnabled: merge?.enabled ?? mergeDefaults.isEnabled,
                maximumGap: merge?.maxGapMs.map { AudioTime(milliseconds: $0) } ?? mergeDefaults.maximumGap,
                maximumSegmentDuration: merge?.maxDurationMs.map { AudioTime(milliseconds: $0) } ?? defaultDuration
            ),
            cleanup: TextCleanupSettings(
                dropsEllipsisOnlyLines: cleanup?.dropEllipsisOnly ?? cleanupDefaults.dropsEllipsisOnlyLines,
                collapsesRepeats: cleanup?.collapseRepeats ?? cleanupDefaults.collapsesRepeats,
                appendsPeriod: cleanup?.appendPeriod ?? cleanupDefaults.appendsPeriod
            )
        )
    }

    private func whisperDecoding(task: TranscriptionTask) -> DecodingSettings {
        let defaults = ChickenRiceDefaults.decoding(task: task)
        let decoding = decoding
        return DecodingSettings(
            task: task,
            languageCode: language,
            temperatures: decoding?.temperatures ?? defaults.temperatures,
            compressionRatioThreshold: decoding?.compressionRatioThreshold ?? defaults.compressionRatioThreshold,
            logProbabilityThreshold: decoding?.logProbThreshold ?? defaults.logProbabilityThreshold,
            noSpeechThreshold: decoding?.noSpeechThreshold ?? defaults.noSpeechThreshold,
            bestOf: decoding?.bestOf ?? defaults.bestOf,
            repetitionPenalty: decoding?.repetitionPenalty ?? defaults.repetitionPenalty,
            suppressesBlankStart: decoding?.suppressBlank ?? defaults.suppressesBlankStart,
            maximumInitialTimestampSeconds: decoding?.maxInitialTimestamp ?? defaults.maximumInitialTimestampSeconds,
            maximumGeneratedTokenCount: decoding?.maxNewTokens ?? defaults.maximumGeneratedTokenCount,
            usesTimestamps: decoding?.timestamps ?? defaults.usesTimestamps,
            noRepeatNgramSize: decoding?.noRepeatNgramSize ?? defaults.noRepeatNgramSize
        )
    }
}
