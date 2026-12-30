import AVFoundation
import Darwin
import Foundation
import libavutil
import Testing
import TranscriberCore
@testable import MediaDecoding

/// Compares against faster-whisper's decode_audio (PyAV 15.1 / FFmpeg 7.1),
/// fixtures from Tools/parity/make_decode_fixture.py.
struct MediaDecoderTests {
    /// One step of the s16 output, the format both decoders resample to.
    private static let leastSignificantBit: Float = 1 / 32_768
    /// AAC end padding: FFmpeg 9 trims it, the FFmpeg 7.1 inside PyAV does not,
    /// so the last samples (at most one 1024-sample AAC frame at 44.1 kHz) differ.
    private static let aacTailSampleCount = 1_024 * 16_000 / 44_100

    @Test func onlyEndOfFileEndsPacketReadingNormally() throws {
        #expect(try MediaDecoder.didReadPacket(0))
        #expect(try !MediaDecoder.didReadPacket(FFmpegError.endOfFile.code))
    }

    @Test(arguments: [-EIO, -EAGAIN])
    func packetReadErrorsFailDecoding(code: Int32) {
        #expect(throws: MediaDecodingError.decodingFailed(FFmpegError(code: code))) {
            try MediaDecoder.didReadPacket(code)
        }
    }

    @Test func pcmMatchesFasterWhisperExactly() throws {
        let audio = try MediaDecoder().decodeAudio(at: try Self.fixtureURL("stereo-44k.wav"))
        let expected = try Self.loadFloats("stereo-44k.wav.f32")
        #expect(audio.samples == expected)
        #expect(audio.timestampJumps.isEmpty)
    }

    @Test func aacMatchesFasterWhisperExceptEndPadding() throws {
        let samples = try MediaDecoder().decodeAudio(at: try Self.fixtureURL("stereo-44k.m4a")).samples
        let expected = try Self.loadFloats("stereo-44k.m4a.f32")

        #expect(abs(samples.count - expected.count) <= Self.aacTailSampleCount)
        let comparedCount = min(samples.count, expected.count) - Self.aacTailSampleCount
        #expect(samples.prefix(comparedCount) == expected.prefix(comparedCount))
    }

    /// timestamp-gap.m4a: 2 s of a 440 Hz tone with the second half moved
    /// 2 s later, so one AAC packet claims 2.064 s but holds 64 ms (the hole
    /// WhisperJAV found in real films):
    /// `ffmpeg -f lavfi -i sine=frequency=440:sample_rate=16000:duration=2
    ///  -af "asetpts='if(gte(PTS,16000),PTS+32000,PTS)'" -c:a aac timestamp-gap.m4a`
    @Test func fillsTimestampHoleWithSilence() throws {
        let audio = try MediaDecoder().decodeAudio(at: try Self.fixtureURL("timestamp-gap.m4a"))

        let jump = try #require(audio.timestampJumps.only)
        #expect(abs(jump.offset.seconds - 2) < 0.01)
        #expect(abs(jump.position.seconds - 1.024) < 0.07)
        // The tone resumes 2 s later than when the frames are joined.
        #expect(abs(audio.duration.seconds - 4) < 0.07)
        let hole = audio.samples[AudioTime(seconds: 1.2).samples..<AudioTime(seconds: 2.8).samples]
        #expect(hole.allSatisfy { $0 == 0 })
        let afterHole = audio.samples[AudioTime(seconds: 3.2).samples..<AudioTime(seconds: 3.5).samples]
        #expect(afterHole.contains { abs($0) > 0.1 })
    }

    @Test func deliversTheSameSamplesInPieces() throws {
        let url = try Self.fixtureURL("timestamp-gap.m4a")
        let whole = try MediaDecoder().decodeAudio(at: url)
        var pieces: [[Float]] = []
        let jumps = try MediaDecoder().decodeAudio(at: url, chunkSize: 4_000) { pieces.append($0) }
        #expect(pieces.count > 1)
        #expect(pieces.flatMap { $0 } == whole.samples)
        #expect(jumps == whole.timestampJumps)  // positions count the samples already handed over
    }

    /// Generated like timestamp-gap.m4a, using a 0.128 s source and
    /// `asetpts='if(gte(PTS,1024),PTS+496000,PTS)'`.
    @Test func rejectsOversizedHolesInWholeChunkedAndRangeDecodes() throws {
        let url = try Self.fixtureURL("oversized-timestamp-gap.m4a")
        let decoder = MediaDecoder()
        #expect(throws: MediaDecodingError.unsafeAudioTimestamp) { try decoder.decodeAudio(at: url) }
        #expect(throws: MediaDecodingError.unsafeAudioTimestamp) {
            try decoder.decodeAudio(at: url, chunkSize: 512) { #expect($0.count == 1_024) }
        }
        #expect(throws: MediaDecodingError.unsafeAudioTimestamp) {
            try decoder.decodeAudio(at: url, in: .zero..<AudioTime(seconds: 1))
        }
        #expect(try decoder.prefetchAudio(at: url) == nil)
        let joined = try MediaDecoder(timestampHandling: .joinFrames).decodeAudio(at: url)
        #expect(joined.samples.count == 2_048)
        #expect(joined.timestampJumps.only?.offset == AudioTime(seconds: 31))
    }

    @Test(arguments: [Int64(31 * 16_000), Int64.max])
    func rejectsLargeAndUnrepresentableTimestampsBeforeAppendingSamples(timestamp: Int64) throws {
        try withSilentFrame { frame in
            let resampler = AudioResampler(followsTimestamps: true)
            let timeBase = AVRational(num: 1, den: 16_000)
            var samples: [Float] = []
            frame.pointee.best_effort_timestamp = 0
            try resampler.resample(frame, timeBase: timeBase, into: &samples)
            #expect(samples.count == 1_024)
            frame.pointee.best_effort_timestamp = timestamp
            #expect(throws: MediaDecodingError.unsafeAudioTimestamp) {
                try resampler.resample(frame, timeBase: timeBase, into: &samples)
            }
            #expect(samples.count == 1_024)
        }
    }

    @Test func rejectsRepeatedGapsEvenWhenTheCallerDrainsEachChunk() throws {
        try withSilentFrame { frame in
            let resampler = AudioResampler(followsTimestamps: true)
            let timeBase = AVRational(num: 1, den: 16_000)
            let gapSamples = 30 * 16_000
            let frameStep = Int64(gapSamples + 1_024)
            var samples: [Float] = []
            frame.pointee.best_effort_timestamp = 0
            try resampler.resample(frame, timeBase: timeBase, into: &samples)
            for index in 1...10 {
                samples.removeAll(keepingCapacity: true)
                frame.pointee.best_effort_timestamp = Int64(index) * frameStep
                try resampler.resample(frame, timeBase: timeBase, into: &samples)
                #expect(samples.count == gapSamples + 1_024)
            }
            samples.removeAll()
            frame.pointee.best_effort_timestamp += frameStep
            #expect(throws: MediaDecodingError.unsafeAudioTimestamp) {
                try resampler.resample(frame, timeBase: timeBase, into: &samples)
            }
            #expect(samples.isEmpty)
        }
    }

    @Test func trimsAnOverlapAcrossFramesWithoutChargingForSilence() throws {
        try withSilentFrame { frame in
            let frameSamples = Int(frame.pointee.nb_samples)
            let resampler = AudioResampler(followsTimestamps: true, maximumSamples: 2 * frameSamples)
            let timeBase = AVRational(num: 1, den: frame.pointee.sample_rate)
            var samples: [Float] = []
            frame.pointee.best_effort_timestamp = 4 * Int64(frameSamples)
            try resampler.resample(frame, timeBase: timeBase, into: &samples)
            #expect(samples.count == frameSamples)
            for index in 0..<5 {
                frame.pointee.best_effort_timestamp = Int64(index * frameSamples)
                try resampler.resample(frame, timeBase: timeBase, into: &samples)
                #expect(samples.count == frameSamples)
            }
            frame.pointee.best_effort_timestamp = 5 * Int64(frameSamples)
            try resampler.resample(frame, timeBase: timeBase, into: &samples)
            try resampler.flush(into: &samples)
            #expect(samples.count == 2 * frameSamples)
        }
    }

    private func withSilentFrame(_ body: (UnsafeMutablePointer<AVFrame>) throws -> Void) throws {
        var allocatedFrame = av_frame_alloc()
        defer { av_frame_free(&allocatedFrame) }
        let frame = try #require(allocatedFrame)
        frame.pointee.format = AV_SAMPLE_FMT_S16.rawValue
        frame.pointee.sample_rate = 16_000
        frame.pointee.nb_samples = 1_024
        av_channel_layout_default(&frame.pointee.ch_layout, 1)
        try #require(av_frame_get_buffer(frame, 0) == 0)
        try #require(av_samples_set_silence(frame.pointee.extended_data, 0, 1_024, 1, AV_SAMPLE_FMT_S16) == 0)

        try body(frame)
    }

    @Test func prefetchPreservesSamplesAndTimestampJumpsInMemoryAndOnDisk() async throws {
        let url = try Self.fixtureURL("timestamp-gap.m4a")
        let decoder = MediaDecoder()
        let expected = try decoder.decodeAudio(at: url)
        let memory = try #require(try decoder.prefetchAudio(at: url))
        let disk = try #require(try decoder.prefetchAudio(at: url, memoryBudget: .zero))
        #expect(try await memory.decodedAudio() == expected)
        #expect(try await disk.decodedAudio() == expected)
        guard case .file(let file, let count, _) = disk else {
            Issue.record("A zero memory budget should spool the recording to disk")
            return
        }
        #expect(try file.offset() == UInt64(count * MemoryLayout<Int16>.stride))
        #expect(try decoder.prefetchAudio(at: url, memoryBudget: .zero, storageBudget: AudioTime(seconds: 3)) == nil)
    }

    @Test func diskPrefetchRoundTripsEverySigned16BitValue() async throws {
        let samples = (Int(Int16.min)...Int(Int16.max)).map { Float($0) * Self.leastSignificantBit }
        var writer = try AudioPrefetch.DiskWriter(sampleLimit: samples.count)
        let read = MediaRead()
        // The shorter last write must not include stale samples from the first chunk.
        try writer.append(Array(samples.dropLast()), read: read)
        try writer.append(Array(samples.suffix(1)), read: read)
        #expect(throws: AudioResampler.SampleLimitExceeded.self) { try writer.append([0], read: read) }
        #expect(writer.sampleCount == samples.count)
        let byteCount = UInt64(samples.count * MemoryLayout<Int16>.stride)
        #expect(try writer.file.offset() == byteCount)
        let disk = AudioPrefetch.file(writer.file, sampleCount: writer.sampleCount, timestampJumps: [])
        let result = try await disk.decodedAudio()
        #expect(result.samples.elementsEqual(samples))
        #expect(try writer.file.offset() == byteCount)
        try writer.file.truncate(atOffset: byteCount - 1)
        await #expect(throws: CocoaError.self) { try await disk.decodedAudio() }
    }

    @Test func cancelledDiskPrefetchStopsBeforeWritingOrReading() async throws {
        let writer = try AudioPrefetch.DiskWriter(sampleLimit: 1)
        let write = Task {
            var cancelledWriter = writer
            withUnsafeCurrentTask { $0?.cancel() }
            try cancelledWriter.append([0], read: MediaRead())
        }
        await #expect(throws: CancellationError.self) { try await write.value }
        #expect(try writer.file.offset() == 0)
        let disk = AudioPrefetch.file(writer.file, sampleCount: 1, timestampJumps: [])
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await disk.decodedAudio()
        }
        await #expect(throws: CancellationError.self) { try await read.value }
    }

    @Test func decodesALatePCMSliceAtExactSampleBoundaries() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let duration = AudioTime(seconds: 8)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioTime.sampleRate), channels: 1, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(duration.samples)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.int16ChannelData?[0])
        var value: UInt32 = 1
        for index in 0..<duration.samples {
            value = value &* 1_664_525 &+ 1_013_904_223
            samples[index] = Int16(truncatingIfNeeded: value >> 16)
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            try file.write(from: buffer)
        }

        let decoder = MediaDecoder()
        let whole = try decoder.decodeAudio(at: url)
        let start = AudioTime(samples: AudioTime(seconds: 6).samples + 37)
        let end = start + AudioTime(milliseconds: 182)
        #expect(try decoder.decodeAudio(at: url, in: start..<end) == Array(whole.samples[start.samples..<end.samples]))
        let nearEnd = duration - AudioTime(milliseconds: 123)
        let afterEnd = duration + AudioTime(seconds: 1)
        #expect(try decoder.decodeAudio(at: url, in: nearEnd..<afterEnd) == Array(whole.samples[nearEnd.samples...]))
        #expect(try decoder.decodeAudio(at: url, in: duration..<afterEnd) == [])
    }

    @Test func keepsGapsAndTheSelectedTimestampModeWhenDecodingARange() throws {
        let url = try Self.fixtureURL("timestamp-gap.m4a")
        let range = AudioTime(seconds: 2.5)..<AudioTime(seconds: 3.5)
        for handling in [MediaDecoder.TimestampHandling.followTimestamps, .joinFrames] {
            let decoder = MediaDecoder(timestampHandling: handling)
            let whole = try decoder.decodeAudio(at: url)
            let start = min(range.lowerBound, whole.duration).samples
            let end = min(range.upperBound, whole.duration).samples
            #expect(try decoder.decodeAudio(at: url, in: range) == Array(whole.samples[start..<end]))
        }
    }

    @Test func joiningFramesReportsTheHoleButKeepsTheOriginalBehavior() throws {
        let audio = try MediaDecoder(timestampHandling: .joinFrames).decodeAudio(at: try Self.fixtureURL("timestamp-gap.m4a"))

        #expect(audio.timestampJumps.count == 1)
        #expect(abs(audio.duration.seconds - 2) < 0.07)
    }

    /// late-audio.mkv and .mp4: 8 s of black picture with a 440 Hz tone
    /// starting at 1.5 s (6 s long in the .mkv, 2 s in the .mp4):
    /// `ffmpeg -f lavfi -i color=black:size=16x16:rate=1:duration=8
    ///  -itsoffset 1.5 -f lavfi -i sine=frequency=440:sample_rate=16000:duration=6
    ///  -map 0:v -map 1:a -c:v mpeg4 -c:a flac late-audio.mkv` (`-c:a aac` for .mp4)
    @Test(arguments: ["late-audio.mkv", "late-audio.mp4"])
    func padsAudioThatStartsAfterThePicture(fileName: String) throws {
        let url = try Self.fixtureURL(fileName)
        let audio = try MediaDecoder().decodeAudio(at: url)
        let joined = try MediaDecoder(timestampHandling: .joinFrames).decodeAudio(at: url)

        let silence = audio.samples.count - joined.samples.count
        #expect(audio.samples == [Float](repeating: 0, count: max(silence, 0)) + joined.samples)
        // The AAC priming frame is part of the .mp4's delay, so measure the tone.
        let onset = try #require(audio.samples.firstIndex { abs($0) > 0.01 })
        #expect(abs(AudioTime(samples: onset).seconds - 1.5) < 0.001)
        #expect(audio.timestampJumps.isEmpty)
    }

    @Test func keepsTheLateStartInPiecesPrefetchAndRanges() async throws {
        let url = try Self.fixtureURL("late-audio.mkv")
        let decoder = MediaDecoder()
        let whole = try decoder.decodeAudio(at: url)

        var pieces: [[Float]] = []
        try decoder.decodeAudio(at: url, chunkSize: 4_000) { pieces.append($0) }
        #expect(pieces.flatMap { $0 } == whole.samples)
        let disk = try #require(try decoder.prefetchAudio(at: url, memoryBudget: .zero))
        #expect(try await disk.decodedAudio() == whole)

        // Before the audio, across its start, and late enough to seek.
        for (start, end) in [(0.0, 1.0), (1.0, 2.0), (2.5, 3.0), (5.0, 6.0)] {
            let range = AudioTime(seconds: start)..<AudioTime(seconds: end)
            #expect(try decoder.decodeAudio(at: url, in: range) == Array(whole.samples[range.lowerBound.samples..<range.upperBound.samples]))
        }
    }

    /// long-delay.mkv: the tone starts 150 s after the one-frame picture.
    /// `ffmpeg -f lavfi -i color=black:size=16x16:rate=1:duration=1
    ///  -itsoffset 150 -f lavfi -i sine=frequency=440:sample_rate=16000:duration=1
    ///  -map 0:v -map 1:a -c:v mpeg4 -c:a flac long-delay.mkv`
    @Test func deliversALongDelayInPieces() async throws {
        let url = try Self.fixtureURL("long-delay.mkv")
        let decoder = MediaDecoder()
        let whole = try decoder.decodeAudio(at: url)
        let silence = AudioTime(seconds: 150).samples
        #expect(whole.samples.count == silence + AudioTime(seconds: 1).samples)

        var pieces: [[Float]] = []
        try decoder.decodeAudio(at: url) { pieces.append($0) }
        #expect(pieces.flatMap { $0 } == whole.samples)
        #expect(pieces.map(\.count).max() == MediaDecoder.defaultChunkSize)

        let disk = try #require(try decoder.prefetchAudio(at: url, memoryBudget: .zero))
        #expect(try await disk.decodedAudio() == whole)
        // A delay that only just overflows the memory budget spools to disk too.
        let overflowing = try #require(try decoder.prefetchAudio(at: url, memoryBudget: AudioTime(seconds: 100)))
        #expect(try await overflowing.decodedAudio() == whole)

        for (start, end) in [(1.0, 2.0), (59.5, 60.5), (149.5, 150.5)] {
            let range = AudioTime(seconds: start)..<AudioTime(seconds: end)
            #expect(try decoder.decodeAudio(at: url, in: range) == Array(whole.samples[range.lowerBound.samples..<range.upperBound.samples]))
        }
    }

    @Test(arguments: ["late-audio.mkv", "late-audio.mp4"])
    func padsBothStereoChannelsOfLateAudio(fileName: String) throws {
        let url = try Self.fixtureURL(fileName)
        let joined = try MediaDecoder(timestampHandling: .joinFrames).decodeStereoAudio(at: url)
        let decoder = MediaDecoder()
        let padded = try decoder.decodeStereoAudio(at: url)
        let silence = [Float](repeating: 0, count: try decoder.decodeAudio(at: url).samples.count - joined.left.count)
        #expect(!silence.isEmpty)
        #expect(padded.left == silence + joined.left)
        #expect(padded.right == silence + joined.right)

        var left: [Float] = []
        var right: [Float] = []
        _ = try decoder.decodeStereoAudio(at: url, chunkSize: 4_000) { chunk in
            #expect(chunk.left.count == chunk.right.count)
            left += chunk.left
            right += chunk.right
        }
        #expect(left == padded.left)
        #expect(right == padded.right)
    }

    /// oversized-delay.mkv: long-delay.mkv with `-itsoffset 301`.
    @Test func rejectsADelayLongerThanThePaddingLimit() throws {
        let url = try Self.fixtureURL("oversized-delay.mkv")
        let decoder = MediaDecoder()
        #expect(throws: MediaDecodingError.unsafeAudioTimestamp) { try decoder.decodeAudio(at: url) }
        #expect(throws: MediaDecodingError.unsafeAudioTimestamp) {
            try decoder.decodeAudio(at: url) { _ in Issue.record("Nothing is delivered") }
        }
        #expect(throws: MediaDecodingError.unsafeAudioTimestamp) { try decoder.decodeStereoAudio(at: url) }
        for start in [1.0, 300.0] {
            #expect(throws: MediaDecodingError.unsafeAudioTimestamp) {
                try decoder.decodeAudio(at: url, in: AudioTime(seconds: start)..<AudioTime(seconds: start + 1))
            }
        }
        #expect(try decoder.prefetchAudio(at: url) == nil)
        #expect(try decoder.prefetchAudio(at: url, memoryBudget: .zero) == nil)
        let joined = try MediaDecoder(timestampHandling: .joinFrames).decodeAudio(at: url)
        #expect(joined.samples.count == AudioTime(seconds: 1).samples)
    }

    @Test func leadingSilenceAndHolesShareThePaddingLimit() throws {
        try withSilentFrame { frame in
            let resampler = AudioResampler(followsTimestamps: true)
            let timeBase = AVRational(num: 1, den: 16_000)
            var samples: [Float] = []
            try resampler.countSilence(Int(AudioResampler.maximumTotalGapSamples) - 16_000)
            frame.pointee.best_effort_timestamp = 0
            try resampler.resample(frame, timeBase: timeBase, into: &samples)
            frame.pointee.best_effort_timestamp = 3 * 16_000
            #expect(throws: MediaDecodingError.unsafeAudioTimestamp) {
                try resampler.resample(frame, timeBase: timeBase, into: &samples)
            }
        }
    }

    @Test func smallTimestampJitterIsNotAJump() {
        var tracker = AudioTimestampTracker()
        #expect(tracker.jump(atFrameStartingAt: 0, durationSeconds: 0.064) == nil)
        #expect(tracker.jump(atFrameStartingAt: 0.064 + 0.05, durationSeconds: 0.064) == nil)
        #expect(tracker.jump(atFrameStartingAt: 0.178 - 0.2, durationSeconds: 0.064) == -0.2)
    }

    @Test func reportsMissingFile() {
        let url = URL(fileURLWithPath: "/nonexistent/audio.mp3")
        #expect(throws: MediaDecodingError.self) {
            try MediaDecoder().decodeAudio(at: url)
        }
    }

    private static func fixtureURL(_ fileName: String) throws -> URL {
        let name = (fileName as NSString).deletingPathExtension
        let fileExtension = (fileName as NSString).pathExtension
        return try #require(Bundle.module.url(forResource: name, withExtension: fileExtension, subdirectory: "Fixtures"))
    }

    private static func loadFloats(_ fileName: String) throws -> [Float] {
        try Data(contentsOf: try fixtureURL(fileName)).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

private extension Array {
    /// The single element, or `nil` if there are none or several.
    var only: Element? {
        count == 1 ? first : nil
    }
}
