import Foundation
import libavcodec
import libavformat
import libavutil
import TranscriberCore

/// Decodes the first audio stream of any supported media file to 16 kHz mono
/// `Float` samples, reproducing faster-whisper's `decode_audio` (PyAV/FFmpeg):
/// frames that fail with invalid data are skipped, and the resampler is
/// flushed at the end.
public struct MediaDecoder: Sendable {
    public enum TimestampHandling: Sendable {
        /// Fill holes, and any delay before the audio starts, with silence and
        /// drop overlaps, so the audio keeps the file's timeline. Rejects gaps
        /// and delays that would require excessive padding.
        case followTimestamps
        /// The original pipeline: frames end to end, whatever their timestamps.
        case joinFrames
    }

    private let timestampHandling: TimestampHandling

    public init(timestampHandling: TimestampHandling = .followTimestamps) {
        self.timestampHandling = timestampHandling
        _ = Self.loggingConfigured
    }

    /// FFmpeg warns about recoverable stream details (e.g. trimming AAC
    /// priming samples); only errors are worth showing.
    private static let loggingConfigured: Void = {
        av_log_set_level(AV_LOG_ERROR)
    }()

    public func decodeAudio(at url: URL) throws -> DecodedAudio {
        try decodeAudio(at: url, read: MediaRead())
    }

    package func decodeAudio(at url: URL, read: MediaRead) throws -> DecodedAudio {
        var output = try decode(MediaInput(url: url, read: read), deliveringEvery: nil) { _ in }
        return DecodedAudio(samples: output.takeSamples(), timestampJumps: output.timestampJumps)
    }

    public func decodeStereoAudio(at url: URL) throws -> DecodedStereoAudio {
        var left: [Float] = []
        var right: [Float] = []
        let isStereo = try decodeStereoAudio(at: url) { chunk in
            left.append(contentsOf: chunk.left)
            right.append(contentsOf: chunk.right)
        }
        return DecodedStereoAudio(left: left, right: right, isStereo: isStereo)
    }

    /// Delivers both 16 kHz channels in chunks of about `chunkSize` frames.
    /// Returns whether the original stream had at least two channels.
    public func decodeStereoAudio(
        at url: URL,
        chunkSize: Int = Self.defaultChunkSize,
        consume: ((left: [Float], right: [Float])) throws -> Void
    ) throws -> Bool {
        try decodeStereoAudio(at: url, chunkSize: chunkSize, read: MediaRead(), requireStereo: false, consume: consume)
    }

    /// Spatial analysis has no use for mono audio. The public stereo decoder
    /// still delivers upmixed channels when explicitly requested.
    package func decodeStereoAudio(
        at url: URL, chunkSize: Int = Self.defaultChunkSize, read: MediaRead, requireStereo: Bool,
        consume: ((left: [Float], right: [Float])) throws -> Void
    ) throws -> Bool {
        try read.checkCancellation()
        let input = try MediaInput(url: url, read: read)
        let stereoChannelCount: Int32 = 2
        if requireStereo && input.channelCount < stereoChannelCount { return false }
        let packedChunkSize = min(max(chunkSize, 1), Int.max / Int(stereoChannelCount)) * Int(stereoChannelCount)
        _ = try decode(input, deliveringEvery: packedChunkSize, channelCount: stereoChannelCount) { samples in
            try read.checkCancellation()
            var left: [Float] = []
            var right: [Float] = []
            left.reserveCapacity(samples.count / Int(stereoChannelCount))
            right.reserveCapacity(samples.count / Int(stereoChannelCount))
            for index in stride(from: 0, to: samples.count, by: Int(stereoChannelCount)) {
                left.append(samples[index])
                right.append(samples[index + 1])
            }
            try consume((left, right))
        }
        try read.checkCancellation()
        return input.channelCount >= stereoChannelCount
    }

    /// Keep up to 110 MiB of samples in memory. For longer or unmeasured
    /// inputs spool s16 one minute at a time, up to 8 hours (about 879 MiB).
    package func prefetchAudio(
        at url: URL,
        memoryBudget: AudioTime = AudioTime(seconds: 30 * 60),
        storageBudget: AudioTime = AudioTime(seconds: 8 * 60 * 60),
        read: MediaRead = MediaRead()
    ) throws -> AudioPrefetch? {
        let input = try MediaInput(url: url, read: read)
        let duration = input.durationSeconds
        if let duration, duration > storageBudget.seconds { return nil }
        do {
            if let duration, duration <= memoryBudget.seconds {
                var output = try decode(input, deliveringEvery: nil, prefetchBudget: memoryBudget) { _ in }
                return .memory(DecodedAudio(samples: output.takeSamples(), timestampJumps: output.timestampJumps))
            }
            // Leave at least half the free space for the active job and other
            // apps. A concurrent write can still fail and discard this prefetch.
            let volume = try FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            guard let freeBytes = volume.volumeAvailableCapacity else { return nil }
            let sampleLimit = min(storageBudget.samples, freeBytes / 2 / MemoryLayout<Int16>.stride)
            if let duration, duration > AudioTime(samples: sampleLimit).seconds { return nil }
            var writer = try AudioPrefetch.DiskWriter(sampleLimit: sampleLimit)
            // Also cap each chunk before the resampler fills timestamp gaps.
            let chunkLimit = AudioTime(samples: Self.defaultChunkSize * 2)
            let output = try decode(input, deliveringEvery: Self.defaultChunkSize, prefetchBudget: chunkLimit) { samples in
                try writer.append(samples, read: read)
            }
            try read.checkCancellation()
            return .file(writer.file, sampleCount: writer.sampleCount, timestampJumps: output.timestampJumps)
        } catch is AudioResampler.SampleLimitExceeded {
            return nil
        } catch MediaDecodingError.unsafeAudioTimestamp {
            return nil
        }
    }

    /// The same samples as `decodeAudio(at:)`, handed over in pieces of
    /// about `chunkSize` as they are decoded, so a long film never has to fit
    /// in memory at once. Returns the timestamp jumps.
    @discardableResult
    public func decodeAudio(
        at url: URL,
        chunkSize: Int = Self.defaultChunkSize,
        consume: ([Float]) throws -> Void
    ) throws -> [AudioTimestampJump] {
        try decodeAudio(at: url, chunkSize: chunkSize, read: MediaRead(), consume: consume)
    }

    @discardableResult
    package func decodeAudio(
        at url: URL,
        chunkSize: Int = Self.defaultChunkSize,
        read: MediaRead,
        consume: ([Float]) throws -> Void
    ) throws -> [AudioTimestampJump] {
        try decode(MediaInput(url: url, read: read), deliveringEvery: max(chunkSize, 1), consume: consume).timestampJumps
    }

    /// The requested slice on the same timeline as a whole-file decode.
    package func decodeAudio(at url: URL, in range: Range<AudioTime>, read: MediaRead = MediaRead()) throws -> [Float] {
        try read.checkCancellation()
        let start = max(range.lowerBound, .zero)
        guard start < range.upperBound else { return [] }
        let samples = start.samples..<range.upperBound.samples
        let input = try MediaInput(url: url, read: read)
        if timestampHandling == .followTimestamps, start > Self.seekPreroll {
            if let slice = try? decodeAfterSeeking(input, range: samples), !slice.isEmpty {
                try read.checkCancellation()
                return slice
            }
            try read.checkCancellation()
            // A failed seek may have moved the demuxer. Reopen at the start.
            return try decodeRange(MediaInput(url: url, read: read), range: samples)
        }
        return try decodeRange(input, range: samples)
    }

    /// Start the codec and resampler before the requested audio, so neither
    /// their startup delay nor the demuxer's seek granularity clips the slice.
    private static let seekPreroll = AudioTime(seconds: 2)
    private static let minimumSeekPreroll = AudioTime(seconds: 0.25)
    /// Covers container rounding and the resampler's small delay, while a
    /// hole or overlap in the seek window triggers the sequential path.
    private static let seekClockTolerance = AudioTime(milliseconds: 20)
    private static let sampleTimeBase = AVRational(num: 1, den: Int32(AudioTime.sampleRate))

    private enum RangeSeekError: Error {
        case unreliableTimestamps
    }

    private func decodeAfterSeeking(_ input: MediaInput, range: Range<Int>) throws -> [Float] {
        // The full-file resampler starts at the first decoded frame's PTS.
        // Container start times and packet timestamps may include codec priming.
        var origin = AudioResampler.noTimestamp
        try readFrames(from: input) { frame in
            origin = frame.pointee.best_effort_timestamp
            return false
        }
        guard origin != AudioResampler.noTimestamp else { throw RangeSeekError.unreliableTimestamps }
        let leadingSamples = try input.leadingSampleCount(firstFrameAt: origin)
        let prerollStart = Int64(range.lowerBound - Self.seekPreroll.samples - leadingSamples)
        let distance = av_rescale_q(prerollStart, Self.sampleTimeBase, input.timeBase)
        let (target, overflow) = origin.addingReportingOverflow(distance)
        try input.read.checkCancellation()
        guard !overflow, distance >= 0,
              av_seek_frame(input.formatContext, input.audioStreamIndex, target, AVSEEK_FLAG_BACKWARD) >= 0 else {
            throw RangeSeekError.unreliableTimestamps
        }
        avcodec_flush_buffers(input.codecContext)
        return try decodeRange(input, range: range, seek: SeekOrigin(timestamp: origin, leadingSamples: leadingSamples))
    }

    /// The first decoded frame's timestamp and where it sits on the file's timeline.
    private struct SeekOrigin {
        let timestamp: Int64
        let leadingSamples: Int
    }

    private func decodeRange(_ input: MediaInput, range: Range<Int>, seek: SeekOrigin? = nil) throws -> [Float] {
        let resampler = AudioResampler(followsTimestamps: timestampHandling == .followTimestamps)
        // After a seek, positions already include the leading silence.
        var output = Output(resampler: resampler, timeBase: input.timeBase, padding: seek == nil ? padding(for: input) : nil)
        var firstFrame = true
        try readFrames(from: input) { frame in
            try output.appendLeadingSilence(before: frame, inPiecesOf: Self.defaultChunkSize) { output in
                output.discardSamples(before: range.lowerBound)
                return output.samples.count < range.count
            }
            guard output.samples.count < range.count else { return false }
            if let seek {
                let timestamp = frame.pointee.best_effort_timestamp
                let (relative, overflow) = timestamp.subtractingReportingOverflow(seek.timestamp)
                guard timestamp != AudioResampler.noTimestamp, !overflow, relative >= 0 else {
                    throw RangeSeekError.unreliableTimestamps
                }
                let position = seek.leadingSamples + Int(av_rescale_q(relative, input.timeBase, Self.sampleTimeBase))
                if firstFrame {
                    guard position >= 0, position <= range.lowerBound - Self.minimumSeekPreroll.samples else {
                        throw RangeSeekError.unreliableTimestamps
                    }
                    output.deliveredSampleCount = position
                    firstFrame = false
                } else {
                    let expected = output.deliveredSampleCount + output.samples.count
                    let tolerance = Self.seekClockTolerance.samples
                    guard position >= expected - tolerance, position <= expected + tolerance else {
                        throw RangeSeekError.unreliableTimestamps
                    }
                }
            }
            try output.append(frame, recordsJumps: false)
            output.discardSamples(before: range.lowerBound)
            return output.samples.count < range.count
        }
        if output.samples.count < range.count {
            try resampler.flush(into: &output.samples)
            output.discardSamples(before: range.lowerBound)
        }
        if output.samples.count > range.count {
            output.samples.removeLast(output.samples.count - range.count)
        }
        try input.read.checkCancellation()
        return output.samples
    }

    /// One minute of audio.
    public static let defaultChunkSize = 60 * AudioTime.sampleRate

    private func decode(
        _ input: MediaInput, deliveringEvery chunkSize: Int?, prefetchBudget: AudioTime? = nil,
        channelCount: Int32 = 1, consume: ([Float]) throws -> Void
    ) throws -> Output {
        let resampler = AudioResampler(
            followsTimestamps: timestampHandling == .followTimestamps, maximumSamples: prefetchBudget?.samples,
            channelCount: channelCount
        )
        var output = Output(resampler: resampler, timeBase: input.timeBase, padding: padding(for: input))
        func deliverFullPiece(of output: inout Output) throws {
            if let chunkSize, output.samples.count >= chunkSize {
                try consume(output.takeSamples())
            }
        }
        try readFrames(from: input) { frame in
            try output.appendLeadingSilence(before: frame, inPiecesOf: chunkSize ?? .max) { output in
                try deliverFullPiece(of: &output)
                return true
            }
            try output.append(frame, recordsJumps: channelCount == 1)
            try deliverFullPiece(of: &output)
            return true
        }
        try output.resampler.flush(into: &output.samples)
        if chunkSize != nil, !output.samples.isEmpty {
            try consume(output.takeSamples())
        }
        return output
    }

    /// The input whose leading silence the output gets; none when joining
    /// frames, which starts at the first one like the original.
    private func padding(for input: MediaInput) -> MediaInput? {
        timestampHandling == .followTimestamps ? input : nil
    }

    /// Visits decoded audio frames until EOF (including delayed frames) or
    /// until the caller has enough samples.
    private func readFrames(
        from input: MediaInput, consume: (UnsafeMutablePointer<AVFrame>) throws -> Bool
    ) throws {
        try input.read.checkCancellation()
        guard let packet = av_packet_alloc() else {
            throw MediaDecodingError.decodingFailed(FFmpegError(code: -ENOMEM))
        }
        var packetPointer: UnsafeMutablePointer<AVPacket>? = packet
        defer { av_packet_free(&packetPointer) }
        guard let frame = av_frame_alloc() else {
            throw MediaDecodingError.decodingFailed(FFmpegError(code: -ENOMEM))
        }
        var framePointer: UnsafeMutablePointer<AVFrame>? = frame
        defer { av_frame_free(&framePointer) }

        while try Self.didReadPacket(av_read_frame(input.formatContext, packet)) {
            defer { av_packet_unref(packet) }
            try input.read.checkCancellation()
            guard packet.pointee.stream_index == input.audioStreamIndex else {
                continue
            }
            if try !decode(packet, with: input.codecContext, frame: frame, consume: consume) {
                return
            }
        }

        try input.read.checkCancellation()
        // A nil packet drains the decoder's delayed frames.
        _ = try decode(nil, with: input.codecContext, frame: frame, consume: consume)
    }

    static func didReadPacket(_ status: Int32) throws(MediaDecodingError) -> Bool {
        if status == FFmpegError.endOfFile.code { return false }
        guard status >= 0 else {
            throw .decodingFailed(FFmpegError(code: status))
        }
        return true
    }

    /// What decoding has produced so far.
    private struct Output {
        let resampler: AudioResampler
        let timeBase: AVRational
        var samples: [Float] = []
        /// Samples already handed over and removed from `samples`.
        var deliveredSampleCount = 0
        var timestampJumps: [AudioTimestampJump] = []
        var timestampTracker = AudioTimestampTracker()
        /// Set until the leading silence has been added before the first frame.
        var padding: MediaInput?

        mutating func takeSamples() -> [Float] {
            deliveredSampleCount += samples.count
            defer { samples = [] }
            return samples
        }

        mutating func discardSamples(before position: Int) {
            let count = min(position - deliveredSampleCount, samples.count)
            guard count > 0 else { return }
            if count == samples.count {
                samples.removeAll(keepingCapacity: true)
            } else {
                samples.removeFirst(count)
            }
            deliveredSampleCount += count
        }

        mutating func append(_ frame: UnsafeMutablePointer<AVFrame>, recordsJumps: Bool = true) throws {
            let position = AudioTime(samples: deliveredSampleCount + samples.count)
            try resampler.resample(frame, timeBase: timeBase, into: &samples)
            let timestamp = frame.pointee.best_effort_timestamp
            if recordsJumps, timestamp != AudioResampler.noTimestamp, frame.pointee.sample_rate > 0 {
                let startSeconds = Double(timestamp) * av_q2d(timeBase)
                let durationSeconds = Double(frame.pointee.nb_samples) / Double(frame.pointee.sample_rate)
                if let jump = timestampTracker.jump(atFrameStartingAt: startSeconds, durationSeconds: durationSeconds),
                   let offset = Int(exactly: (jump * Double(AudioTime.sampleRate)).rounded(.toNearestOrEven)) {
                    timestampJumps.append(AudioTimestampJump(
                        position: position,
                        offset: AudioTime(samples: offset)
                    ))
                }
            }
        }

        /// Before the first frame, adds the silence `padding` calls for, filling
        /// `samples` to at most `pieceSize` at a time. `afterPiece` may take
        /// samples out, and returns `false` when no more are wanted.
        mutating func appendLeadingSilence(
            before frame: UnsafeMutablePointer<AVFrame>,
            inPiecesOf pieceSize: Int,
            afterPiece: (inout Output) throws -> Bool
        ) throws {
            guard let padding else { return }
            self.padding = nil
            let channelCount = resampler.channelCount
            let silence = try padding.leadingSampleCount(firstFrameAt: frame.pointee.best_effort_timestamp)
            try resampler.countSilence(silence)
            var remaining = silence * channelCount
            while remaining > 0 {
                try padding.read.checkCancellation()
                let count = min(remaining, max(pieceSize - samples.count, channelCount))
                if let limit = resampler.maximumSamples, count / channelCount > limit - samples.count / channelCount {
                    throw AudioResampler.SampleLimitExceeded.exceeded
                }
                samples.append(contentsOf: repeatElement(0, count: count))
                remaining -= count
                if try !afterPiece(&self) { return }
            }
        }
    }

    private func decode(
        _ packet: UnsafeMutablePointer<AVPacket>?,
        with codecContext: UnsafeMutablePointer<AVCodecContext>,
        frame: UnsafeMutablePointer<AVFrame>,
        consume: (UnsafeMutablePointer<AVFrame>) throws -> Bool
    ) throws -> Bool {
        let sendStatus = avcodec_send_packet(codecContext, packet)
        if sendStatus == FFmpegError.invalidData.code {
            return true
        }
        guard sendStatus >= 0 || sendStatus == FFmpegError.endOfFile.code else {
            throw MediaDecodingError.decodingFailed(FFmpegError(code: sendStatus))
        }

        while true {
            let receiveStatus = avcodec_receive_frame(codecContext, frame)
            if receiveStatus == FFmpegError.tryAgain.code || receiveStatus == FFmpegError.endOfFile.code {
                return true
            }
            if receiveStatus == FFmpegError.invalidData.code {
                continue
            }
            guard receiveStatus >= 0 else {
                throw MediaDecodingError.decodingFailed(FFmpegError(code: receiveStatus))
            }
            defer { av_frame_unref(frame) }
            if try !consume(frame) { return false }
        }
    }
}

/// An opened media file with a decoder for its first audio stream (PyAV's `audio=0`).
private final class MediaInput {
    let read: MediaRead
    let formatContext: UnsafeMutablePointer<AVFormatContext>
    let codecContext: UnsafeMutablePointer<AVCodecContext>
    let audioStreamIndex: Int32
    let channelCount: Int32
    /// The unit of the stream's packet and frame timestamps.
    let timeBase: AVRational
    private let streamStart: Int64
    private let streamDuration: Int64

    init(url: URL, read: MediaRead) throws {
        try read.checkCancellation()
        let (openStatus, formatContext) = read.openInput(path: url.path)
        guard openStatus >= 0, let formatContext else {
            try read.checkCancellation()
            throw MediaDecodingError.openFailed(url, FFmpegError(code: openStatus))
        }
        var openedFormatContext: UnsafeMutablePointer<AVFormatContext>? = formatContext

        do {
            try read.checkCancellation()
            let streamInfoStatus = avformat_find_stream_info(formatContext, nil)
            try read.checkCancellation()
            guard streamInfoStatus >= 0 else {
                throw MediaDecodingError.openFailed(url, FFmpegError(code: streamInfoStatus))
            }

            let streams = UnsafeBufferPointer(start: formatContext.pointee.streams, count: Int(formatContext.pointee.nb_streams))
            guard let audioStream = streams.lazy.compactMap({ $0 }).first(where: {
                $0.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
            }) else {
                throw MediaDecodingError.noAudioStream(url)
            }
            // Let the demuxer skip non-target packets before reading their payloads when it can.
            for case let stream? in streams where stream != audioStream {
                stream.pointee.discard = AVDISCARD_ALL
            }

            self.codecContext = try Self.openDecoder(for: audioStream.pointee.codecpar)
            self.read = read
            self.formatContext = formatContext
            self.audioStreamIndex = audioStream.pointee.index
            self.channelCount = audioStream.pointee.codecpar.pointee.ch_layout.nb_channels
            self.timeBase = audioStream.pointee.time_base
            self.streamStart = audioStream.pointee.start_time
            self.streamDuration = audioStream.pointee.duration
        } catch {
            avformat_close_input(&openedFormatContext)
            throw error
        }
    }

    /// The samples of silence between the file's start, where players put
    /// time zero, and the audio. The stream's start is used rather than the
    /// first frame's timestamp, which codec delay can push later (WMA by
    /// 92 ms), unless that frame is late enough to be a hole. Throws for a
    /// delay longer than the padding allowed in one decode.
    func leadingSampleCount(firstFrameAt timestamp: Int64) throws(MediaDecodingError) -> Int {
        let noTimestamp = AudioResampler.noTimestamp
        let fileStart = formatContext.pointee.start_time
        guard fileStart != noTimestamp else { return 0 }
        let containerTimeBase = AVRational(num: 1, den: AV_TIME_BASE)
        let frameStart = timestamp == noTimestamp ? nil : av_rescale_q(timestamp, timeBase, containerTimeBase)
        var audioStart = streamStart == noTimestamp ? nil : av_rescale_q(streamStart, timeBase, containerTimeBase)
        if let frameStart {
            let hole = Int64(AudioTimestampTracker.minimumJumpSeconds * Double(AV_TIME_BASE))
            // A difference too large for `Int64` is a hole if the frame is the later one.
            let isHole = audioStart.map { start in
                let (lateness, overflow) = frameStart.subtractingReportingOverflow(start)
                return overflow ? frameStart > start : lateness > hole
            }
            if isHole ?? true {
                audioStart = frameStart
            }
        }
        guard let audioStart, audioStart > fileStart else { return 0 }
        let (delay, overflow) = audioStart.subtractingReportingOverflow(fileStart)
        let sampleTimeBase = AVRational(num: 1, den: Int32(AudioTime.sampleRate))
        let limit = av_rescale_q(AudioResampler.maximumTotalGapSamples, sampleTimeBase, containerTimeBase)
        guard !overflow, delay <= limit else { throw .unsafeAudioTimestamp }
        return Int(av_rescale_q(delay, containerTimeBase, sampleTimeBase))
    }

    var durationSeconds: Double? {
        if streamDuration > 0 {
            // The decode itself rejects a delay too long to pad.
            let delay = AudioTime(samples: (try? leadingSampleCount(firstFrameAt: AudioResampler.noTimestamp)) ?? 0)
            return delay.seconds + Double(streamDuration) * av_q2d(timeBase)
        }
        let containerDuration = formatContext.pointee.duration
        return containerDuration > 0 ? Double(containerDuration) / Double(AV_TIME_BASE) : nil
    }

    deinit {
        var codecContext: UnsafeMutablePointer<AVCodecContext>? = codecContext
        avcodec_free_context(&codecContext)
        var formatContext: UnsafeMutablePointer<AVFormatContext>? = formatContext
        withExtendedLifetime(read) { avformat_close_input(&formatContext) }
    }

    private static func openDecoder(
        for parameters: UnsafeMutablePointer<AVCodecParameters>
    ) throws(MediaDecodingError) -> UnsafeMutablePointer<AVCodecContext> {
        guard let decoder = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw .decoderUnavailable(codecName: String(cString: avcodec_get_name(parameters.pointee.codec_id)))
        }
        guard let context = avcodec_alloc_context3(decoder) else {
            throw .decoderSetupFailed(FFmpegError(code: -ENOMEM))
        }
        var status = avcodec_parameters_to_context(context, parameters)
        if status >= 0 {
            status = avcodec_open2(context, decoder, nil)
        }
        guard status >= 0 else {
            var failedContext: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&failedContext)
            throw .decoderSetupFailed(FFmpegError(code: status))
        }
        return context
    }
}
