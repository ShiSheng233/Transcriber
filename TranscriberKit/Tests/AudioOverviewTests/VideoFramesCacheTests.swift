import Foundation
import Synchronization
import Testing
import TranscriberCore
@testable import AudioOverview

struct VideoFramesCacheTests {
    private static func temporaryFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VideoFramesCacheTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func frames() throws -> VideoFrames {
        try #require(VideoFrames(
            frameTimes: (0..<300).map { AudioTime(milliseconds: $0 * 40) },
            keyframeTimes: [AudioTime(milliseconds: 0), AudioTime(milliseconds: 4_000)]
        ))
    }

    @Test func keepsFramesUntilTheFileChanges() throws {
        let folder = Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = folder.appendingPathComponent("film.mkv")
        try Data(repeating: 1, count: 100).write(to: media)
        let cache = VideoFramesCache(directory: folder.appendingPathComponent("cache"))
        let frames = try Self.frames()

        #expect(cache.frames(for: media) == nil)
        cache.store(frames, for: media)
        #expect(cache.frames(for: media) == frames)

        try Data(repeating: 2, count: 200).write(to: media)  // another size: another file
        #expect(cache.frames(for: media) == nil)
    }

    @Test func rejectsDamagedFiles() throws {
        let frames = try Self.frames()
        let encoded = VideoFramesCache.encode(frames)
        #expect(VideoFramesCache.decode(encoded) == frames)
        #expect(VideoFramesCache.decode(encoded.dropLast()) == nil)
        #expect(VideoFramesCache.decode(Data()) == nil)
    }

    @Test func ignoresIndexesWrittenBeforeReadErrorsWereChecked() throws {
        var old = VideoFramesCache.encode(try Self.frames())
        withUnsafeBytes(of: UInt32(2).littleEndian) { old.replaceSubrange(0..<$0.count, with: $0) }
        #expect(VideoFramesCache.decode(old) == nil)
    }

    @Test(arguments: [false, true])
    func failedOrCancelledScansAreNotCachedAndCanBeRetried(cancel: Bool) async throws {
        let folder = Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = folder.appendingPathComponent("movie.mov")
        try Data([1]).write(to: media)
        let cache = VideoFramesCache(directory: folder.appendingPathComponent("cache"))
        let complete = try Self.frames()
        let attempts = Mutex(0)
        let loader = VideoFramesLoader(diskCache: cache) { _, _ in
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt == 1 {
                if cancel { throw CancellationError() }
                throw CocoaError(.fileReadUnknown)
            }
            return complete
        }

        if cancel {
            await #expect(throws: CancellationError.self) { try await loader.frames(for: media) }
        } else {
            await #expect(throws: CocoaError.self) { try await loader.frames(for: media) }
        }
        #expect(cache.frames(for: media) == nil)
        #expect(try await loader.frames(for: media) == complete)
        #expect(attempts.withLock { $0 } == 2)
        #expect(cache.frames(for: media) == complete)
    }
}
