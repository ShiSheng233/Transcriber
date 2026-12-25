import Synchronization
import Testing
import TranscriberCore
@testable import TranscriptionPipeline

struct GroupTranscriberTests {
    @Test func alignedWordsExcludeLeadingSilenceAndStayInsideTheGroup() async throws {
        let words = [
            TimedText(start: AudioTime(milliseconds: 100), end: AudioTime(milliseconds: 500), text: "はい"),
            TimedText(start: AudioTime(milliseconds: 900), end: AudioTime(milliseconds: 1210), text: "次"),
        ]
        let transcriber = GroupTranscriber(recognize: { _, _, _, _ in
            GroupTranscript(text: "はい。次！", words: words)
        }, settings: .chunks) // 200 ms of leading silence
        let cues = try await transcriber.transcribe(
            AudioChunk(index: 1, startSeconds: 2, endSeconds: 3), of: [Float](repeating: 0, count: 3 * AudioTime.sampleRate),
            dropsRepetitionLoops: false, progress: { _ in }
        )
        #expect(cues == [
            TimedText(start: AudioTime(seconds: 2), end: AudioTime(seconds: 2.3), text: "はい。"),
            TimedText(start: AudioTime(seconds: 2.7), end: AudioTime(seconds: 3), text: "次！"),
        ])
    }

    @Test func noDetectorPreservesTheTailAndMapsEachWindowOnce() async throws {
        var samples = [Float](repeating: 1, count: 37 * AudioTime.sampleRate)
        let quiet = 32 * AudioTime.sampleRate
        for index in quiet..<(quiet + AudioTime.sampleRate / 10) { samples[index] = 0 }
        var settings = TranscriptionPipeline.Settings.chickenRice
        settings.segmentation.leadingSilence = .zero
        settings.merge.isEnabled = false
        let pipeline = TranscriptionPipeline(vadModel: nil, settings: settings) { signal, _, _ in
            let text = signal.first == 0 ? "Next" : "First"
            let word = TimedText(start: AudioTime(seconds: 1), end: AudioTime(seconds: 2), text: text)
            return GroupTranscript(text: text, words: [word])
        }
        let windows = Mutex<[AudioChunk]>([])
        let cues = try await pipeline.transcribe(samples: samples) { progress in
            switch progress {
            case .detectingSpeech, .detectedSpeech: Issue.record("Unexpected VAD pass")
            case .transcribedChunk(_, _, let chunk, _): windows.withLock { $0.append(chunk) }
            default: break
            }
        }
        #expect(windows.withLock { $0.sorted { $0.index < $1.index } } == [
            AudioChunk(index: 0, startSeconds: 0, endSeconds: 32),
            AudioChunk(index: 1, startSeconds: 32, endSeconds: 37),
        ])
        #expect(cues == [
            TimedText(start: AudioTime(seconds: 1), end: AudioTime(seconds: 2), text: "First"),
            TimedText(start: AudioTime(seconds: 33), end: AudioTime(seconds: 34), text: "Next"),
        ])
        #expect(try await pipeline.transcribe(samples: []).isEmpty)
    }

    @Test(arguments: [false, true])
    func passesDropLoopsSettingToGroupRecognition(_ dropsRepetitionLoops: Bool) async throws {
        let pipeline = TranscriptionPipeline(vadModel: nil, settings: .chickenRice) { _, drop, _ in
            drop ? nil : GroupTranscript(text: "Hello!")
        }
        var filter = SubtitleFilterSettings.none
        filter.dropsRepetitionLoops = dropsRepetitionLoops
        let samples = [Float](repeating: 1, count: AudioTime.sampleRate)
        let cues = try await pipeline.transcribe(samples: samples, filter: filter)
        #expect(cues.map(\.text) == (dropsRepetitionLoops ? [] : ["Hello!"]))
    }

    @Test func unavailableAlignmentKeepsTheTranscriptAndReportsTheAffectedWindow() async throws {
        let group = AudioChunk(index: 3, startSeconds: 1, endSeconds: 2)
        let failed = Mutex<AudioChunk?>(nil)
        let transcriber = GroupTranscriber(recognize: { _, _, _, _ in
            GroupTranscript(text: "Hello!", words: [])
        }, settings: .chunks)
        let cues = try await transcriber.transcribe(
            group, of: [Float](repeating: 0, count: 2 * AudioTime.sampleRate), dropsRepetitionLoops: false
        ) { progress in
            if case .wordAlignmentFailed(let chunk) = progress { failed.withLock { $0 = chunk } }
        }
        #expect(failed.withLock { $0 } == group)
        #expect(cues == [TimedText(start: AudioTime(seconds: 1), end: AudioTime(seconds: 2), text: "Hello!")])
    }

    @Test func eachRecognitionPassesItsOwnContextToTheSamePipeline() async throws {
        let contexts = Mutex<[String]>([])
        let pipeline = TranscriptionPipeline(vadModel: nil, settings: .chickenRice) { _, _, context in
            contexts.withLock { $0.append(context) }
            return GroupTranscript(text: "Hello")
        }
        let samples = [Float](repeating: 1, count: AudioTime.sampleRate)
        var options = TranscriptionPipeline.Options()
        options.qwenContext = "星野, アクア"
        _ = try await pipeline.transcribe(audio: .init(samples: samples, timestampJumps: []), options: options, progress: { _ in })
        _ = try await pipeline.transcribe(samples: samples)
        #expect(contexts.withLock { $0 } == ["星野, アクア", ""])
    }
}
