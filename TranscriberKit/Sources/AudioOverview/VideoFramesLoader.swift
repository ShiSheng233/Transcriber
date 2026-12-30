import Foundation
import MediaDecoding
import TranscriberCore

/// Finds a media file's video frames and keyframes: in memory, in the disk
/// cache, or by reading the file's packets. Keeps the most recent in memory.
public actor VideoFramesLoader {
    /// Frame lists kept in memory; each is about 2 MB per hour of 60 fps video.
    private static let memoryCapacity = 8

    private let reader = VideoFrameReader()
    private let diskCache: VideoFramesCache?
    private var memory = RecentMedia<VideoFrames>(capacity: VideoFramesLoader.memoryCapacity)

    public init(diskCache: VideoFramesCache? = nil) {
        self.diskCache = diskCache
    }

    /// `nil` when the file has no video. The file is read off the actor and
    /// the reading stops when the calling task is cancelled.
    public func frames(for url: URL) async throws -> VideoFrames? {
        let version = try await MediaRead.run { _ in MediaFileVersion(of: url) }
        if let cached = memory.value(for: version) { return cached }
        if let diskCache, let version,
           let cached = try await MediaRead.run({ _ in diskCache.frames(for: url, version: version) }) {
            memory.remember(cached, for: version)
            return cached
        }
        let frames = try await MediaRead.run(for: url, priority: .analysis) { [reader, diskCache] read -> VideoFrames? in
            guard let frames = try reader.frames(at: url, read: read) else { return nil }
            try read.checkCancellation()
            if let version {
                diskCache?.store(frames, for: url, version: version)
                guard MediaFileVersion(of: url) == version else { throw MediaCacheFiles.ReadError.sourceChanged }
            }
            return frames
        }
        if let frames { memory.remember(frames, for: version) }
        return frames
    }
}
