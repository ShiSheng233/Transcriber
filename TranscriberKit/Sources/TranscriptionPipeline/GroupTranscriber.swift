import AudioFeatures
import TranscriberCore
import WhisperDecoding

/// Maps model-local word times back to the file. Text-only models use the whole group.
struct GroupTranscriber: Sendable {
    typealias Recognize = @Sendable (_ signal: [Float], _ index: Int, _ dropsRepetitionLoops: Bool, _ qwenContext: String) async throws
        -> GroupTranscript?

    let recognize: Recognize
    let settings: SegmentationSettings

    init(recognize: @escaping Recognize, settings: SegmentationSettings) {
        self.recognize = recognize
        self.settings = settings
    }

    init(segmentGenerator: SegmentGenerator, spectrogram: LogMelSpectrogram, settings: SegmentationSettings, samplingSeed: UInt64) {
        self.init(recognize: { signal, index, dropsRepetitionLoops, _ in
            var generator = SeededRandomNumberGenerator(seed: samplingSeed &+ UInt64(index))
            guard let decoded = try segmentGenerator.text(for: spectrogram.features(for: signal), generator: &generator) else {
                return nil
            }
            let decoding = segmentGenerator.decoder.windowDecoder.settings
            if dropsRepetitionLoops, decoded.isRepetitionLoop(decoding) { return nil }
            return GroupTranscript(text: decoded.text, confidence: decoded.confidence(settings: decoding))
        }, settings: settings)
    }

    /// - Parameter dropsRepetitionLoops: leave out text still repetitive
    ///   after every temperature (`SubtitleFilterSettings`).
    func transcribe(
        _ group: AudioChunk, of samples: [Float], dropsRepetitionLoops: Bool, qwenContext: String = "",
        progress: @Sendable (TranscriptionPipeline.Progress) -> Void
    ) async throws -> [TimedText] {
        let range = group.sampleRange(inAudioOfLength: samples.count)
        let groupSamples = samples[range]
        guard !groupSamples.isEmpty else {
            return []
        }
        let leadingSilence = settings.leadingSilence
        let signal = leadingSilence == .zero && range == samples.indices
            ? samples : [Float](repeating: 0, count: leadingSilence.samples) + groupSamples
        guard let decoded = try await recognize(signal, group.index, dropsRepetitionLoops, qwenContext) else { return [] }
        let start = AudioTime(samples: range.lowerBound)
        let end = AudioTime(samples: range.upperBound)
        if let words = decoded.words {
            let offset = start - leadingSilence
            var cues = AlignedSubtitles.split(text: decoded.text, words: words, settings: settings)
            for index in cues.indices {
                cues[index].start = max(start, offset + cues[index].start)
                cues[index].end = min(end, offset + cues[index].end)
            }
            // Keep all of the text if a cue falls entirely in the added silence.
            if !cues.isEmpty, cues.allSatisfy({ $0.start < $0.end }) { return cues }
            progress(.wordAlignmentFailed(chunk: group))
        }
        return [TimedText(
            start: start,
            end: end,
            text: decoded.text,
            confidence: decoded.confidence
        )]
    }
}
