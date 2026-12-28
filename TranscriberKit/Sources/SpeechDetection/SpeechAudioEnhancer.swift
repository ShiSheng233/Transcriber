import Accelerate
import Foundation
import TranscriberCore

/// Enhances 16 kHz mono audio without changing its sample positions.
public enum SpeechAudioEnhancer {
    private static let highPassHertz = 80.0
    private static let frameLength = AudioTime(milliseconds: 150).samples
    private static let smoothingRadius = 7
    private static let targetRMS: Float = 0.20
    private static let noiseFloorRMS: Float = 0.003
    private static let maximumGain: Float = 10

    public static func enhance(_ samples: [Float]) -> [Float] {
        guard samples.count >= 3, samples.contains(where: { $0 != 0 }) else { return samples }

        let omega = 2 * Double.pi * highPassHertz / Double(AudioTime.sampleRate)
        let cosine = cos(omega)
        let alpha = sin(omega) / sqrt(2.0) // Butterworth damping
        let denominator = 1 + alpha
        let b0 = (1 + cosine) / (2 * denominator)
        let coefficients = [b0, -2 * b0, b0, -2 * cosine / denominator, (1 - alpha) / denominator]
        let sections: vDSP_Length = 1
        guard let filter = vDSP_biquad_CreateSetup(coefficients, sections) else { return samples }
        defer { vDSP_biquad_DestroySetup(filter) }
        var delay = [Float](repeating: 0, count: Int(2 * sections + 2))
        var enhanced = [Float](repeating: 0, count: samples.count)
        vDSP_biquad(filter, &delay, samples, 1, &enhanced, 1, vDSP_Length(samples.count))

        let levels = enhanced.withUnsafeBufferPointer { buffer -> [Float] in
            guard let base = buffer.baseAddress else { return [] }
            return stride(from: 0, to: buffer.count, by: frameLength).map { start in
                var rms: Float = 0
                vDSP_rmsqv(base + start, 1, &rms, vDSP_Length(min(frameLength, buffer.count - start)))
                return rms
            }
        }
        guard !levels.isEmpty, levels.allSatisfy(\.isFinite) else { return samples }
        let gains = levels.map { $0 < noiseFloorRMS ? 1 : min(maximumGain, targetRMS / $0) }
        let smoothed = gains.indices.map { index -> Float in
            let window = gains[max(0, index - smoothingRadius)...min(gains.count - 1, index + smoothingRadius)]
            return window.reduce(0, +) / Float(window.count)
        }

        // Interpolate frame-center gains; a gated frame never gets amplified.
        for index in enhanced.indices {
            let frame = index / frameLength
            let offset = Float(index % frameLength) / Float(frameLength) - 0.5
            let neighbor = offset < 0 ? max(0, frame - 1) : min(frame + 1, smoothed.count - 1)
            var gain = smoothed[frame] + (smoothed[neighbor] - smoothed[frame]) * abs(offset)
            if levels[frame] < noiseFloorRMS { gain = min(1, gain) }
            enhanced[index] = min(1, max(-1, enhanced[index] * gain))
        }
        return enhanced
    }
}
