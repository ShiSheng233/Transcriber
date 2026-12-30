import Foundation
import Testing
import TranscriberCore
@testable import JobQueue

extension RealModelSuites {
    /// Two real files share the same loaded model, including its decoder slots.
    /// Use distinct source paths and one output directory to also exercise
    /// concurrent filename reservations.
    struct ParallelWhisperTests {
        @Test(.enabled(if: WhisperJaFixture.isAvailable), .timeLimit(.minutes(5)))
        func twoMLXFilesProduceIndependentMatchingTracks() async throws {
            let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let second = folder.appendingPathComponent(WhisperJaFixture.sample.lastPathComponent)
            try FileManager.default.copyItem(at: WhisperJaFixture.sample, to: second)
            let engine = TranscriptionEngine()
            let queue = JobQueue(engine: engine)
            await queue.add([WhisperJaFixture.sample, second], model: try #require(WhisperJaFixture.model))
            await queue.start(configuration: .init(
                engine: .init(modelsDirectory: WhisperJaFixture.models, concurrentChunkCount: 4, concurrentFileCount: 2),
                output: .init(formats: [.srt], directory: folder)
            ))
            var overlapped = false
            var jobs: [Job] = []
            for await state in await queue.states() {
                jobs = state.jobs
                if jobs.count == 2 && jobs.allSatisfy({ if case .transcribing = $0.status { true } else { false } }) {
                    overlapped = true
                }
                if !state.isRunning { break }
            }
            await queue.shutDown()
            #expect(await !engine.isLoaded)
            #expect(overlapped)
            try #require(jobs.map(\.status) == [.completed, .completed])
            #expect(jobs[0].segments.count == 6)
            #expect(jobs[0].segments == jobs[1].segments)
            let files = jobs.flatMap(\.outputURLs)
            try #require(files.count == 2)
            #expect(files[0] != files[1])
            #expect(try Data(contentsOf: files[0]) == Data(contentsOf: files[1]))
        }
    }
}
