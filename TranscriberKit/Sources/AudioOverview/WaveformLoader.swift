import Foundation
import MediaDecoding
import TranscriberCore

/// Finds a media file's waveform, and its spectrogram when asked: in
/// memory, in the disk cache (the waveform written when the file was
/// transcribed), or by decoding the file, without keeping the decoded
/// audio. One decode makes both when both are missing. Keeps the most
/// recent ones in memory.
public actor WaveformLoader {
    /// Waveforms kept in memory; each is about 3 MB per hour of audio.
    private static let memoryCapacity = 8
    /// Spectrograms kept in memory; each is about 23 MB per hour of audio.
    private static let spectrogramMemoryCapacity = 2

    private let decoder = MediaDecoder()
    private let diskCache: WaveformCache?
    private var memory = RecentMedia<Waveform>(capacity: WaveformLoader.memoryCapacity)
    private var spectrograms = RecentMedia<Spectrogram>(capacity: WaveformLoader.spectrogramMemoryCapacity)

    public init(diskCache: WaveformCache? = nil) {
        self.diskCache = diskCache
    }

    /// With `includingSpectrogram`, a decode this needs also makes the
    /// spectrogram, so a later `spectrogram(for:)` finds it.
    public func waveform(for url: URL, includingSpectrogram: Bool = false) async throws -> Waveform {
        let version = try await MediaRead.run { _ in MediaFileVersion(of: url) }
        if let cached = memory.value(for: version) { return cached }
        if let diskCache, let version,
           let cached = try await MediaRead.run({ _ in diskCache.waveform(for: url, version: version) }) {
            memory.remember(cached, for: version)
            return cached
        }
        let needsSpectrogram = includingSpectrogram ? try await cachedSpectrogram(for: url, version: version) == nil : false
        return try await decode(url, version: version, includingSpectrogram: needsSpectrogram).waveform
    }

    /// Stops early, throwing `CancellationError`, once the task is cancelled.
    public func spectrogram(for url: URL) async throws -> Spectrogram {
        let version = try await MediaRead.run { _ in MediaFileVersion(of: url) }
        if let cached = try await cachedSpectrogram(for: url, version: version) {
            return cached
        }
        // Always made when asked for; nil would mean the builder was never created.
        guard let spectrogram = try await decode(url, version: version, includingSpectrogram: true).spectrogram else {
            throw SpectrogramError.transformUnavailable
        }
        return spectrogram
    }

    private func cachedSpectrogram(for url: URL, version: MediaFileVersion?) async throws -> Spectrogram? {
        if let cached = spectrograms.value(for: version) { return cached }
        guard let diskCache, let version,
              let cached = try await MediaRead.run({ _ in diskCache.spectrogram(for: url, version: version) }) else { return nil }
        spectrograms.remember(cached, for: version)
        return cached
    }

    /// Summarized as it is decoded: a film's samples never sit in memory at once.
    private func decode(
        _ url: URL, version: MediaFileVersion?, includingSpectrogram: Bool
    ) async throws -> (waveform: Waveform, spectrogram: Spectrogram?) {
        let (waveform, spectrogram) = try await MediaRead.run(for: url, priority: .analysis) { [decoder, diskCache] read in
            var builder = Waveform.Builder()
            var spectrogramBuilder = includingSpectrogram ? try Spectrogram.Builder() : nil
            try decoder.decodeAudio(at: url, read: read) { samples in
                builder.append(samples)
                try spectrogramBuilder?.append(samples)
            }
            let waveform = builder.finish()
            let spectrogram = spectrogramBuilder?.finish()
            try read.checkCancellation()
            if let version {
                diskCache?.store(waveform, for: url, version: version)
                if let spectrogram {
                    try read.checkCancellation()
                    diskCache?.store(spectrogram, for: url, version: version)
                }
                guard MediaFileVersion(of: url) == version else { throw MediaCacheFiles.ReadError.sourceChanged }
            }
            return (waveform, spectrogram)
        }
        memory.remember(waveform, for: version)
        if let spectrogram {
            spectrograms.remember(spectrogram, for: version)
        }
        return (waveform, spectrogram)
    }
}
