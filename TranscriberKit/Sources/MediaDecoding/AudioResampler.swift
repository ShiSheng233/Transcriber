import Accelerate
import libavutil
import libswresample

/// Converts decoded frames to 16 kHz packed signed 16-bit samples with
/// libswresample's default options, like PyAV's `AudioResampler(format="s16",
/// layout="mono", rate=16000)` in the original, then to `Float` / 32768.
///
/// When following timestamps it also works like FFmpeg's
/// `aresample=async=1`: a frame that starts more than 0.1 s after the
/// previous one ended gets silence before it, and one that starts that much
/// earlier loses the overlap. Smaller differences are left alone, so audio
/// without holes comes out sample for sample the same.
final class AudioResampler {
    static let outputSampleRate: Int32 = 16_000
    static let int16ToFloatScale: Float = 1 / 32_768
    /// `aresample`'s `async=1`: fill and trim only, never stretch.
    private static let fillAndTrimOnly = 1.0
    private static let maximumGapSeconds: Int64 = 30
    static let maximumTotalGapSamples: Int64 = 5 * 60 * Int64(outputSampleRate)
    private static let gapInputByteBudget: Int64 = 16 * 1_024 * 1_024
    private static let maximumInternalSampleBytes = Int64(MemoryLayout<Double>.stride)

    private let followsTimestamps: Bool
    let channelCount: Int
    let maximumSamples: Int?
    private var context: OpaquePointer?
    private var inputFormat: InputFormat?
    private var hasTimestamp = false
    private var pendingTrimUpperBound: Int64 = 0
    private var totalGapSamples: Int64 = 0
    private var resampledInt16: [Int16] = []
    private var resampledFloat: [Float] = []

    init(followsTimestamps: Bool, maximumSamples: Int? = nil, channelCount: Int32 = 1) {
        self.followsTimestamps = followsTimestamps
        self.maximumSamples = maximumSamples
        self.channelCount = Int(channelCount)
    }

    deinit {
        swr_free(&context)
    }

    /// Appends the resampled frame to `output`.
    /// - Parameter timeBase: the unit of the frame's timestamp.
    func resample(
        _ frame: UnsafeMutablePointer<AVFrame>,
        timeBase: AVRational,
        into output: inout [Float]
    ) throws {
        let format = InputFormat(frame)
        if format != inputFormat {
            // Mid-stream format change: drain the old converter, start a new one.
            try flush(into: &output)
            try configure(for: frame)
            inputFormat = format
            hasTimestamp = false
            pendingTrimUpperBound = 0
        }
        let timestamp = frame.pointee.best_effort_timestamp
        if followsTimestamps, timestamp != Self.noTimestamp {
            try followTimestamp(timestamp, timeBase: timeBase, format: format, outputCount: output.count)
        }
        let input = UnsafeRawPointer(frame.pointee.extended_data)?.assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
        try convert(input: input, inputSampleCount: frame.pointee.nb_samples, into: &output)
    }

    private func followTimestamp(
        _ timestamp: Int64, timeBase: AVRational, format: InputFormat, outputCount: Int
    ) throws {
        let inputRate = Int64(format.sampleRate)
        let outputRate = Int64(Self.outputSampleRate)
        let clockRate = inputRate * outputRate
        let (numerator, overflow) = clockRate.multipliedReportingOverflow(by: Int64(timeBase.num))
        guard !overflow else { throw MediaDecodingError.unsafeAudioTimestamp }
        let pts = av_rescale(timestamp, numerator, Int64(timeBase.den))
        // Leave room for FFmpeg's signed timestamp and delay arithmetic.
        let clockLimit = Int64.max / 4
        guard (-clockLimit...clockLimit).contains(pts) else { throw MediaDecodingError.unsafeAudioTimestamp }

        let bufferedBefore = swr_get_delay(context, clockRate)
        let outputTimestamp = swr_next_pts(context, Self.noTimestamp)
        if hasTimestamp {
            let delta = pts - bufferedBefore - outputTimestamp
            let inputGapLimit = min(
                Self.maximumGapSeconds * inputRate,
                Self.gapInputByteBudget / (Int64(format.channelCount) * Self.maximumInternalSampleBytes)
            )
            // swr_next_pts adds the still-pending trim before deciding how much to inject.
            let (maximumDelta, overflow) = delta.addingReportingOverflow(pendingTrimUpperBound * inputRate)
            guard !overflow, maximumDelta <= inputGapLimit * outputRate,
                  delta >= -Int64(Int32.max) * inputRate else {
                throw MediaDecodingError.unsafeAudioTimestamp
            }
            let gapSamples = max(maximumDelta, 0) / inputRate
            if let maximumSamples, gapSamples > maximumSamples - outputCount {
                throw SampleLimitExceeded.exceeded
            }
            pendingTrimUpperBound = max(pendingTrimUpperBound, -delta / inputRate)
        }
        _ = swr_next_pts(context, pts)
        hasTimestamp = true

        let delayChange = swr_get_delay(context, clockRate) - bufferedBefore
        if delayChange < 0 {
            accountForTrimmedSamples(-delayChange, inputRate: inputRate)
        } else if delayChange > 0 {
            try countSilence(Int((delayChange + inputRate - 1) / inputRate))
        }
    }

    /// Counts padding toward the limit for one decode, including silence the
    /// caller adds ahead of the first frame.
    func countSilence(_ sampleCount: Int) throws(MediaDecodingError) {
        totalGapSamples += Int64(sampleCount)
        guard totalGapSamples <= Self.maximumTotalGapSamples else { throw .unsafeAudioTimestamp }
    }

    private func accountForTrimmedSamples(_ consumedTicks: Int64, inputRate: Int64) {
        // FFmpeg rounds each delay reading to clock ticks, so round back to whole output samples.
        let trimmed = av_rescale(max(consumedTicks, 0), 1, inputRate)
        pendingTrimUpperBound = max(pendingTrimUpperBound - trimmed, 0)
    }

    /// Emits the samples still buffered inside the converter.
    func flush(into output: inout [Float]) throws {
        guard context != nil else {
            return
        }
        try convert(input: nil, inputSampleCount: 0, into: &output)
    }

    private func configure(for frame: UnsafeMutablePointer<AVFrame>) throws(MediaDecodingError) {
        swr_free(&context)
        var inputLayout = AVChannelLayout()
        if frame.pointee.ch_layout.order == AV_CHANNEL_ORDER_UNSPEC {
            av_channel_layout_default(&inputLayout, frame.pointee.ch_layout.nb_channels)
        } else {
            av_channel_layout_copy(&inputLayout, &frame.pointee.ch_layout)
        }
        defer { av_channel_layout_uninit(&inputLayout) }
        var outputLayout = AVChannelLayout()
        av_channel_layout_default(&outputLayout, Int32(channelCount))
        defer { av_channel_layout_uninit(&outputLayout) }

        var status = swr_alloc_set_opts2(
            &context,
            &outputLayout, AV_SAMPLE_FMT_S16, Self.outputSampleRate,
            &inputLayout, AVSampleFormat(frame.pointee.format), frame.pointee.sample_rate,
            0, nil
        )
        if status >= 0, followsTimestamps {
            status = av_opt_set_double(UnsafeMutableRawPointer(context), "async", Self.fillAndTrimOnly, 0)
        }
        if status >= 0 {
            status = swr_init(context)
        }
        guard status >= 0 else {
            throw .resamplerSetupFailed(FFmpegError(code: status))
        }
    }

    private func convert(
        input: UnsafePointer<UnsafePointer<UInt8>?>?,
        inputSampleCount: Int32,
        into output: inout [Float]
    ) throws {
        while true {
            let available = max(swr_get_out_samples(context, inputSampleCount), 1)
            let capacity = maximumSamples.map { Int32(min(Int(available), $0 - output.count / channelCount + 1)) } ?? available
            let packedCapacity = Int(capacity) * channelCount
            if resampledInt16.count < packedCapacity {
                resampledInt16.append(contentsOf: repeatElement(0, count: packedCapacity - resampledInt16.count))
            }
            let tracksTrim = pendingTrimUpperBound > 0
            let inputRate = Int64(inputFormat?.sampleRate ?? 0)
            let clockRate = inputRate * Int64(Self.outputSampleRate)
            let bufferedBefore = tracksTrim ? swr_get_delay(context, clockRate) : 0
            let produced = resampledInt16.withUnsafeMutableBytes { buffer in
                var plane = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return swr_convert(context, &plane, capacity, input, inputSampleCount)
            }
            guard produced >= 0 else {
                throw MediaDecodingError.decodingFailed(FFmpegError(code: produced))
            }
            if produced > 0 {
                pendingTrimUpperBound = 0
            } else if tracksTrim {
                // Input neither emitted nor still buffered was consumed by FFmpeg's pending trim.
                let consumed = bufferedBefore + Int64(inputSampleCount) * Int64(Self.outputSampleRate)
                    - swr_get_delay(context, clockRate)
                accountForTrimmedSamples(consumed, inputRate: inputRate)
            }
            if let maximumSamples, Int(produced) > maximumSamples - output.count / channelCount {
                throw SampleLimitExceeded.exceeded
            }
            if produced > 0 {
                appendConvertedSamples(Int(produced) * channelCount, to: &output)
            }
            // With input, one call converts everything; when flushing, repeat until drained.
            if input != nil || produced == 0 {
                return
            }
        }
    }

    private func appendConvertedSamples(_ count: Int, to output: inout [Float]) {
        if resampledFloat.count < count {
            resampledFloat.append(contentsOf: repeatElement(0, count: count - resampledFloat.count))
        }
        resampledFloat.withUnsafeMutableBufferPointer { buffer in
            guard let destination = buffer.baseAddress else {
                preconditionFailure("The conversion buffer has space for \(count) samples")
            }
            Self.normalize(resampledInt16, count: count, into: destination)
            output.append(contentsOf: UnsafeBufferPointer(start: destination, count: count))
        }
    }

    /// Identical normalization for freshly decoded and prefetched s16 samples.
    static func normalize(_ samples: [Int16], count: Int, into destination: UnsafeMutablePointer<Float>) {
        let length = vDSP_Length(count)
        var scale = int16ToFloatScale
        vDSP_vflt16(samples, 1, destination, 1, length)
        vDSP_vsmul(destination, 1, &scale, destination, 1, length)
    }

    enum SampleLimitExceeded: Error {
        case exceeded
    }

    /// `AV_NOPTS_VALUE`, which Swift cannot import.
    static let noTimestamp = Int64.min

    private struct InputFormat: Equatable {
        let sampleFormat: Int32
        let sampleRate: Int32
        let channelCount: Int32
        let channelOrder: UInt32
        let channelMask: UInt64

        init(_ frame: UnsafeMutablePointer<AVFrame>) {
            sampleFormat = frame.pointee.format
            sampleRate = frame.pointee.sample_rate
            channelCount = frame.pointee.ch_layout.nb_channels
            channelOrder = frame.pointee.ch_layout.order.rawValue
            channelMask = frame.pointee.ch_layout.order == AV_CHANNEL_ORDER_NATIVE ? frame.pointee.ch_layout.u.mask : 0
        }
    }
}
