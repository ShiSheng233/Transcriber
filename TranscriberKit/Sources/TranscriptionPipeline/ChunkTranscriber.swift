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
        _ decodesSpansSeparately: Bool, _ knownSpans: [SpeechSpan]?
    ) throws -> PassResult

    private let transcribePass: TranscribePass
    private let vadSettings: VADSettings
    private let alignmentSentinel: ChunkQualitySentinel.Settings?
    var retriesEnabled: Bool { alignmentSentinel != nil }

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
        self.init(transcribePass: { chunk, samples, vadSamples, dropsRepetitionLoops, settings, decodesSpansSeparately, knownSpans in
            let spans = try knownSpans ?? voiceActivityDetector.speechSpans(in: vadSamples, settings: settings)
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
        _ chunk: AudioChunk, of samples: [Float], vadSamples: [Float]? = nil, dropsRepetitionLoops: Bool,
        outerSpeech: [SpeechSpan]? = nil,
        reportRetry: ([ChunkQualitySentinel.CollapseReason], ChunkQualitySentinel.RetryOutcome) -> Void = { _, _ in }
    ) throws -> [TimedText] {
        try Task.checkCancellation()
        let range = chunk.sampleRange(inAudioOfLength: samples.count)
        guard !range.isEmpty else { return [] }

        // For a whole-input chunk both VAD calls see exactly the same signal
        // and settings. A slice has its own mel normalization and padding.
        let whole = range == samples.indices
        let chunkSamples = whole ? samples : Array(samples[range])
        let chunkVADSamples = vadSamples.map { whole ? $0 : Array($0[range]) } ?? chunkSamples
        let original = try transcribePass(
            chunk, chunkSamples, chunkVADSamples, dropsRepetitionLoops, vadSettings, false, whole ? outerSpeech : nil
        )
        guard let alignmentSentinel else { return original.segments }
        // A slice can lose speech detected on the full signal. With no
        // inner spans, evaluating against zero seconds would suppress the
        // very retry that could recover a missing line. In that case only,
        // use the outer evidence clipped to the actual PCM boundaries.
        var evidence = original.speechSpans
        var recoverySpans: [SpeechSpan]?
        if !whole, evidence.isEmpty, original.segments.isEmpty, let outerSpeech {
            let start = AudioTime(samples: range.lowerBound)
            let end = AudioTime(samples: range.upperBound)
            evidence = outerSpeech.compactMap { span in
                let lower = max(span.start, start)
                let upper = min(span.end, end)
                return lower < upper ? SpeechSpan(start: lower, end: upper) : nil
            }
            recoverySpans = evidence.map { SpeechSpan(start: $0.start - start, end: $0.end - start) }
        }
        let assessment = ChunkQualitySentinel.assess(
            segments: original.segments, speechSpans: evidence, settings: alignmentSentinel
        )
        guard assessment.isCollapsed else { return original.segments }

        try Task.checkCancellation()
        let tighter = ChunkQualitySentinel.tighterVADSettings(from: vadSettings)
        let retry: PassResult
        do {
            // Retrying an empty detection with the same threshold can yield
            // silence again. Decode each known span separately in that case.
            retry = try transcribePass(chunk, chunkSamples, chunkVADSamples, dropsRepetitionLoops, tighter, true, recoverySpans)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            // An optional recovery pass must not discard the first pass.
            reportRetry(assessment.collapseReasons, .failed)
            return original.segments
        }
        try Task.checkCancellation()
        let chosen = ChunkQualitySentinel.chooseBetter(
            original: original.segments, originalSpeechSpans: evidence,
            retry: retry.segments, retrySpeechSpans: retry.speechSpans, settings: alignmentSentinel
        )
        reportRetry(assessment.collapseReasons, chosen == original.segments ? .keptOriginal : .replaced)
        return chosen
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
