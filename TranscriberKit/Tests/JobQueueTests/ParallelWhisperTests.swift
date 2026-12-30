import Foundation
import Testing
import TranscriberCore
@testable import JobQueue

extension RealModelSuites {
    /// Two real files share the same loaded model, including its decoder slots.
    /// Use distinct source paths and one output directory to also exercise
    /// concurrent filename reservations.
    struct ParallelWhisperTests {
        private static let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        private static let models = root.appendingPathComponent("Models")
        private static let audio = root.appendingPathComponent("ParityMedia/tts-long.wav")
        private static let model = ModelCatalog.scan(models).model(withID: "whisper-ja-1.5b")
        private static let available = model.flatMap { $0.files.mlx }.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("model.safetensors").path)
        } == true && FileManager.default.fileExists(atPath: audio.path)
            && FileManager.default.fileExists(atPath: models.appendingPathComponent("vad/whisper-vad-asmr.onnx").path)

        @Test(.enabled(if: available), .timeLimit(.minutes(5)))
        func twoMLXFilesProduceIndependentMatchingTracks() async throws {
            let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let second = folder.appendingPathComponent(Self.audio.lastPathComponent)
            try FileManager.default.copyItem(at: Self.audio, to: second)
            let engine = TranscriptionEngine()
            let queue = JobQueue(engine: engine)
            await queue.add([Self.audio, second], model: try #require(Self.model))
            await queue.start(configuration: .init(
                engine: .init(modelsDirectory: Self.models, backend: .mlx, concurrentChunkCount: 4, concurrentFileCount: 2),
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
