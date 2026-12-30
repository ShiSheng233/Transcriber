import AudioFeatures
import Foundation
import MediaDecoding
import SpeechDetection
import SubtitlePostProcessing
import Synchronization
import TranscriberCore
import WhisperDecoding

/// The original's default path (`smart_split_with_vad`) end to end: decode,
/// outer VAD, smart chunks, per-chunk transcription, post-processing.
public struct TranscriptionPipeline: Sendable {
    public struct Settings: Sendable {
        public var vad: VADSettings
        public var chunking: ChunkingSettings
        public var segmentation: SegmentationSettings
        public var merge: MergeSettings
        public var cleanup: TextCleanupSettings
        /// Chunks decoded at the same time. Chunks are independent (no
        /// previous-text prompt), so the result does not depend on this.
        public var concurrentChunkCount: Int
        /// Seeds temperature-fallback sampling (combined with the chunk index),
        /// so the same input always gives the same subtitles.
        public var samplingSeed: UInt64
        public var alignmentSentinel: ChunkQualitySentinel.Settings?

        public init(
            vad: VADSettings,
            chunking: ChunkingSettings,
            segmentation: SegmentationSettings = .chunks,
            merge: MergeSettings,
            cleanup: TextCleanupSettings = .none,
            concurrentChunkCount: Int,
            samplingSeed: UInt64,
            alignmentSentinel: ChunkQualitySentinel.Settings? = nil
        ) {
            self.vad = vad
            self.chunking = chunking
            self.segmentation = segmentation
            self.merge = merge
            self.cleanup = cleanup
            self.concurrentChunkCount = concurrentChunkCount
            self.samplingSeed = samplingSeed
            self.alignmentSentinel = alignmentSentinel
        }

        public static let chickenRice = Settings(
            vad: ChickenRiceDefaults.vad,
            chunking: ChickenRiceDefaults.chunking,
            merge: ChickenRiceDefaults.merge,
            // Measured on an M5 Max: 4 chunks in flight is fastest; 8 is no
            // faster and uses more memory.
            concurrentChunkCount: 4,
            samplingSeed: 0
        )

        /// Everything a model's configuration sets, with the app's concurrency.
        public init(model: RecognitionModel, concurrentChunkCount: Int) {
            self.init(
                vad: model.vad,
                chunking: model.chunking,
                segmentation: model.segmentation,
                merge: model.merge,
                cleanup: model.cleanup,
                concurrentChunkCount: concurrentChunkCount,
                samplingSeed: Settings.chickenRice.samplingSeed
            )
        }
    }

    /// Choices made per recognition, without reloading the model.
    public struct Options: Sendable {
        public var timestampHandling: MediaDecoder.TimestampHandling
        public var filter: SubtitleFilterSettings
        public var enhanceAudioForVAD: Bool
        /// Handed the whole file's decoded audio once, before transcription,
        /// e.g. to keep a waveform without decoding the file again.
        public var audioDecoded: (@Sendable (_ samples: [Float]) -> Void)?
        package var qwenContext = ""

        public init(
            timestampHandling: MediaDecoder.TimestampHandling = .followTimestamps,
            filter: SubtitleFilterSettings = .none,
            enhanceAudioForVAD: Bool = false,
            audioDecoded: (@Sendable (_ samples: [Float]) -> Void)? = nil
        ) {
            self.timestampHandling = timestampHandling
            self.filter = filter
            self.enhanceAudioForVAD = enhanceAudioForVAD
            self.audioDecoded = audioDecoded
        }
    }

    public enum Progress: Sendable {
        /// `timestampJumps`: holes and overlaps in the file's audio timeline.
        case decodedAudio(duration: AudioTime, timestampJumps: [AudioTimestampJump])
        case detectingSpeech
        case wordAlignmentFailed(chunk: AudioChunk)
        /// The outer VAD pass: its speech spans, each padded by `padding`.
        case detectedSpeech(spans: [SpeechSpan], padding: AudioTime)
        case plannedChunks(count: Int)
        case retriedChunk(chunk: AudioChunk, reasons: [ChunkQualitySentinel.CollapseReason],
                          outcome: ChunkQualitySentinel.RetryOutcome)
        case chunkRetrySummary(ChunkQualitySentinel.RetrySummary)
        /// `completed` chunks of `count` are done; `chunk` is the one that just
        /// finished, with its subtitles before merging and cleanup (a preview).
        case transcribedChunk(completed: Int, count: Int, chunk: AudioChunk, segments: [TimedText])
        /// Subtitles after merging.
        case postProcessed(segmentCount: Int)
    }

    enum Recognizer: Sendable {
        case chunks(ChunkTranscriber)
        case groups(GroupTranscriber)
    }

    typealias DetectSpeech = @Sendable ([Float]) throws -> [SpeechSpan]

    private let detectSpeech: DetectSpeech?
    private let recognizer: Recognizer
    private let settings: Settings
    private let chunkSlots: PipelineSlots

    public init(vadModel: WhisperVADModel, segmentGenerator: SegmentGenerator, settings: Settings = .chickenRice) {
        let detector = VoiceActivityDetector(model: vadModel, settings: settings.vad)
        let recognizer: Recognizer
        let spectrogram = LogMelSpectrogram(melBandCount: segmentGenerator.backend.melBandCount, framing: .wholeSignal)
        switch settings.segmentation.mode {
        case .chunks:
            recognizer = .chunks(ChunkTranscriber(
                voiceActivityDetector: detector,
                segmentGenerator: segmentGenerator,
                spectrogram: spectrogram,
                samplingSeed: settings.samplingSeed,
                alignmentSentinel: segmentGenerator.decoder.windowDecoder.settings.usesTimestamps ? settings.alignmentSentinel : nil
            ))
        case .vadGroups:
            recognizer = .groups(GroupTranscriber(
                segmentGenerator: segmentGenerator,
                spectrogram: spectrogram,
                settings: settings.segmentation,
                samplingSeed: settings.samplingSeed
            ))
        }
        self.init(detectSpeech: detector.speechSpans(in:), settings: settings, recognizer: recognizer)
    }

    init(detectSpeech: DetectSpeech?, settings: Settings, recognizer: Recognizer) {
        self.settings = settings
        self.chunkSlots = PipelineSlots(count: settings.concurrentChunkCount)
        self.detectSpeech = detectSpeech
        self.recognizer = recognizer
    }

    package init(
        vadModel: WhisperVADModel?,
        settings: Settings,
        recognizeGroup: @escaping @Sendable ([Float], Bool, String) async throws -> GroupTranscript?
    ) {
        let detector = vadModel.map { VoiceActivityDetector(model: $0, settings: settings.vad) }
        self.init(detectSpeech: detector?.speechSpans(in:), settings: settings, recognizeGroup: recognizeGroup)
    }

    init(
        detectSpeech: DetectSpeech?,
        settings: Settings,
        recognizeGroup: @escaping @Sendable ([Float], Bool, String) async throws -> GroupTranscript?
    ) {
        let groupTranscriber = GroupTranscriber(recognize: { signal, _, dropsRepetitionLoops, context in
            guard let transcript = try await recognizeGroup(signal, dropsRepetitionLoops, context), !transcript.text.isEmpty else {
                return nil
            }
            return transcript
        }, settings: settings.segmentation)
        self.init(detectSpeech: detectSpeech, settings: settings, recognizer: .groups(groupTranscriber))
    }

    public func transcribe(
        fileAt url: URL,
        options: Options = Options(),
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> [TimedText] {
        let decoder = MediaDecoder(timestampHandling: options.timestampHandling)
        let audio = try await MediaRead.run(for: url) { try decoder.decodeAudio(at: url, read: $0) }
        return try await transcribe(audio: audio, options: options, progress: progress)
    }

    /// Runs the same whole-file pipeline with audio decoded ahead of time.
    package func transcribe(
        audio: DecodedAudio,
        options: Options,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> [TimedText] {
        try Task.checkCancellation()
        progress(.decodedAudio(duration: audio.duration, timestampJumps: audio.timestampJumps))
        if let audioDecoded = options.audioDecoded {
            try await MediaRead.run { _ in audioDecoded(audio.samples) }
        }
        return try await transcribe(samples: audio.samples, options: options, progress: progress)
    }

    /// Audio decoded on each side of a range, so the VAD and the model hear
    /// the speech around its edges.
    private static let rangeContext = AudioTime(seconds: 1)

    /// Transcribes only `start..<end` of the file, to redo part of a job.
    /// The audio around it is decoded too; subtitles whose middle falls
    /// inside the range are kept, cut to it, in the file's time.
    public func transcribe(
        fileAt url: URL,
        from start: AudioTime,
        to end: AudioTime,
        options: Options = Options()
    ) async throws -> [TimedText] {
        let offset = max(start - Self.rangeContext, .zero)
        let sliceEnd = end + Self.rangeContext
        guard sliceEnd > offset else { return [] }
        let decoder = MediaDecoder(timestampHandling: options.timestampHandling)
        let slice = try await MediaRead.run(for: url, priority: .interactive) { try decoder.decodeAudio(at: url, in: offset..<sliceEnd, read: $0) }
        guard !slice.isEmpty else { return [] }
        let segments = try await transcribe(samples: slice, options: options)
        return segments.compactMap { segment in
            let segmentStart = segment.start + offset
            let segmentEnd = segment.end + offset
            let middle = AudioTime(samples: (segmentStart.samples + segmentEnd.samples) / 2)
            guard middle >= start, middle < end else {
                return nil
            }
            return TimedText(start: max(segmentStart, start), end: min(segmentEnd, end), text: segment.text, confidence: segment.confidence)
        }
    }

    public func transcribe(
        samples: [Float],
        filter: SubtitleFilterSettings = .none,
        enhanceAudioForVAD: Bool = false,
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> [TimedText] {
        try await transcribe(
            samples: samples, options: Options(filter: filter, enhanceAudioForVAD: enhanceAudioForVAD), progress: progress
        )
    }

    private func transcribe(
        samples: [Float],
        options: Options,
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> [TimedText] {
        let vadSamples: [Float]?
        var speech: [SpeechSpan] = []
        if let detectSpeech {
            progress(.detectingSpeech)
            if options.enhanceAudioForVAD {
                try Task.checkCancellation()
                vadSamples = SpeechAudioEnhancer.enhance(samples)
                try Task.checkCancellation()
            } else {
                vadSamples = nil
            }
            speech = try detectSpeech(vadSamples ?? samples)
            progress(.detectedSpeech(spans: speech, padding: settings.vad.speechPadding))
            // infer.py returns nothing when the outer VAD finds no speech at all.
            guard speech.contains(where: { $0.end > $0.start }) else { return [] }
        } else {
            vadSamples = nil
        }

        let filter = options.filter
        let segments: [TimedText]
        switch recognizer {
        case .chunks(let chunkTranscriber):
            segments = try await transcribeInChunks(
                chunkTranscriber, samples: samples, vadSamples: vadSamples, speech: speech,
                dropsRepetitionLoops: filter.dropsRepetitionLoops, progress: progress
            )
        case .groups(let groupTranscriber):
            let groups = detectSpeech == nil
                ? try CohereChunkPlanner.chunks(in: samples)
                : SpeechGrouper.groups(speech, duration: AudioTime(samples: samples.count), settings: settings.segmentation)
            progress(.plannedChunks(count: groups.count))
            segments = try await transcribeConcurrently(groups, progress: progress) { group in
                try await groupTranscriber.transcribe(
                    group, of: samples, dropsRepetitionLoops: filter.dropsRepetitionLoops, qwenContext: options.qwenContext, progress: progress
                )
            }
        }
        let cleaned = SubtitleTextCleanup.apply(
            SubtitlePostProcessor.process(segments, settings: settings.merge),
            settings: settings.cleanup
        )
        let subtitles = SubtitleFilter.apply(cleaned, settings: filter, audioDuration: AudioTime(samples: samples.count))
        progress(.postProcessed(segmentCount: subtitles.count))
        return subtitles
    }

    /// ChickenRice: up to 30 s chunks cut at silences, each transcribed with
    /// its own inner VAD and timestamps.
    private func transcribeInChunks(
        _ chunkTranscriber: ChunkTranscriber,
        samples: [Float],
        vadSamples: [Float]?,
        speech: [SpeechSpan],
        dropsRepetitionLoops: Bool,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> [TimedText] {
        let durationSeconds = Double(samples.count) / Double(AudioTime.sampleRate)

        var chunks = ChunkPlanner.contiguousChunks(
            speech: speech,
            totalDurationSeconds: durationSeconds,
            maximumDurationSeconds: min(settings.chunking.targetChunkDurationSeconds, ChickenRiceDefaults.chunking.targetChunkDurationSeconds),
            splitWindowFactor: settings.chunking.splitWindowFactor
        )
        if chunks.isEmpty {
            chunks = [AudioChunk(index: 0, startSeconds: 0, endSeconds: durationSeconds)]
        }
        progress(.plannedChunks(count: chunks.count))

        let summary = Mutex(ChunkQualitySentinel.RetrySummary())
        let segments = try await transcribeConcurrently(chunks, progress: progress) { chunk in
            try chunkTranscriber.transcribe(
                chunk, of: samples, vadSamples: vadSamples, dropsRepetitionLoops: dropsRepetitionLoops,
                outerSpeech: speech
            ) { reasons, outcome in
                summary.withLock { $0.record(outcome) }
                progress(.retriedChunk(chunk: chunk, reasons: reasons, outcome: outcome))
            }
        }
        if chunkTranscriber.retriesEnabled { progress(.chunkRetrySummary(summary.withLock { $0 })) }
        return segments
    }

    /// Keeps up to `concurrentChunkCount` chunks in flight and returns their
    /// segments in chunk order, as sequential processing would.
    private func transcribeConcurrently(
        _ chunks: [AudioChunk],
        progress: @escaping @Sendable (Progress) -> Void,
        transcribe: @escaping @Sendable (AudioChunk) async throws -> [TimedText]
    ) async throws -> [TimedText] {
        return try await withThrowingTaskGroup(of: (Int, [TimedText]).self) { group in
            var segmentsByChunk = [[TimedText]](repeating: [], count: chunks.count)
            var nextChunk = 0
            func startNextChunk() {
                let chunk = chunks[nextChunk]
                group.addTask {
                    (chunk.index, try await chunkSlots.run { try await transcribe(chunk) })
                }
                nextChunk += 1
            }

            while nextChunk < min(max(settings.concurrentChunkCount, 1), chunks.count) {
                startNextChunk()
            }
            var finishedCount = 0
            while let (index, segments) = try await group.next() {
                segmentsByChunk[index] = segments
                finishedCount += 1
                progress(.transcribedChunk(completed: finishedCount, count: chunks.count, chunk: chunks[index], segments: segments))
                if nextChunk < chunks.count {
                    startNextChunk()
                }
            }
            return segmentsByChunk.flatMap { $0 }
        }
    }
}
