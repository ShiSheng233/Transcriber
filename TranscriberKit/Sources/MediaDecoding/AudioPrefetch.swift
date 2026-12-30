import Accelerate
import Darwin
import Foundation
import TranscriberCore

/// A single waiting file. Long recordings stay on disk as signed 16-bit PCM
/// until the pipeline needs its contiguous Float array.
package enum AudioPrefetch: Sendable {
    case memory(DecodedAudio)
    case file(FileHandle, sampleCount: Int, timestampJumps: [AudioTimestampJump])

    struct DiskWriter {
        let file: FileHandle
        private(set) var sampleCount = 0
        private let sampleLimit: Int
        private var scaled: [Float] = []
        private var packed: [Int16] = []

        init(sampleLimit: Int) throws {
            self.sampleLimit = sampleLimit
            file = try AudioPrefetch.temporaryFile()
        }

        mutating func append(_ samples: [Float], read: MediaRead) throws {
            try read.checkCancellation()
            guard !samples.isEmpty else { return }
            guard samples.count <= sampleLimit - sampleCount else {
                throw AudioResampler.SampleLimitExceeded.exceeded
            }
            if packed.count < samples.count {
                scaled = Array(repeating: 0, count: samples.count)
                packed = Array(repeating: 0, count: samples.count)
            }
            // The decoder produces s16 / 2^15 or silence. Undoing that scaling
            // is exact for every s16 value, including -32768.
            var scale = 1 / AudioResampler.int16ToFloatScale
            let length = vDSP_Length(samples.count)
            vDSP_vsmul(samples, 1, &scale, &scaled, 1, length)
            vDSP_vfix16(scaled, 1, &packed, 1, length)
            try read.checkCancellation()
            try packed.prefix(samples.count).withUnsafeBytes { try file.write(contentsOf: $0) }
            sampleCount += samples.count
        }
    }

    static func temporaryFile() throws -> FileHandle {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // Unlink before writing. Cancellation, errors and process exit all free
        // the storage as soon as the last descriptor closes.
        try FileManager.default.removeItem(at: url)
        return handle
    }

    /// Reuse a single PCM chunk and expand it directly into the final array.
    /// Positional reads leave the file handle's cursor untouched.
    package func decodedAudio() async throws -> DecodedAudio {
        try Task.checkCancellation()
        switch self {
        case .memory(let audio):
            return audio
        case .file(let file, let sampleCount, let jumps):
            let samples = try await MediaRead.run { read in
                var packed = [Int16](repeating: 0, count: min(sampleCount, MediaDecoder.defaultChunkSize))
                return try [Float](unsafeUninitializedCapacity: sampleCount) { buffer, initialized in
                    guard let destination = buffer.baseAddress else { return }
                    while initialized < sampleCount {
                        let count = min(packed.count, sampleCount - initialized)
                        let startByte = initialized * MemoryLayout<Int16>.stride
                        let byteCount = count * MemoryLayout<Int16>.stride
                        try packed.withUnsafeMutableBytes { bytes in
                            guard let base = bytes.baseAddress else { throw CocoaError(.fileReadUnknown) }
                            var offset = 0
                            while offset < byteCount {
                                try read.checkCancellation()
                                let n = pread(file.fileDescriptor, base.advanced(by: offset), byteCount - offset, off_t(startByte + offset))
                                if n < 0 && errno == EINTR { continue }
                                guard n > 0 else { throw CocoaError(.fileReadUnknown) }
                                offset += n
                            }
                        }
                        try read.checkCancellation()
                        AudioResampler.normalize(packed, count: count, into: destination.advanced(by: initialized))
                        initialized += count
                    }
                }
            }
            return DecodedAudio(samples: samples, timestampJumps: jumps)
        }
    }
}
