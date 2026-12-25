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
        /// drop overlaps, so the audio keeps the file's timeline. Identical to
        /// `joinFrames` for files whose audio starts with the file and has no holes.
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
        try Task.checkCancellation()
        var output = try decode(MediaInput(url: url), deliveringEvery: nil) { _ in }
        return DecodedAudio(samples: output.takeSamples(), timestampJumps: output.timestampJumps)
    }

    /// Keep up to 110 MiB of samples in memory. For longer or unmeasured
    /// inputs spool one minute at a time, with a ceiling of 1.72 GiB on disk.
    package func prefetchAudio(
        at url: URL,
        memoryBudget: AudioTime = AudioTime(seconds: 30 * 60),
        storageBudget: AudioTime = AudioTime(seconds: 8 * 60 * 60)
    ) throws -> AudioPrefetch? {
        try Task.checkCancellation()
        let input = try MediaInput(url: url)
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
            let sampleLimit = min(storageBudget.samples, freeBytes / 2 / MemoryLayout<Float>.stride)
            if let duration, duration > AudioTime(samples: sampleLimit).seconds { return nil }
            let file = try AudioPrefetch.temporaryFile()
            var sampleCount = 0
            // Also cap each chunk before the resampler fills timestamp gaps.
            let chunkLimit = AudioTime(samples: Self.defaultChunkSize * 2)
            let output = try decode(input, deliveringEvery: Self.defaultChunkSize, prefetchBudget: chunkLimit) { samples in
                guard samples.count <= sampleLimit - sampleCount else {
                    throw AudioResampler.SampleLimitExceeded.exceeded
                }
                try Task.checkCancellation()
                try samples.withUnsafeBytes { try file.write(contentsOf: $0) }
                sampleCount += samples.count
            }
            return .file(file, sampleCount: sampleCount, timestampJumps: output.timestampJumps)
        } catch is AudioResampler.SampleLimitExceeded {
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
        try Task.checkCancellation()
        return try decode(MediaInput(url: url), deliveringEvery: max(chunkSize, 1), consume: consume).timestampJumps
    }

    /// The requested slice on the same timeline as a whole-file decode.
    package func decodeAudio(at url: URL, in range: Range<AudioTime>) throws -> [Float] {
        try Task.checkCancellation()
        let start = max(range.lowerBound, .zero)
        guard start < range.upperBound else { return [] }
        let samples = start.samples..<range.upperBound.samples
        let input = try MediaInput(url: url)
        if timestampHandling == .followTimestamps, start > Self.seekPreroll {
            if let slice = try? decodeAfterSeeking(input, range: samples), !slice.isEmpty {
                try Task.checkCancellation()
                return slice
            }
            try Task.checkCancellation()
            // A failed seek may have moved the demuxer. Reopen at the start.
            return try decodeRange(MediaInput(url: url), range: samples)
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
        let leadingSamples = input.leadingSampleCount(firstFrameAt: origin)
        let prerollStart = Int64(range.lowerBound - Self.seekPreroll.samples - leadingSamples)
        let distance = av_rescale_q(prerollStart, Self.sampleTimeBase, input.timeBase)
        let (target, overflow) = origin.addingReportingOverflow(distance)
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
        try Task.checkCancellation()
        return output.samples
    }

    /// One minute of audio.
    public static let defaultChunkSize = 60 * AudioTime.sampleRate

    private func decode(
        _ input: MediaInput, deliveringEvery chunkSize: Int?, prefetchBudget: AudioTime? = nil, consume: ([Float]) throws -> Void
    ) throws -> Output {
        let resampler = AudioResampler(followsTimestamps: timestampHandling == .followTimestamps, maximumSamples: prefetchBudget?.samples)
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
            try output.append(frame)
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
        try Task.checkCancellation()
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

        while av_read_frame(input.formatContext, packet) >= 0 {
            defer { av_packet_unref(packet) }
            try Task.checkCancellation()
            guard packet.pointee.stream_index == input.audioStreamIndex else {
                continue
            }
            if try !decode(packet, with: input.codecContext, frame: frame, consume: consume) {
                return
            }
        }

        // A nil packet drains the decoder's delayed frames.
        _ = try decode(nil, with: input.codecContext, frame: frame, consume: consume)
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
            let timestamp = frame.pointee.best_effort_timestamp
            if recordsJumps, timestamp != AudioResampler.noTimestamp, frame.pointee.sample_rate > 0 {
                let startSeconds = Double(timestamp) * av_q2d(timeBase)
                let durationSeconds = Double(frame.pointee.nb_samples) / Double(frame.pointee.sample_rate)
                if let jump = timestampTracker.jump(atFrameStartingAt: startSeconds, durationSeconds: durationSeconds) {
                    // Reject oversized holes before libswresample injects silence.
                    if let limit = resampler.maximumSamples,
                       jump > AudioTime(samples: limit - samples.count).seconds {
                        throw AudioResampler.SampleLimitExceeded.exceeded
                    }
                    timestampJumps.append(AudioTimestampJump(
                        position: AudioTime(samples: deliveredSampleCount + samples.count),
                        offset: AudioTime(seconds: jump)
                    ))
                }
            }
            try resampler.resample(frame, timeBase: timeBase, into: &samples)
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
            var remaining = padding.leadingSampleCount(firstFrameAt: frame.pointee.best_effort_timestamp)
            while remaining > 0 {
                try Task.checkCancellation()
                let count = min(remaining, max(pieceSize - samples.count, 1))
                if let limit = resampler.maximumSamples, count > limit - samples.count {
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
    let formatContext: UnsafeMutablePointer<AVFormatContext>
    let codecContext: UnsafeMutablePointer<AVCodecContext>
    let audioStreamIndex: Int32
    /// The unit of the stream's packet and frame timestamps.
    let timeBase: AVRational
    private let streamStart: Int64
    private let streamDuration: Int64

    init(url: URL) throws(MediaDecodingError) {
        var formatContext: UnsafeMutablePointer<AVFormatContext>?
        let openStatus = avformat_open_input(&formatContext, url.path, nil, nil)
        guard openStatus >= 0, let formatContext else {
            throw .openFailed(url, FFmpegError(code: openStatus))
        }
        var openedFormatContext: UnsafeMutablePointer<AVFormatContext>? = formatContext

        let streamInfoStatus = avformat_find_stream_info(formatContext, nil)
        guard streamInfoStatus >= 0 else {
            avformat_close_input(&openedFormatContext)
            throw .openFailed(url, FFmpegError(code: streamInfoStatus))
        }

        let streams = UnsafeBufferPointer(start: formatContext.pointee.streams, count: Int(formatContext.pointee.nb_streams))
        guard let audioStream = streams.lazy.compactMap({ $0 }).first(where: {
            $0.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
        }) else {
            avformat_close_input(&openedFormatContext)
            throw .noAudioStream(url)
        }
        // Let the demuxer skip non-target packets before reading their payloads when it can.
        for case let stream? in streams where stream != audioStream {
            stream.pointee.discard = AVDISCARD_ALL
        }

        do {
            self.codecContext = try Self.openDecoder(for: audioStream.pointee.codecpar)
        } catch {
            avformat_close_input(&openedFormatContext)
            throw error
        }
        self.formatContext = formatContext
        self.audioStreamIndex = audioStream.pointee.index
        self.timeBase = audioStream.pointee.time_base
        self.streamStart = audioStream.pointee.start_time
        self.streamDuration = audioStream.pointee.duration
    }

    /// The samples of silence between the file's start, where players put
    /// time zero, and the audio. The stream's start is used rather than the
    /// first frame's timestamp, which codec delay can push later (WMA by
    /// 92 ms), unless that frame is late enough to be a hole.
    func leadingSampleCount(firstFrameAt timestamp: Int64) -> Int {
        let noTimestamp = AudioResampler.noTimestamp
        let fileStart = formatContext.pointee.start_time
        guard fileStart != noTimestamp else { return 0 }
        let containerTimeBase = AVRational(num: 1, den: AV_TIME_BASE)
        let frameStart = timestamp == noTimestamp ? nil : av_rescale_q(timestamp, timeBase, containerTimeBase)
        var audioStart = streamStart == noTimestamp ? nil : av_rescale_q(streamStart, timeBase, containerTimeBase)
        if let frameStart {
            let hole = Int64(AudioTimestampTracker.minimumJumpSeconds * Double(AV_TIME_BASE))
            if audioStart.map({ frameStart - $0 > hole }) ?? true {
                audioStart = frameStart
            }
        }
        guard let audioStart, audioStart > fileStart else { return 0 }
        return Int(av_rescale_q(audioStart - fileStart, containerTimeBase, AVRational(num: 1, den: Int32(AudioTime.sampleRate))))
    }

    var durationSeconds: Double? {
        if streamDuration > 0 {
            let delay = AudioTime(samples: leadingSampleCount(firstFrameAt: AudioResampler.noTimestamp))
            return delay.seconds + Double(streamDuration) * av_q2d(timeBase)
        }
        let containerDuration = formatContext.pointee.duration
        return containerDuration > 0 ? Double(containerDuration) / Double(AV_TIME_BASE) : nil
    }

    deinit {
        var codecContext: UnsafeMutablePointer<AVCodecContext>? = codecContext
        avcodec_free_context(&codecContext)
        var formatContext: UnsafeMutablePointer<AVFormatContext>? = formatContext
        avformat_close_input(&formatContext)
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
