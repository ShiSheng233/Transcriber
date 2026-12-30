import Foundation
import MediaDecoding
import Testing
import TranscriberCore
@testable import AudioOverview

struct MediaCacheReplacementTests {
    @Test func replacingMediaWithTheSameSizeAndTimestampInvalidatesAllPreviews() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let waveforms = WaveformCache(directory: folder)
        let frames = VideoFramesCache(directory: folder)
        let audioLoader = WaveformLoader(diskCache: waveforms)
        let videoLoader = VideoFramesLoader(diskCache: frames)
        let url = folder.appendingPathComponent("movie.mov")
        let timestamp = Date(timeIntervalSinceReferenceDate: 730_000_000)
        func replace(with byte: UInt8) throws {
            try Data(repeating: byte, count: 100).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        }

        try replace(with: 1)
        let oldVersion = try #require(MediaFileVersion(of: url))
        let samples = [Float](repeating: 0.5, count: 1_000)
        let waveform = Waveform(samples: samples)
        let spectrum = try Spectrogram(samples: samples)
        let video = try #require(VideoFrames(frameTimes: [.zero, AudioTime(milliseconds: 40)], keyframeTimes: [.zero]))
        waveforms.store(waveform, for: url)
        waveforms.store(spectrum, for: url)
        frames.store(video, for: url)
        #expect(try await audioLoader.waveform(for: url) == waveform)
        #expect(try await audioLoader.spectrogram(for: url) == spectrum)
        #expect(try await videoLoader.frames(for: url) == video)

        try replace(with: 2)
        let newVersion = try #require(MediaFileVersion(of: url))
        #expect(newVersion != oldVersion)
        #expect(waveforms.waveform(for: url) == nil)
        #expect(waveforms.spectrogram(for: url) == nil)
        #expect(frames.frames(for: url) == nil)

        let silence = [Float](repeating: 0, count: samples.count)
        let newWaveform = Waveform(samples: silence)
        let newSpectrum = try Spectrogram(samples: silence)
        let newVideo = try #require(VideoFrames(frameTimes: [.zero, AudioTime(milliseconds: 90)], keyframeTimes: [.zero]))
        waveforms.store(newWaveform, for: url)
        waveforms.store(newSpectrum, for: url)
        frames.store(newVideo, for: url)
        // Workers that finished after replacement cannot overwrite the new results.
        waveforms.store(waveform, for: url, version: oldVersion)
        waveforms.store(spectrum, for: url, version: oldVersion)
        frames.store(video, for: url, version: oldVersion)
        #expect(try await audioLoader.waveform(for: url) == newWaveform)
        #expect(try await audioLoader.spectrogram(for: url) == newSpectrum)
        #expect(try await videoLoader.frames(for: url) == newVideo)
    }
}
