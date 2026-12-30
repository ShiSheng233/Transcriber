import Accelerate
import Foundation
import MediaDecoding
import TranscriberCore

public struct StereoPanAnalyzer: Sendable {
    private static let panThreshold = 0.25
    private static let silenceRMS = 0.001
    private static let dualEarRMS = 0.01
    private static let dualEarMaximumCorrelation = 0.35

    private let timestampHandling: MediaDecoder.TimestampHandling

    public init(timestampHandling: MediaDecoder.TimestampHandling = .followTimestamps) {
        self.timestampHandling = timestampHandling
    }

    public func analyze(mediaAt url: URL, segments: [TimedText]) throws -> [TimedText] {
        try analyze(mediaAt: url, segments: segments, read: MediaRead())
    }

    /// Use the same per-drive scheduler and cancellation path as frame scans.
    public func analyzePreview(mediaAt url: URL, segments: [TimedText]) async throws -> [TimedText] {
        try await MediaRead.run(for: url, priority: .analysis) { read in
            try analyze(mediaAt: url, segments: segments, read: read)
        }
    }

    private func analyze(mediaAt url: URL, segments: [TimedText], read: MediaRead) throws -> [TimedText] {
        guard !segments.isEmpty else { return segments }
        let decoder = MediaDecoder(timestampHandling: timestampHandling)
        var accumulator = CueAccumulator(segments: segments)
        let isStereo = try decoder.decodeStereoAudio(at: url, read: read, requireStereo: true) { chunk in
            accumulator.append(left: chunk.left, right: chunk.right)
        }
        guard isStereo else { return segments }
        var placed = accumulator.apply(to: segments)

        // Until EOF, the midpoint of a cue that outlasts the recording is unknown.
        let truncated = segments.indices.filter {
            max(0, segments[$0].start.samples) < accumulator.sampleCount && segments[$0].end.samples > accumulator.sampleCount
        }
        if !truncated.isEmpty {
            let tailCues = truncated.map { segments[$0] }
            var tail = CueAccumulator(segments: tailCues, sampleLimit: accumulator.sampleCount)
            if try decoder.decodeStereoAudio(at: url, read: read, requireStereo: true, consume: { tail.append(left: $0.left, right: $0.right) }) {
                for (index, position) in zip(truncated, tail.apply(to: tailCues)) {
                    placed[index].spatialPlacement = position.spatialPlacement
                }
            }
        }
        return placed
    }

    public func analyze(left: [Float], right: [Float], segments: [TimedText]) -> [TimedText] {
        var accumulator = CueAccumulator(segments: segments, sampleLimit: min(left.count, right.count))
        accumulator.append(left: left, right: right)
        return accumulator.apply(to: segments)
    }

    private struct CueAccumulator {
        var sampleCount = 0
        var cues: [CueEnergy]
        let pending: [Int]
        var next = 0
        var active: [Int] = []

        init(segments: [TimedText], sampleLimit: Int = Int.max) {
            let cues = segments.map {
                CueEnergy(start: max(0, $0.start.samples), end: min(sampleLimit, $0.end.samples))
            }
            self.cues = cues
            pending = cues.indices.filter { cues[$0].start < cues[$0].end }.sorted { cues[$0].start < cues[$1].start }
        }

        mutating func append(left: [Float], right: [Float]) {
            let chunkEnd = sampleCount + min(left.count, right.count)
            while next < pending.count, cues[pending[next]].start < chunkEnd {
                active.append(pending[next])
                next += 1
            }
            left.withUnsafeBufferPointer { left in
                right.withUnsafeBufferPointer { right in
                    guard let left = left.baseAddress, let right = right.baseAddress else { return }
                    active = active.filter { index in
                        cues[index].add(left: left, right: right, chunkStart: sampleCount, chunkEnd: chunkEnd)
                        return cues[index].end > chunkEnd
                    }
                }
            }
            sampleCount = chunkEnd
        }

        func apply(to segments: [TimedText]) -> [TimedText] {
            zip(segments, cues).map { segment, cue in
                var segment = segment
                segment.spatialPlacement = cue.placement
                return segment
            }
        }
    }

    private struct CueEnergy {
        let start: Int
        let end: Int
        var first = Energy()
        var last = Energy()

        mutating func add(left: UnsafePointer<Float>, right: UnsafePointer<Float>, chunkStart: Int, chunkEnd: Int) {
            let midpoint = start + max(1, (end - start) / 2)
            let firstStart = max(start, chunkStart)
            let firstEnd = min(midpoint, chunkEnd)
            if firstStart < firstEnd {
                let offset = firstStart - chunkStart
                first.add(left: left + offset, right: right + offset, count: firstEnd - firstStart)
            }
            let lastStart = max(midpoint, chunkStart)
            let lastEnd = min(end, chunkEnd)
            if lastStart < lastEnd {
                let offset = lastStart - chunkStart
                last.add(left: left + offset, right: right + offset, count: lastEnd - lastStart)
            }
        }

        var placement: SpatialPlacement? {
            let overall = Energy(
                count: first.count + last.count, leftSquares: first.leftSquares + last.leftSquares,
                rightSquares: first.rightSquares + last.rightSquares, dotProduct: first.dotProduct + last.dotProduct
            )
            guard overall.count > 0 else { return nil }
            guard let overallPan = overall.pan else { return SpatialPlacement(startPan: 0, endPan: 0, earChannel: .center) }
            let ear: SpatialPlacement.EarChannel
            if overallPan <= -panThreshold {
                ear = .left
            } else if overallPan >= panThreshold {
                ear = .right
            } else if min(overall.leftRMS, overall.rightRMS) >= dualEarRMS {
                ear = abs(overall.correlation) < dualEarMaximumCorrelation ? .dual : .center
            } else {
                ear = .center
            }
            let firstPan = first.pan
            let lastPan = last.pan
            return SpatialPlacement(
                startPan: firstPan ?? lastPan ?? overallPan,
                endPan: lastPan ?? firstPan ?? overallPan, earChannel: ear
            )
        }
    }

    private struct Energy {
        var count = 0
        var leftSquares = 0.0
        var rightSquares = 0.0
        var dotProduct = 0.0

        mutating func add(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
            var leftSquares: Float = 0
            var rightSquares: Float = 0
            var dotProduct: Float = 0
            let length = vDSP_Length(count)
            vDSP_svesq(left, 1, &leftSquares, length)
            vDSP_svesq(right, 1, &rightSquares, length)
            vDSP_dotpr(left, 1, right, 1, &dotProduct, length)
            self.count += count
            self.leftSquares += Double(leftSquares)
            self.rightSquares += Double(rightSquares)
            self.dotProduct += Double(dotProduct)
        }

        var leftRMS: Double { count > 0 ? sqrt(leftSquares / Double(count)) : 0 }
        var rightRMS: Double { count > 0 ? sqrt(rightSquares / Double(count)) : 0 }
        var correlation: Double { dotProduct / sqrt(leftSquares * rightSquares) }
        var pan: Double? {
            let left = leftRMS
            let right = rightRMS
            guard max(left, right) >= silenceRMS else { return nil }
            return min(max((right - left) / (right + left), -1), 1)
        }
    }
}
