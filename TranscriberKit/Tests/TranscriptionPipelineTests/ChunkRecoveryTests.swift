import Synchronization
import Testing
import TranscriberCore
@testable import TranscriptionPipeline

struct ChunkRecoveryTests {
    private let speech = [SpeechSpan(start: .zero, end: AudioTime(seconds: 2))]
    private let samples = [Float](repeating: 0.1, count: 2 * AudioTime.sampleRate)

    @Test(arguments: [false, true])
    func wholeSignalReusesOuterSpansOnlyForFirstPass(enhance: Bool) async throws {
        let original = speech
        let audio = samples
        let detected = Mutex<[Float]>([])
        let recovered = TimedText(start: .zero, end: AudioTime(seconds: 2), text: "おはよう")
        let transcriber = ChunkTranscriber(transcribePass: { _, pcm, detector, _, _, retry, known in
            #expect(pcm == audio)
            #expect(detector == detected.withLock { $0 })
            #expect(known == (retry ? nil : original))
            return (retry ? [recovered] : [], original)
        }, vadSettings: ChickenRiceDefaults.vad, alignmentSentinel: .default)
        let pipeline = TranscriptionPipeline(detectSpeech: { input in
            detected.withLock { $0 = input }
            return original
        }, settings: .chickenRice, recognizer: .chunks(transcriber))
        let events = Mutex<[String]>([])
        let result = try await pipeline.transcribe(samples: samples, enhanceAudioForVAD: enhance) { event in
            switch event {
            case .retriedChunk(let chunk, let reasons, let outcome):
                #expect(chunk.index == 0)
                #expect(reasons == [.missingText])
                #expect(outcome == .replaced)
                events.withLock { $0.append("retry") }
            case .transcribedChunk(let completed, let count, _, let cues):
                #expect(completed == 1 && count == 1 && cues == [recovered])
                events.withLock { $0.append("complete") }
            case .chunkRetrySummary(let summary):
                #expect(summary.attempted == 1 && summary.replaced == 1 && summary.failed == 0)
                events.withLock { $0.append("summary") }
            default: break
            }
        }
        #expect(result.map(\.text) == [recovered.text])
        #expect(events.withLock { $0 } == ["retry", "complete", "summary"])
    }

    @Test(arguments: [false, true])
    func keepUsableOriginalIfRetryFailsOrDoesNotImprove(fail: Bool) throws {
        struct RetryFailure: Error {}
        let first = [TimedText(start: .zero, end: AudioTime(milliseconds: 10), text: "はい")]
        let original = speech
        let transcriber = ChunkTranscriber(transcribePass: { _, _, _, _, _, retry, _ in
            if retry && fail { throw RetryFailure() }
            return (retry ? [] : first, original)
        }, vadSettings: ChickenRiceDefaults.vad, alignmentSentinel: .default)
        var outcomes: [ChunkQualitySentinel.RetryOutcome] = []
        let result = try transcriber.transcribe(
            .init(index: 0, startSeconds: 0, endSeconds: 2), of: samples, dropsRepetitionLoops: false
        ) { reasons, outcome in
            #expect(reasons.contains(.degenerateTiming(count: 1)))
            outcomes.append(outcome)
        }
        #expect(result == first)
        #expect(outcomes == [fail ? .failed : .keptOriginal])
    }

    @Test func partialChunksDoNotReuseTheWholeFilesVoiceDetection() throws {
        let chunk = AudioChunk(index: 1, startSeconds: 1, endSeconds: 2)
        let transcriber = ChunkTranscriber(transcribePass: { _, signal, _, _, _, _, known in
            #expect(signal.count == AudioTime.sampleRate)
            #expect(known == nil)
            return ([], [])
        }, vadSettings: ChickenRiceDefaults.vad)
        _ = try transcriber.transcribe(chunk, of: samples, dropsRepetitionLoops: false, outerSpeech: speech)
    }

    @Test func missingInnerSpeechUsesOnlyOuterEvidenceInsideTheSlice() throws {
        let chunk = AudioChunk(index: 1, startSeconds: 0.5, endSeconds: 1.5)
        let expected = TimedText(start: chunk.startOffset, end: chunk.endBoundary, text: "Recovered")
        let passes = Mutex(0)
        let transcriber = ChunkTranscriber(transcribePass: { _, _, _, _, _, retry, known in
            passes.withLock { $0 += 1 }
            if !retry {
                #expect(known == nil)
                return ([], [])
            }
            #expect(known == [SpeechSpan(start: .zero, end: AudioTime(seconds: 1))])
            return ([expected], [SpeechSpan(start: expected.start, end: expected.end)])
        }, vadSettings: ChickenRiceDefaults.vad, alignmentSentinel: .default)
        let recovered = try transcriber.transcribe(chunk, of: samples, dropsRepetitionLoops: false, outerSpeech: speech)
        #expect(recovered == [expected])
        #expect(passes.withLock { $0 } == 2)

        let adjacent = [
            SpeechSpan(start: .zero, end: chunk.startOffset),
            SpeechSpan(start: chunk.endBoundary, end: AudioTime(seconds: 2)),
        ]
        for outside in [[], adjacent, [SpeechSpan(start: .zero, end: AudioTime(seconds: 0.7))]] {
            #expect(try transcriber.transcribe(chunk, of: samples, dropsRepetitionLoops: false, outerSpeech: outside).isEmpty)
        }
        #expect(passes.withLock { $0 } == 5)
    }

    @Test func retryNeverWidensAnAlreadyTightCustomConfiguration() {
        var original = ChickenRiceDefaults.vad
        original.minimumSilenceDuration = AudioTime(milliseconds: 50)
        original.maximumSpeechDuration = AudioTime(seconds: 2)
        original.speechPadding = .zero
        let retry = ChunkQualitySentinel.tighterVADSettings(from: original)
        #expect(retry.minimumSilenceDuration == original.minimumSilenceDuration)
        #expect(retry.maximumSpeechDuration == original.maximumSpeechDuration)
        #expect(retry.speechPadding == original.speechPadding)
    }
}
