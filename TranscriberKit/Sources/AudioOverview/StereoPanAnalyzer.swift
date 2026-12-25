import Accelerate
import Foundation
import MediaDecoding
import TranscriberCore

public struct StereoPanAnalyzer: Sendable {
    private static let panThreshold = 0.25
    private static let silenceRMS: Float = 0.001
    private static let dualEarRMS: Float = 0.01
    private static let dualEarMaximumCorrelation: Float = 0.35

    private let timestampHandling: MediaDecoder.TimestampHandling

    public init(timestampHandling: MediaDecoder.TimestampHandling = .followTimestamps) {
        self.timestampHandling = timestampHandling
    }

    public func analyze(mediaAt url: URL, segments: [TimedText]) throws -> [TimedText] {
        guard !segments.isEmpty else { return segments }
        let decoded = try MediaDecoder(timestampHandling: timestampHandling).decodeStereoAudio(at: url)
        try Task.checkCancellation()
        guard decoded.isStereo else { return segments }
        let placed = analyze(left: decoded.left, right: decoded.right, segments: segments)
        try Task.checkCancellation()
        return placed
    }

    public func analyze(left: [Float], right: [Float], segments: [TimedText]) -> [TimedText] {
        let sampleCount = min(left.count, right.count)
        return left.withUnsafeBufferPointer { left in
            right.withUnsafeBufferPointer { right in
                segments.map { segment in
                    var segment = segment
                    let start = max(0, segment.start.samples)
                    let end = min(sampleCount, segment.end.samples)
                    guard start < end, let left = left.baseAddress, let right = right.baseAddress else {
                        segment.spatialPlacement = nil
                        return segment
                    }
                    segment.spatialPlacement = Self.placement(
                        left: left + start, right: right + start, count: end - start
                    )
                    return segment
                }
            }
        }
    }

    private static func placement(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) -> SpatialPlacement {
        let overall = levels(left: left, right: right, count: count)
        guard max(overall.left, overall.right) >= silenceRMS else {
            return SpatialPlacement(startPan: 0, endPan: 0, earChannel: .center)
        }
        let ear: SpatialPlacement.EarChannel
        if overall.pan <= -panThreshold {
            ear = .left
        } else if overall.pan >= panThreshold {
            ear = .right
        } else if min(overall.left, overall.right) >= dualEarRMS {
            var dotProduct: Float = 0
            vDSP_dotpr(left, 1, right, 1, &dotProduct, vDSP_Length(count))
            let correlation = dotProduct / (Float(count) * overall.left * overall.right)
            ear = abs(correlation) < dualEarMaximumCorrelation ? .dual : .center
        } else {
            ear = .center
        }
        let startCount = max(1, count / 2)
        let endCount = count - startCount
        let start = levels(left: left, right: right, count: startCount)
        let end = endCount > 0 ? levels(left: left + startCount, right: right + startCount, count: endCount) : start
        return SpatialPlacement(startPan: start.pan, endPan: end.pan, earChannel: ear)
    }

    private static func levels(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int
    ) -> (left: Float, right: Float, pan: Double) {
        var leftRMS: Float = 0
        var rightRMS: Float = 0
        vDSP_rmsqv(left, 1, &leftRMS, vDSP_Length(count))
        vDSP_rmsqv(right, 1, &rightRMS, vDSP_Length(count))
        guard max(leftRMS, rightRMS) >= silenceRMS else { return (leftRMS, rightRMS, 0) }
        let pan = Double((rightRMS - leftRMS) / (rightRMS + leftRMS))
        return (leftRMS, rightRMS, min(max(pan, -1), 1))
    }
}
