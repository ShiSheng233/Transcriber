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
