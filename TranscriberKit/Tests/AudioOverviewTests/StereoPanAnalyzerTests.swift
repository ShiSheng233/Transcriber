import AudioOverview
import AVFoundation
import Foundation
import MediaDecoding
import Testing
import TranscriberCore

struct StereoPanAnalyzerTests {
    private let analyzer = StereoPanAnalyzer()

    @Test func recognizesEachSideCenterDualAndMovement() throws {
        let audible: [Float] = [0.5, -0.5, 0.5, -0.5]
        let silent: [Float] = [0, 0, 0, 0]
        let decorrelated: [Float] = [0.5, 0.5, -0.5, -0.5]
        let left = audible + silent + audible + audible + audible + silent
        let right = silent + audible + audible + decorrelated + silent + audible
        let cues = [
            Self.cue(0, 4), Self.cue(4, 8), Self.cue(8, 12), Self.cue(12, 16), Self.cue(16, 24),
        ]
        let placed = analyzer.analyze(left: left, right: right, segments: cues)
        let placements = try placed.map { try #require($0.spatialPlacement) }
        #expect(Array(placements.prefix(4)).map(\.earChannel) == [.left, .right, .center, .dual])
        #expect(placements.map(\.startPan) == [-1, 1, 0, 0, -1])
        #expect(placements.map(\.endPan) == [-1, 1, 0, 0, 1])
        let movement = try #require(placements.last)
        #expect(movement.isMoving)
        #expect(movement.interpolatedPan(atProgress: -1) == -1)
        #expect(movement.interpolatedPan(atProgress: 0.25) == -0.5)
        #expect(movement.interpolatedPan(atProgress: 2) == 1)
        #expect(placed.map(\.start) == cues.map(\.start))
        #expect(placed.map(\.end) == cues.map(\.end))
        #expect(placed.map(\.text) == cues.map(\.text))
    }

    @Test func keepsSilenceCenteredAndSkipsUnavailableSamples() {
        let placed = analyzer.analyze(
            left: [0, 0.00001], right: [0, 0, 1],
            segments: [Self.cue(0, 2), Self.cue(2, 3), Self.cue(1, 1)]
        )
        #expect(placed.map(\.spatialPlacement) == [
            SpatialPlacement(startPan: 0, endPan: 0, earChannel: .center), nil, nil,
        ])
        #expect(analyzer.analyze(left: [], right: [], segments: []).isEmpty)
    }

    @Test(arguments: [true, false]) func silenceDoesNotMoveALeftCue(silenceFirst: Bool) throws {
        let audible: [Float] = [0.5, -0.5]
        let silent: [Float] = [0, 0]
        let left = silenceFirst ? silent + audible : audible + silent
        let placed = analyzer.analyze(left: left, right: silent + silent, segments: [Self.cue(0, left.count)])
        let placement = try #require(placed.first?.spatialPlacement)
        #expect(placement.earChannel == .left)
        #expect(placement.startPan == -1)
        #expect(placement.endPan == -1)
        #expect(!placement.isMoving)
    }

    @Test(arguments: [1, 2]) func decodesSynthesizedWAV(channelCount: Int) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(
            standardFormatWithSampleRate: Double(AudioTime.sampleRate), channels: AVAudioChannelCount(channelCount)
        ))
        let frameCount: AVAudioFrameCount = 640
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = frameCount
        for index in 0..<Int(frameCount) {
            let sample: Float = index.isMultiple(of: 2) ? 0.5 : -0.5
            channels[0][index] = index < Int(frameCount) / 2 ? sample : 0
            if channelCount == 2 {
                channels[1][index] = index < Int(frameCount) / 2 ? 0 : sample
            }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let decoded = try MediaDecoder().decodeStereoAudio(at: url)
        #expect(decoded.isStereo == (channelCount == 2))
        #expect(decoded.left.count == Int(frameCount))
        #expect(decoded.right.count == Int(frameCount))
        var streamedLeft: [Float] = []
        var streamedRight: [Float] = []
        let isStereo = try MediaDecoder().decodeStereoAudio(at: url, chunkSize: 128) { chunk in
            streamedLeft.append(contentsOf: chunk.left)
            streamedRight.append(contentsOf: chunk.right)
        }
        #expect(isStereo == decoded.isStereo)
        #expect(streamedLeft == decoded.left)
        #expect(streamedRight == decoded.right)
        let cue = Self.cue(0, Int(frameCount))
        let placed = try #require(analyzer.analyze(mediaAt: url, segments: [cue]).first)
        if channelCount == 2 {
            #expect(decoded.left.first == 0.5)
            #expect(decoded.right.first == 0)
            #expect(decoded.left.last == 0)
            #expect(decoded.right.last == -0.5)
            #expect(placed.spatialPlacement?.startPan == -1)
            #expect(placed.spatialPlacement?.endPan == 1)
        } else {
            #expect(placed == cue)
        }
    }

    @Test func streamsOverlappingAndTruncatedCuesAcrossChunksInInputOrder() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let chunkBoundary = MediaDecoder.defaultChunkSize
        let tailLength = 16_000
        let frameCount = chunkBoundary + tailLength
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(AudioTime.sampleRate), channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = buffer.frameCapacity
        for index in 0..<frameCount {
            let sample: Float = index.isMultiple(of: 2) ? 0.5 : -0.5
            channels[0][index] = index < chunkBoundary ? sample : 0
            channels[1][index] = index < chunkBoundary ? 0 : sample
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }

        let cues = [
            Self.cue(chunkBoundary, frameCount), Self.cue(0, 4),
            Self.cue(chunkBoundary - tailLength, frameCount + tailLength),
            Self.cue(chunkBoundary - tailLength, frameCount), Self.cue(frameCount, frameCount + 1),
        ]
        var deliveredChunks = 0
        #expect(try MediaDecoder().decodeStereoAudio(at: url) { _ in deliveredChunks += 1 })
        #expect(deliveredChunks > 1)

        let placed = try analyzer.analyze(mediaAt: url, segments: cues)
        let decoded = try MediaDecoder().decodeStereoAudio(at: url)
        #expect(placed == analyzer.analyze(left: decoded.left, right: decoded.right, segments: cues))
        #expect(placed.map { $0.spatialPlacement?.startPan } == [1, -1, -1, -1, nil])
        #expect(placed.map { $0.spatialPlacement?.endPan } == [1, -1, 1, 1, nil])
    }

    @Test func reportsUnreadableMediaWithoutDroppingCues() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        #expect(throws: MediaDecodingError.self) {
            try analyzer.analyze(mediaAt: url, segments: [Self.cue(0, 4)])
        }
    }

    private static func cue(_ start: Int, _ end: Int) -> TimedText {
        TimedText(start: AudioTime(samples: start), end: AudioTime(samples: end), text: "Cue at \(start)")
    }
}
