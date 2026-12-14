import Accelerate
import TranscriberCore

/// Mirror MLX Audio's CohereTranscribe2Model.chunkEnd on the CPU so progress
/// and alignment recovery stay local to one window even without speech detection.
enum CohereChunkPlanner {
    private static let window = AudioTime(seconds: 35)
    private static let search = AudioTime(seconds: 5)
    private static let step = AudioTime(milliseconds: 100)

    static func chunks(in samples: [Float]) throws -> [AudioChunk] {
        var chunks: [AudioChunk] = []
        var start = 0
        while start < samples.count {
            try Task.checkCancellation()
            var end = min(start + window.samples, samples.count)
            if end < samples.count {
                var lowest = Float.infinity
                for position in stride(from: end - search.samples, to: end - step.samples, by: step.samples) {
                    let energy = vDSP.rootMeanSquare(samples[position..<(position + step.samples)])
                    if energy < lowest {
                        lowest = energy
                        end = position
                    }
                }
            }
            chunks.append(AudioChunk(index: chunks.count, startSeconds: AudioTime(samples: start).seconds,
                                     endSeconds: AudioTime(samples: end).seconds))
            start = end
        }
        return chunks
    }
}
