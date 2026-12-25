import AudioFeatures
import SpeechDetection
import TranscriberCore
import WhisperDecoding

/// Transcribes one chunk the way the original does: faster-whisper's
/// `transcribe(chunk, vad_filter=True)` (inner VAD, speech joined, decoded,
/// times mapped back), then infer.py's collection into millisecond segments
/// shifted by the chunk start and kept inside the chunk.
struct ChunkTranscriber: Sendable {
    typealias PassResult = (segments: [TimedText], speechSpans: [SpeechSpan])
    typealias TranscribePass = @Sendable (
        _ chunk: AudioChunk, _ samples: [Float], _ vadSamples: [Float], _ dropsRepetitionLoops: Bool, _ vadSettings: VADSettings,
        _ decodesSpansSeparately: Bool
    ) throws -> PassResult

    private let transcribePass: TranscribePass
    private let vadSettings: VADSettings
    private let alignmentSentinel: ChunkQualitySentinel.Settings?

    init(
        transcribePass: @escaping TranscribePass, vadSettings: VADSettings,
        alignmentSentinel: ChunkQualitySentinel.Settings? = nil
    ) {
        self.transcribePass = transcribePass
        self.vadSettings = vadSettings
        self.alignmentSentinel = alignmentSentinel
    }

    init(
        voiceActivityDetector: VoiceActivityDetector, segmentGenerator: SegmentGenerator,
        spectrogram: LogMelSpectrogram, samplingSeed: UInt64,
        alignmentSentinel: ChunkQualitySentinel.Settings? = nil
    ) {
        self.init(transcribePass: { chunk, samples, vadSamples, dropsRepetitionLoops, settings, decodesSpansSeparately in
            let spans = try voiceActivityDetector.speechSpans(in: vadSamples, settings: settings)
            guard !spans.isEmpty else { return ([], []) }

            // Rejoining adjacent spans would undo cuts made at probability dips.
            let groups = decodesSpansSeparately ? Self.retrySpeechGroups(spans, sampleCount: samples.count) : [spans]
            let decodingSettings = segmentGenerator.decoder.windowDecoder.settings
            var generator = SeededRandomNumberGenerator(seed: samplingSeed &+ UInt64(chunk.index))
            var segments: [TimedText] = []
            for speech in groups {
                try Task.checkCancellation()
                let timeline = SpeechTimeline(spans: speech)
                let signal = SpeechTimeline.joinedSpeech(from: samples, spans: speech)
                let features = spectrogram.features(for: signal)
                var decoded = try segmentGenerator.segments(for: features, generator: &generator)
                if dropsRepetitionLoops {
                    decoded.removeAll { $0.isRepetitionLoop(decodingSettings) }
                }

                segments += decoded.compactMap { segment in
                    let start = timeline.originalTime(segment.start, isEnd: false)
                    let end = timeline.originalTime(segment.end, isEnd: true)
                    return Self.collected(
                        start: start, end: end, text: segment.text, in: chunk,
                        limitedTo: decodesSpansSeparately ? speech.first : nil
                    )
                        .map { line in
                            var line = line
                            line.confidence = segment.confidence(settings: decodingSettings)
                            return line
                        }
                }
            }
            let offset = chunk.startOffset
            let endBoundary = min(chunk.endBoundary, offset + AudioTime(samples: samples.count))
            let fileSpeech = spans.compactMap { span -> SpeechSpan? in
                let start = max(offset, offset + span.start)
                let end = min(endBoundary, offset + span.end)
                return start < end ? SpeechSpan(start: start, end: end) : nil
            }
            return (segments, fileSpeech)
        }, vadSettings: voiceActivityDetector.settings, alignmentSentinel: alignmentSentinel)
    }

    static func retrySpeechGroups(_ spans: [SpeechSpan], sampleCount: Int) -> [[SpeechSpan]] {
        let signalEnd = AudioTime(samples: sampleCount)
        return spans.compactMap { span in
            let duration = min(span.end, signalEnd) - max(span.start, .zero)
            return duration.samples >= LogMelSpectrogram.minimumWholeSignalSampleCount ? [span] : nil
        }
    }

    /// - Parameter dropsRepetitionLoops: leave out text still repetitive
    ///   after every temperature (`SubtitleFilterSettings`).
    func transcribe(
        _ chunk: AudioChunk, of samples: [Float], vadSamples: [Float]? = nil, dropsRepetitionLoops: Bool
    ) throws -> [TimedText] {
        let range = chunk.sampleRange(inAudioOfLength: samples.count)
        let chunkSamples = Array(samples[range])
        guard !chunkSamples.isEmpty else {
            return []
        }

        let chunkVADSamples = vadSamples.map { Array($0[range]) } ?? chunkSamples
        let original = try transcribePass(chunk, chunkSamples, chunkVADSamples, dropsRepetitionLoops, vadSettings, false)
        guard let alignmentSentinel, ChunkQualitySentinel.assess(
            segments: original.segments, speechSpans: original.speechSpans, settings: alignmentSentinel
        ).isCollapsed else {
            return original.segments
        }

        try Task.checkCancellation()
        let tighter = ChunkQualitySentinel.tighterVADSettings(from: vadSettings)
        let retry = try transcribePass(chunk, chunkSamples, chunkVADSamples, dropsRepetitionLoops, tighter, true)
        return ChunkQualitySentinel.chooseBetter(
            original: original.segments, originalSpeechSpans: original.speechSpans,
            retry: retry.segments, retrySpeechSpans: retry.speechSpans, settings: alignmentSentinel
        )
    }

    /// infer.py `_transcribe_smart_chunks`: `chunk_offset_ms + int(round(t * 1000))`,
    /// dropped when it starts at or after the chunk end, clipped to the chunk end.
    static func collected(
        start: Double, end: Double, text: String, in chunk: AudioChunk, limitedTo span: SpeechSpan?
    ) -> TimedText? {
        let offset = chunk.startOffset
        var segmentStart = offset + Self.milliseconds(start)
        var segmentEnd = min(offset + Self.milliseconds(end), chunk.endBoundary)
        if let span {
            segmentStart = max(segmentStart, offset + span.start)
            segmentEnd = min(segmentEnd, offset + span.end)
        }
        guard segmentEnd > segmentStart else {
            return nil
        }
        return TimedText(start: segmentStart, end: segmentEnd, text: text.pythonStripped)
    }

    private static func milliseconds(_ seconds: Double) -> AudioTime {
        AudioTime(milliseconds: Int((seconds * 1_000).rounded(.toNearestOrEven)))
    }
}
