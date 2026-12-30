import Synchronization
import Testing
import TranscriberCore
@testable import TranscriptionPipeline

struct ChunkQualitySentinelTests {
    private static let speechDuration = AudioTime(seconds: 20)
    private static let originalVAD = ChickenRiceDefaults.vad
    private static let chunk = AudioChunk(index: 1, startSeconds: 2, endSeconds: 22)
    private static let samples = [Float](repeating: 0, count: 22 * AudioTime.sampleRate)
    private static let speechSpans = [SpeechSpan(start: chunk.startOffset, end: chunk.endBoundary)]

    @Test func retrySkipsSpansTooShortForSpectrogramPadding() {
        let short = SpeechSpan(start: .zero, end: AudioTime(samples: 40))
        let exact = SpeechSpan(start: AudioTime(samples: 40), end: AudioTime(samples: 81))
        let clipped = SpeechSpan(start: AudioTime(samples: 81), end: AudioTime(samples: 320))
        #expect(ChunkTranscriber.retrySpeechGroups([short, exact, clipped], sampleCount: 121) == [[exact]])
    }

    @Test func retryCuesAreClippedToTheirOwnSpeechSpan() {
        let first = SpeechSpan(start: AudioTime(seconds: 1), end: AudioTime(seconds: 3))
        let later = SpeechSpan(start: AudioTime(seconds: 4), end: AudioTime(seconds: 5))
        #expect(ChunkTranscriber.collected(start: 0.95, end: 6, text: "先", in: Self.chunk, limitedTo: first)
            == cue(start: 3, end: 5, text: "先"))
        #expect(ChunkTranscriber.collected(start: 4, end: 5, text: "次", in: Self.chunk, limitedTo: later)
            == cue(start: 6, end: 7, text: "次"))
        #expect(ChunkTranscriber.collected(start: 4, end: 5, text: "外", in: Self.chunk, limitedTo: first) == nil)
    }

    @Test func missingTextIncludesEmptyAndWhitespaceOnlyOutput() {
        for segments in [[], [cue(end: 15, text: " \t　\n")]] {
            let assessment = assess(segments)
            #expect(assessment.collapseReasons == [.missingText])
            #expect(assessment.nonEmptyCharacterCount == 0)
        }
    }

    @Test func lowCoverageAloneFlagsBunchedTiming() {
        let assessment = assess([cue(end: 0.2, text: "はい")])
        #expect(assessment.collapseReasons == [.lowCoverage(ratio: 0.01)])
        #expect(assessment.charactersPerSecond == 10)
    }

    @Test func aLongSilentGapDoesNotHideCollapseOrInflateTheRetryScore() throws {
        let speech = [
            SpeechSpan(start: AudioTime(seconds: 2), end: AudioTime(seconds: 4)),
            SpeechSpan(start: AudioTime(seconds: 16), end: AudioTime(seconds: 22))
        ]
        let acrossSilence = [cue(start: 3.9, end: 16.1, text: "はい")]
        let partial = [cue(start: 2, end: 2.3, text: "はい")]
        let recovered = [cue(start: 16, end: 18, text: "はい")]
        let assessment = ChunkQualitySentinel.assess(segments: acrossSilence, speechSpans: speech)
        #expect(assessment.collapseReasons == [.lowCoverage(ratio: 0.025)])
        #expect(assessment.charactersPerSecond == 10)
        #expect(ChunkQualitySentinel.assess(segments: acrossSilence + acrossSilence, speechSpans: speech).coverageRatio == 0.025)
        #expect(ChunkQualitySentinel.chooseBetter(
            original: partial, originalSpeechSpans: speech, retry: acrossSilence, retrySpeechSpans: speech
        ) == partial)

        let transcriber = ChunkTranscriber(transcribePass: { _, _, _, _, _, isRetry, _ in
            (isRetry ? recovered : acrossSilence, speech)
        }, vadSettings: Self.originalVAD, alignmentSentinel: .default)
        #expect(try transcriber.transcribe(Self.chunk, of: Self.samples, dropsRepetitionLoops: false) == recovered)
    }

    @Test func highCharacterRateIgnoresWhitespace() {
        let assessment = assess([cue(end: 1, text: String(repeating: "あ ", count: 51))])
        #expect(assessment.collapseReasons == [.excessiveCharacterRate(charactersPerSecond: 51)])
        #expect(assessment.nonEmptyCharacterCount == 51)
        #expect(assessment.coverageRatio == 0.05)
    }

    @Test func shortReversedAndZeroLengthCuesAreDegenerateButBlankCuesAreNot() {
        let assessment = assess([
            cue(end: 2, text: "はじめ"), cue(start: 4, end: 3, text: "逆"),
            cue(start: 5, end: 5, text: "次"), cue(start: 6, end: 6.01, text: "短"),
            cue(start: 8, end: 8, text: " "), cue(start: 9, end: 9.02, text: "境")
        ])
        #expect(assessment.collapseReasons == [.degenerateTiming(count: 3)])
    }

    @Test func veryBriefSpeechIsExemptAndExactLimitsAreHealthy() {
        #expect(!ChunkQualitySentinel.assess(segments: [], speechDuration: AudioTime(seconds: 0.99)).isCollapsed)
        #expect(ChunkQualitySentinel.assess(segments: [], speechDuration: AudioTime(seconds: 1)).isCollapsed)
        #expect(!assess([cue(end: 1, text: String(repeating: "あ", count: 50))]).isCollapsed)
    }

    @Test func stepDownHalvesDurationsAndPreservesSpeechThresholds() {
        let original = VADSettings(
            threshold: 0.6, negativeThreshold: 0.3,
            minimumSpeechDuration: AudioTime(milliseconds: 120), maximumSpeechDuration: AudioTime(seconds: 24),
            minimumSilenceDuration: AudioTime(milliseconds: 400), speechPadding: AudioTime(milliseconds: 180)
        )
        let tighter = ChunkQualitySentinel.tighterVADSettings(from: original)
        #expect(tighter == VADSettings(
            threshold: 0.6, negativeThreshold: 0.3,
            minimumSpeechDuration: AudioTime(milliseconds: 120), maximumSpeechDuration: AudioTime(seconds: 12),
            minimumSilenceDuration: AudioTime(milliseconds: 200), speechPadding: AudioTime(milliseconds: 90),
            splitsAtProbabilityDip: true
        ))
    }

    @Test func stepDownAppliesDurationFloorsAndCapsAnUnlimitedPass() {
        var original = Self.originalVAD
        original.maximumSpeechDuration = nil
        #expect(ChunkQualitySentinel.tighterVADSettings(from: original).maximumSpeechDuration == AudioTime(seconds: 10))
        original.maximumSpeechDuration = AudioTime(seconds: 8)
        original.minimumSilenceDuration = AudioTime(milliseconds: 160)
        original.speechPadding = AudioTime(milliseconds: 60)
        let tighter = ChunkQualitySentinel.tighterVADSettings(from: original)
        #expect(tighter.minimumSilenceDuration == AudioTime(milliseconds: 100))
        #expect(tighter.speechPadding == AudioTime(milliseconds: 50))
        #expect(tighter.maximumSpeechDuration == AudioTime(seconds: 5))
    }

    @Test func choosesHealthyOutputAndDoesNotReplaceTheOriginalOnTies() {
        let collapsed = [cue(end: 0.2, text: "はい")]
        let healthy = [cue(end: 2, text: "はい")]
        let tied = [cue(end: 0.2, text: "いい")]
        #expect(choose(original: collapsed, retry: healthy) == healthy)
        #expect(choose(original: healthy, retry: collapsed) == healthy)
        #expect(choose(original: collapsed, retry: tied) == collapsed)
        #expect(choose(original: [], retry: healthy) == healthy)
        #expect(ChunkQualitySentinel.chooseBetter(
            original: collapsed, originalSpeechDuration: Self.speechDuration, retry: [], retrySpeechDuration: .zero
        ) == collapsed)
        #expect(ChunkQualitySentinel.chooseBetter(
            original: collapsed, originalSpeechDuration: Self.speechDuration,
            retry: [cue(end: 0.1, text: "はい")], retrySpeechDuration: AudioTime(seconds: 0.1)
        ) == collapsed)
    }

    @Test func ranksRemainingCollapseByReasonsThenCoverageOrCharacterRate() {
        let lowCoverage = [cue(end: 0.2, text: "はい")]
        let higherCoverage = [cue(end: 0.4, text: "はい")]
        let highRate = [cue(end: 1, text: String(repeating: "あ", count: 80))]
        let lowerRate = [cue(end: 1, text: String(repeating: "あ", count: 60))]
        let twoReasons = [cue(end: 0.2, text: String(repeating: "あ", count: 20))]
        #expect(choose(original: lowCoverage, retry: higherCoverage) == higherCoverage)
        #expect(choose(original: highRate, retry: lowerRate) == lowerRate)
        #expect(choose(original: lowCoverage, retry: twoReasons) == lowCoverage)
    }

    @Test func healthyChunkDoesNotRetryAndEmptyAudioDoesNotDecode() throws {
        let original = [cue(start: 2, end: 4, text: "はい")]
        let passCount = Mutex(0)
        let transcriber = ChunkTranscriber(transcribePass: { _, samples, vadSamples, _, _, _, _ in
            #expect(vadSamples == samples)
            passCount.withLock { $0 += 1 }
            return (original, Self.speechSpans)
        }, vadSettings: Self.originalVAD, alignmentSentinel: .default)

        #expect(try transcriber.transcribe(Self.chunk, of: Self.samples, dropsRepetitionLoops: false) == original)
        #expect(try transcriber.transcribe(Self.chunk, of: [], dropsRepetitionLoops: false).isEmpty)
        #expect(passCount.withLock { $0 } == 1)
    }

    @Test func collapsedChunkRetriesOnceWithTighterFramingEvenIfStillCollapsed() throws {
        let original = [cue(start: 2, end: 2.2, text: "はい")]
        let improved = [cue(start: 2, end: 2.4, text: "はい")]
        var vadSamples = Self.samples
        vadSamples[Self.chunk.startOffset.samples] = 0.5
        let expectedVAD = Array(vadSamples[Self.chunk.sampleRange(inAudioOfLength: vadSamples.count)])
        let expectedRaw = Array(Self.samples[Self.chunk.sampleRange(inAudioOfLength: Self.samples.count)])
        let settingsUsed = Mutex<[VADSettings]>([])
        let transcriber = ChunkTranscriber(transcribePass: { chunk, samples, detectorSamples, dropsLoops, settings, decodesSpansSeparately, _ in
            #expect(chunk == Self.chunk)
            #expect(samples.count == Self.speechDuration.samples)
            #expect(samples == expectedRaw)
            #expect(detectorSamples == expectedVAD)
            #expect(dropsLoops)
            settingsUsed.withLock { $0.append(settings) }
            return (decodesSpansSeparately ? improved : original, Self.speechSpans)
        }, vadSettings: Self.originalVAD, alignmentSentinel: .default)

        #expect(try transcriber.transcribe(Self.chunk, of: Self.samples, vadSamples: vadSamples, dropsRepetitionLoops: true) == improved)
        #expect(settingsUsed.withLock { $0 } == [Self.originalVAD, ChunkQualitySentinel.tighterVADSettings(from: Self.originalVAD)])
    }

    @Test func disabledSentinelLeavesCollapsedOutputAlone() throws {
        let passCount = Mutex(0)
        let transcriber = ChunkTranscriber(transcribePass: { _, _, _, _, _, _, _ in
            passCount.withLock { $0 += 1 }
            return ([], Self.speechSpans)
        }, vadSettings: Self.originalVAD)

        #expect(try transcriber.transcribe(Self.chunk, of: Self.samples, dropsRepetitionLoops: false).isEmpty)
        #expect(passCount.withLock { $0 } == 1)
        #expect(TranscriptionPipeline.Settings.chickenRice.alignmentSentinel == nil)
    }

    @Test func retryPropagatesCancellation() {
        let transcriber = ChunkTranscriber(transcribePass: { _, _, _, _, _, decodesSpansSeparately, _ in
            if decodesSpansSeparately { throw CancellationError() }
            return ([], Self.speechSpans)
        }, vadSettings: Self.originalVAD, alignmentSentinel: .default)

        #expect(throws: CancellationError.self) {
            try transcriber.transcribe(Self.chunk, of: Self.samples, dropsRepetitionLoops: false)
        }
    }

    private func cue(start: Double = 0, end: Double, text: String) -> TimedText {
        TimedText(start: AudioTime(seconds: start), end: AudioTime(seconds: end), text: text)
    }

    private func assess(_ cues: [TimedText]) -> ChunkQualitySentinel.Assessment {
        ChunkQualitySentinel.assess(segments: cues, speechDuration: Self.speechDuration)
    }

    private func choose(original: [TimedText], retry: [TimedText]) -> [TimedText] {
        ChunkQualitySentinel.chooseBetter(
            original: original, originalSpeechDuration: Self.speechDuration,
            retry: retry, retrySpeechDuration: Self.speechDuration
        )
    }
}
