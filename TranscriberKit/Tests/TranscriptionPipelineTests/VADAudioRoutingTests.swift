import SpeechDetection
import Testing
import TranscriberCore
@testable import TranscriptionPipeline

struct VADAudioRoutingTests {
    @Test(arguments: [false, true])
    func recognitionKeepsRawAudio(enhanceAudioForVAD: Bool) async throws {
        let samples = (0..<AudioTime.sampleRate).map { $0.isMultiple(of: 16) ? Float(0.2) : 0 }
        let enhanced = SpeechAudioEnhancer.enhance(samples)
        #expect(enhanced != samples)
        var settings = TranscriptionPipeline.Settings.chickenRice
        settings.segmentation.leadingSilence = .zero
        let pipeline = TranscriptionPipeline(detectSpeech: { signal in
            #expect(signal == (enhanceAudioForVAD ? enhanced : samples))
            return [SpeechSpan(start: .zero, end: AudioTime(samples: signal.count))]
        }, settings: settings) { signal, _, _ in
            #expect(signal == samples)
            return GroupTranscript(text: "Hello", words: nil)
        }
        let cues = try await pipeline.transcribe(samples: samples, enhanceAudioForVAD: enhanceAudioForVAD)
        #expect(cues.count == 1)
    }

    @Test func absenceOfSpeechDoesNotReachRecognition() async throws {
        let pipeline = TranscriptionPipeline(detectSpeech: { signal in
            #expect(signal.isEmpty)
            return []
        }, settings: .chickenRice) { _, _, _ in
            Issue.record("Unexpected recognition")
            return GroupTranscript(text: "", words: nil)
        }
        #expect(try await pipeline.transcribe(samples: [], enhanceAudioForVAD: true).isEmpty)
    }

    @Test func detectorErrorsPropagate() async {
        struct DetectorError: Error {}
        let pipeline = TranscriptionPipeline(detectSpeech: { _ in throw DetectorError() }, settings: .chickenRice) { _, _, _ in
            Issue.record("Unexpected recognition")
            return GroupTranscript(text: "", words: nil)
        }
        await #expect(throws: DetectorError.self) {
            try await pipeline.transcribe(samples: [0, 0.1, 0], enhanceAudioForVAD: true)
        }
    }
}
