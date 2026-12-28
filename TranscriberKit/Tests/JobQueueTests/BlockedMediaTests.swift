import Darwin
import Foundation
import JobQueue
import SubtitleExport
import Testing
import TranscriberCore
import TranscriptionPipeline

struct BlockedMediaTests {
    enum Action: CaseIterable {
        case cancel, stop, shutDown
    }

    @Test(.timeLimit(.minutes(1)), arguments: Action.allCases)
    func cancelsWhileFFmpegIsWaitingForInput(_ action: Action) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let modelDirectory = directory.appendingPathComponent("test-model")
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"id":"test-model","name":"Test","language":"ja","task":"transcribe","llm_mode":"polish"}"#.utf8)
            .write(to: modelDirectory.appendingPathComponent("model.json"))
        let model = try #require(ModelCatalog.scan(directory).model(withID: "test-model"))
        let media = directory.appendingPathComponent("blocked.wav")
        try #require(mkfifo(media.path, S_IRUSR | S_IWUSR) == 0)
        let engine = TranscriptionEngine { _, _ in
            TranscriptionPipeline(vadModel: nil, settings: .chickenRice) { _, _, _ in
                Issue.record("Recognition must not start when no media bytes are available")
                throw CancellationError()
            }
        }
        let queue = JobQueue(engine: engine)
        await queue.add([media], model: model)
        await queue.start(configuration: .init(
            engine: .init(modelsDirectory: directory, backend: .whisperCpp, concurrentChunkCount: 1),
            output: .init(formats: [], directory: directory)
        ))
        let writer = try await openWriter(for: media)
        // No bytes or EOF reach the reader until this watchdog fires (or
        // the assertions finish). A regression fails rather than hanging.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(8))
            _ = close(writer)
        }
        defer { watchdog.cancel() }

        let states = await queue.states()
        let start = ContinuousClock.now
        switch action {
        case .cancel:
            for await jobs in await queue.snapshots() {
                let job = try #require(jobs.first)
                await queue.cancel(job.id)
                break
            }
        case .stop:
            await queue.stop()
        case .shutDown:
            await queue.shutDown()
        }
        for await state in states where !state.isRunning {
            #expect(state.jobs.first?.status == (action == .cancel ? .cancelled : .queued))
            break
        }
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(await engine.isLoaded == false)
    }

    private func openWriter(for media: URL) async throws -> Int32 {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            // This succeeds only once the reader has reached open().
            let descriptor = open(media.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if descriptor >= 0 { return descriptor }
            try #require(errno == ENXIO)
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("FFmpeg did not open the FIFO")
        throw CancellationError()
    }
}
