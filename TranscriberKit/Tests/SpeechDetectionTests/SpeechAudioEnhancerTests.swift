import Foundation
import SpeechDetection
import Testing
import TranscriberCore

struct SpeechAudioEnhancerTests {
    @Test func emptySilentAndVeryShortSignalsStayUnchanged() {
        for samples: [Float] in [[], [0.2, -0.1], Array(repeating: 0, count: AudioTime.sampleRate)] {
            #expect(SpeechAudioEnhancer.enhance(samples) == samples)
        }
    }

    @Test func highPassAttenuatesBassAndKeepsSpeechBandEnergy() {
        let bass = tone(hertz: 30, amplitude: 0.002, seconds: 1)
        let speechBand = tone(hertz: 1_000, amplitude: 0.002, seconds: 1)
        let filteredBass = SpeechAudioEnhancer.enhance(bass)
        let filteredSpeechBand = SpeechAudioEnhancer.enhance(speechBand)
        let steadyState = (AudioTime.sampleRate / 2)..<AudioTime.sampleRate
        #expect(rms(filteredBass[steadyState]) < 0.2 * rms(bass[steadyState]))
        #expect(rms(filteredSpeechBand[steadyState]) > 0.95 * rms(speechBand[steadyState]))
    }

    @Test func narrowsLevelDifferenceWithoutChangingSampleCount() {
        let quiet = tone(hertz: 1_000, amplitude: 0.02, seconds: 3)
        let loud = tone(hertz: 1_000, amplitude: 0.7, seconds: 3)
        let input = quiet + loud + [0.1]
        let enhanced = SpeechAudioEnhancer.enhance(input)
        #expect(enhanced.count == input.count)
        let quietRange = AudioTime.sampleRate..<(2 * AudioTime.sampleRate)
        let loudRange = (4 * AudioTime.sampleRate)..<(5 * AudioTime.sampleRate)
        #expect(rms(enhanced[quietRange]) > 5 * rms(input[quietRange]))
        #expect(rms(enhanced[loudRange]) < rms(input[loudRange]))
    }

    @Test func clipsPeaksAfterBoostingTheFrame() {
        var samples = tone(hertz: 1_000, amplitude: 0.02, seconds: 1)
        samples[AudioTime.sampleRate / 2] = 0.8
        let enhanced = SpeechAudioEnhancer.enhance(samples)
        #expect(enhanced[AudioTime.sampleRate / 2] == 1)
        #expect(enhanced.allSatisfy { (-1...1).contains($0) })
    }

    private func tone(hertz: Double, amplitude: Float, seconds: Int) -> [Float] {
        (0..<(seconds * AudioTime.sampleRate)).map { index in
            amplitude * Float(sin(2 * Double.pi * hertz * Double(index) / Double(AudioTime.sampleRate)))
        }
    }

    private func rms(_ samples: ArraySlice<Float>) -> Float {
        sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }
}
