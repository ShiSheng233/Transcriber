import Darwin
import Foundation
import TranscriberCore

/// A single waiting file. Long recordings stay on disk until the pipeline
/// needs its contiguous sample array.
package enum AudioPrefetch: Sendable {
    case memory(DecodedAudio)
    case file(FileHandle, sampleCount: Int, timestampJumps: [AudioTimestampJump])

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

    /// Read directly into the final array, off the queue actor. Positional
    /// reads leave the file handle's cursor untouched.
    package func decodedAudio() async throws -> DecodedAudio {
        try Task.checkCancellation()
        switch self {
        case .memory(let audio):
            return audio
        case .file(let file, let sampleCount, let jumps):
            let samples = try await MediaRead.run { read in
                try [Float](unsafeUninitializedCapacity: sampleCount) { buffer, initialized in
                    let bytes = UnsafeMutableRawBufferPointer(buffer)
                    guard let base = bytes.baseAddress else { return }
                    let chunkBytes = MediaDecoder.defaultChunkSize * MemoryLayout<Float>.stride
                    var offset = 0
                    while offset < bytes.count {
                        try read.checkCancellation()
                        let count = min(chunkBytes, bytes.count - offset)
                        let bytesRead = pread(file.fileDescriptor, base.advanced(by: offset), count, off_t(offset))
                        guard bytesRead > 0 else { throw CocoaError(.fileReadUnknown) }
                        offset += bytesRead
                    }
                    initialized = sampleCount
                }
            }
            return DecodedAudio(samples: samples, timestampJumps: jumps)
        }
    }
}
