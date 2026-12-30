import Foundation
import LLMTranslation
import SubtitleExport
import Testing
import TranscriberCore
import TranscriptionPipeline
@testable import JobQueue

@Suite(.timeLimit(.minutes(1)))
struct QueueRecoveryTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let edited = [TimedText(start: .zero, end: AudioTime(seconds: 1), text: "edited")]

    private func file(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "1\n00:00:00,000 --> 00:00:01,000\ndisk\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func model(_ id: String = "test") throws -> RecognitionModel {
        let url = try file("\(id)/model.json")
        try Data(#"{"id":"\#(id)","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate"}"#.utf8).write(to: url)
        return try #require(ModelCatalog.scan(folder).model(withID: id))
    }

    private func media(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MediaDecodingTests/Fixtures/timestamp-gap.m4a")
        let target = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: target)
        return target
    }

    private actor Probe {
        var loads = 0
        var calls = 0
        var peak = 0
        var active = 0
        private var held = true

        func release() { held = false }
        func load() { loads += 1 }

        func recognize() async throws -> GroupTranscript {
            calls += 1
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            while held { try await Task.sleep(for: .milliseconds(5)) }
            return GroupTranscript(text: "transcript")
        }

        nonisolated func engine() -> TranscriptionEngine {
            TranscriptionEngine { [self] _, settings in
                await load()
                var pipeline = TranscriptionPipeline.Settings.chickenRice
                pipeline.concurrentChunkCount = settings.concurrentChunkCount
                return TranscriptionPipeline(vadModel: nil, settings: pipeline) { _, _, _ in
                    try await self.recognize()
                }
            }
        }

        func waitForCalls(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while calls < count {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private var parallel: JobQueue.Configuration {
        .init(engine: .init(modelsDirectory: folder, concurrentChunkCount: 2, concurrentFileCount: 2),
              output: .init(formats: [.srt], directory: folder))
    }

    @Test func twoRecognitionsShareOneModelAndCancellingOneLeavesTheOtherRunning() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        let engine = probe.engine()
        let queue = JobQueue(engine: engine)
        await queue.add([try media("a.m4a"), try media("b.m4a"), try media("c.m4a")], model: try model())
        await queue.start(configuration: parallel)
        try await probe.waitForCalls(2)
        let transcribing = JobStatus.transcribing(completedChunks: 0, totalChunks: 1)
        for await jobs in await queue.snapshots() where jobs.prefix(2).allSatisfy({ $0.status == transcribing }) { break }
        let running = try await snapshot(queue)
        #expect(running.map(\.status) == [transcribing, transcribing, .queued])
        await queue.cancel(running[0].id)
        try await probe.waitForCalls(3)
        #expect(await engine.isLoaded)
        #expect(await probe.loads == 1)
        await probe.release()
        let finished = try await idle(queue)
        #expect(finished.jobs.map(\.status) == [.cancelled, .completed, .completed])
        #expect(finished.finishedRun?.completed == 2)
        #expect(await probe.peak == 2)
        #expect(await !engine.isLoaded)
    }

    @Test func parallelExportsReserveDistinctStemsForAllFormats() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        let queue = JobQueue(engine: probe.engine())
        await queue.add([try media("one/movie.m4a"), try media("two/movie.m4a")], model: try model())
        var config = parallel
        config.output.formats = [.srt, .vtt]
        await queue.start(configuration: config)
        try await probe.waitForCalls(2)
        await probe.release()
        let jobs = try await idle(queue).jobs
        #expect(jobs.map(\.status) == [.completed, .completed])
        let urls = jobs.flatMap(\.outputURLs)
        #expect(Set(urls.map(\.lastPathComponent)) == ["movie.srt", "movie.vtt", "movie (2).srt", "movie (2).vtt"])
        for job in jobs {
            #expect(Set(job.outputURLs.map { $0.deletingPathExtension().lastPathComponent }).count == 1)
            for url in job.outputURLs { #expect(try SubtitleParser.parse(fileAt: url).map(\.text) == ["transcript"]) }
        }
    }

    @Test func immediateMediaRetryDoesNotInheritTheCancelledRunsEndpoint() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        let queue = JobQueue(engine: probe.engine(), makeChatClient: { _, _ in
            Issue.record("Retry or a mid-run addition used an earlier provider")
            return StubChat(fails: false)
        })
        let first = try model()
        await queue.add([try media("a.m4a")], model: first)
        await queue.start(configuration: configuration)
        try await probe.waitForCalls(1)
        let id = try #require(try await snapshot(queue).first?.id)
        var disabled = configuration
        disabled.llm?.settings.isEnabled = false
        await queue.add([try media("b.m4a")], model: first, ifRunning: disabled)
        await queue.cancel(id)
        await queue.changeModel(of: id, to: first, configuration: disabled)
        await probe.release()
        let jobs = try await idle(queue).jobs
        #expect(jobs.map(\.status) == [.completed, .completed])
        #expect(jobs.first?.id == id)
        #expect(await probe.calls == 3)
    }

    @Test func stopInterruptsBothFilesAndReleasesTheEditorSlot() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        let engine = probe.engine()
        let queue = JobQueue(engine: engine)
        await queue.add([try media("a.m4a"), try media("b.m4a")], model: try model())
        await queue.start(configuration: parallel)
        try await probe.waitForCalls(2)
        await queue.stop()
        #expect(try await idle(queue).jobs.map(\.status) == [.queued, .queued])
        #expect(await probe.active == 0)
        #expect(await !engine.isLoaded)
        #expect(await queue.beginRecognition())
        await queue.endRecognition()
    }

    @Test func stopSupersedesARetryStillWaitingForCancelledRecognition() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        let engine = TranscriptionEngine { _, _ in
            TranscriptionPipeline(vadModel: nil, settings: .chickenRice) { _, _, _ in
                // Simulate a synchronous backend that cannot observe cancellation
                // until a single in-flight operation returns.
                try await Task { try await probe.recognize() }.value
            }
        }
        let queue = JobQueue(engine: engine)
        let selected = try model()
        await queue.add([try media("a.m4a")], model: selected)
        let config = parallel
        await queue.start(configuration: config)
        try await probe.waitForCalls(1)
        let id = try #require(try await snapshot(queue).first?.id)
        await queue.cancel(id)
        let retry = Task { await queue.changeModel(of: id, to: selected, configuration: config) }
        for await entry in await queue.logs() where entry.message.hasPrefix("Waiting to retry") { break }
        await queue.stop()
        await probe.release()
        await retry.value
        #expect(try await idle(queue).jobs.first?.status == .cancelled)
        #expect(await probe.calls == 1)
    }

    @Test(arguments: [false, true])
    func oneChunkOrDifferentModelsDoNotShareARecognitionSlot(differentModels: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        let queue = JobQueue(engine: probe.engine())
        let first = try model()
        let second = differentModels ? try model("second") : first
        await queue.add([try media("first.m4a")], model: first)
        await queue.add([try media("second.m4a")], model: second)
        var config = parallel
        if !differentModels {
            config.engine = .init(modelsDirectory: folder, concurrentChunkCount: 1, concurrentFileCount: 2)
        }
        await queue.start(configuration: config)
        try await probe.waitForCalls(1)
        // A prefetch is the driver's decision not to launch the second file.
        for await entry in await queue.logs() where entry.message.hasSuffix(": prefetching audio…") { break }
        #expect(try await snapshot(queue).last?.status == .queued)
        await probe.release()
        #expect(try await idle(queue).jobs.map(\.status) == [.completed, .completed])
        #expect(await probe.peak == 1)
        #expect(await probe.loads == (differentModels ? 2 : 1))
    }

    @Test func readySubtitlesCanTranslateWhileEarlierMediaWaitsForRecognition() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = HeldChat()
        let queue = JobQueue(makeChatClient: { _, _ in chat })
        await queue.beginRecognition()
        await queue.add([try file("a.wav")], model: try model())
        await queue.start(configuration: configuration)
        for await entry in await queue.logs() where entry.message.hasSuffix(": started") { break }
        await queue.addSubtitleTranslations([(try file("b.srt"), nil)], startWith: configuration)
        for await jobs in await queue.snapshots() {
            if case .refining = jobs.last?.status {
                #expect(jobs.first?.status == .loadingModel)
                break
            }
        }
        await queue.stop()
        #expect(try await idle(queue).jobs.map(\.status) == [.queued, .queued])
        await queue.endRecognition()
    }

    @Test func additionsAndRetriesUseTheirOwnEndpointAndNeverResendDeletedLines() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = HeldChat()
        let secondURL = try #require(URL(string: "http://localhost:8080/v1"))
        let queue = JobQueue(makeChatClient: { url, key in
            if url == secondURL {
                #expect(key == "second")
                return StubChat(fails: false, translate: { "local: \($0)" })
            }
            return chat
        })
        let cancelled = try #require(await queue.addSubtitleTranslations([(try file("cancelled.srt"), nil)], lines: edited).first)
        await queue.cancel(cancelled)
        await queue.addSubtitleTranslations([(try file("a.srt"), nil)], startWith: configuration)
        for await jobs in await queue.snapshots() { if case .refining = jobs.last?.status { break } }
        var local = configuration
        local.llm?.settings.baseURL = secondURL
        local.llm?.apiKey = "second"
        #expect(await queue.retryTranslation(cancelled, editedLines: [], configuration: local) == nil)
        #expect(try await snapshot(queue).first?.status == .cancelled)
        #expect(await queue.retryTranslation(cancelled, editedLines: nil, configuration: local) != nil)
        await queue.addSubtitleTranslations([(try file("b.srt"), nil)], startWith: local)
        await queue.addSubtitleTranslations([(try file("no-endpoint.srt"), nil)])
        chat.release()
        let jobs = try await idle(queue).jobs
        #expect(jobs.map { $0.segments.first?.text } == ["EN: disk", "local: edited", "local: disk", nil])
        #expect(jobs.last?.status == .failed(message: JobQueueError.languageModelRequired.localizedDescription))
    }

    @Test func editorRequestsShareTheQueueBudgetAndAreCancelledWhenTheirFileIsRemoved() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = HeldChat()
        defer { chat.release() }
        let queue = JobQueue(makeChatClient: { _, _ in chat })
        let files = try (0..<5).map { (try file("edit-\($0).srt"), nil as URL?) }
        let ids = await queue.openSubtitles(files)
        try #require(ids.count == 5)
        let llm = try #require(configuration.llm)
        func request(_ id: UUID) -> Task<JobQueue.Retranslation, Error> {
            Task { try await queue.retranslate([0], of: edited, in: id, with: llm) }
        }
        let first = request(ids[0])
        let deadline = ContinuousClock.now + .seconds(5)
        while chat.active == 0 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        await queue.addSubtitleTranslations([(try file("batch.srt"), nil)], startWith: configuration)
        let others = ids.dropFirst().map(request)
        while chat.active < 4 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        await queue.remove(ids[0])
        await #expect(throws: CancellationError.self) { try await first.value }
        chat.release()
        for other in others { #expect(try await other.value.unansweredCount == 0) }
        let state = try await idle(queue)
        #expect(state.jobs.allSatisfy { $0.status == .completed })
        #expect(chat.peak == 4)
        #expect(chat.active == 0)
    }

    @Test func translatingOneFileLeavesEarlierMediaAndSubtitlesWaitingUntilExplicitStart() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = HeldChat()
        let probe = Probe()
        await probe.release()
        let queue = JobQueue(engine: probe.engine(), makeChatClient: { _, _ in chat })
        await queue.add([try media("earlier.m4a")], model: try model())
        await queue.addSubtitleTranslations([(try file("earlier.srt"), nil)])
        await queue.addSubtitleTranslations([(try file("selected.srt"), nil)], startWith: configuration)
        for await jobs in await queue.snapshots() where jobs.contains(where: { if case .refining = $0.status { true } else { false } }) {
            #expect(jobs.prefix(2).allSatisfy { $0.status == .queued })
            break
        }
        // New work still joins the active run without widening its scope.
        await queue.addSubtitleTranslations([(try file("added.srt"), nil)], startWith: configuration)
        chat.release()
        let selected = try await idle(queue)
        #expect(selected.jobs.map(\.status) == [.queued, .queued, .completed, .completed])
        #expect(selected.finishedRun?.completed == 2)
        #expect(await probe.calls == 0)
        await queue.start(configuration: configuration)
        let all = try await idle(queue)
        #expect(all.jobs.allSatisfy { $0.status == .completed })
        #expect(all.finishedRun?.completed == 2)
        #expect(await probe.calls == 1)
    }

    @Test func retryDuringStopDoesNotSendInterruptedMediaToTheNewEndpoint() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        let engine = TranscriptionEngine { _, _ in
            TranscriptionPipeline(vadModel: nil, settings: .chickenRice) { _, _, _ in
                try await Task { try await probe.recognize() }.value
            }
        }
        let destination = try #require(URL(string: "https://translation.example/v1"))
        let queue = JobQueue(engine: engine, makeChatClient: { endpoint, _ in
            #expect(endpoint == destination)
            return StubChat(fails: false, translate: { text in
                #expect(text == "edited")
                return "translation"
            })
        })
        let cancelled = try #require(await queue.addSubtitleTranslations([(try file("retry.srt"), nil)], lines: edited).first)
        await queue.cancel(cancelled)
        await queue.add([try media("interrupted.m4a")], model: try model())
        await queue.start(configuration: parallel)
        try await probe.waitForCalls(1)
        await queue.stop()
        var cloud = configuration
        cloud.llm?.settings.baseURL = destination
        #expect(await queue.retryTranslation(cancelled, editedLines: nil, configuration: cloud) != nil)
        await probe.release()
        let state = try await idle(queue)
        #expect(state.jobs.map(\.status) == [.queued, .completed])
        #expect(state.finishedRun?.completed == 1)
        #expect(await probe.calls == 1)
    }

    @Test func retryingOneMediaFileLeavesOtherQueuedTranslationsAlone() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = Probe()
        await probe.release()
        let queue = JobQueue(engine: probe.engine(), makeChatClient: { _, _ in StubChat(fails: false) })
        await queue.addSubtitleTranslations([(try file("earlier.srt"), nil)])
        let selected = try model()
        await queue.add([try media("retry.m4a")], model: selected)
        let id = try #require(try await snapshot(queue).last?.id)
        await queue.cancel(id)
        await queue.changeModel(of: id, to: selected, configuration: configuration)
        let state = try await idle(queue)
        #expect(state.jobs.map(\.status) == [.queued, .completed])
        #expect(state.jobs.last?.segments.map(\.text) == ["EN: transcript"])
        #expect(state.finishedRun?.completed == 1)
    }

    @Test(arguments: [false, true])
    func restartReusesCompletedRecognitionOnlyForUnchangedInput(replaceMedia: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = HeldChat()
        let probe = Probe()
        await probe.release()
        let queue = JobQueue(engine: probe.engine(), makeChatClient: { _, _ in chat })
        let url = try media("a.m4a")
        await queue.add([url], model: try model())
        await queue.start(configuration: configuration)
        await waitForTranslation(queue)
        await queue.stop()
        #expect(try await idle(queue).jobs.first?.status == .queued)
        if replaceMedia { try Data(contentsOf: url).write(to: url, options: .atomic) }
        var local = configuration
        local.llm = nil
        await queue.start(configuration: local)
        let job = try #require(try await idle(queue).jobs.first)
        #expect(job.status == .completed)
        #expect(job.segments.map(\.text) == ["transcript"])
        #expect(await probe.calls == (replaceMedia ? 2 : 1))
    }

    private var configuration: JobQueue.Configuration {
        var settings = LLMSettings.defaults
        settings.model = "test"
        settings.isEnabled = true
        settings.targetLanguage = "English"
        return .init(engine: .init(modelsDirectory: folder.appendingPathComponent("changed"), concurrentChunkCount: 1),
                     output: .init(formats: [.srt], directory: nil), llm: .init(settings: settings, apiKey: ""))
    }

    private func snapshot(_ queue: JobQueue) async throws -> [Job] {
        for await jobs in await queue.snapshots() { return jobs }
        throw CancellationError()
    }

    private func idle(_ queue: JobQueue) async throws -> JobQueue.State {
        for await state in await queue.states() where !state.isRunning { return state }
        throw CancellationError()
    }

    private func waitForTranslation(_ queue: JobQueue) async {
        for await jobs in await queue.snapshots() {
            if case .refining = jobs.first?.status { return }
        }
    }

    @Test func overlappingDropsSkipFoldersAndDuplicates() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = try file("movie.mp4")
        let subtitle = try file("subtitles.vtt")
        _ = try file("movie.srt/notes.txt")
        _ = try file("a.mkv/unsupported.pdf")
        let intake = FileIntake([folder, media, subtitle, folder])
        // The folder's listing may spell /var as /private/var.
        #expect(intake.mediaToTranscribe.map(\.standardizedFileURL) == [media.standardizedFileURL])
        #expect(intake.subtitleFiles.map(\.subtitleURL.standardizedFileURL) == [subtitle.standardizedFileURL])
        #expect(intake.mediaWithSubtitles.isEmpty)
        let queue = JobQueue()
        await queue.add([media, media], model: try model())
        let inputs: [(URL, URL?)] = [(subtitle, nil), (subtitle, nil)]
        #expect(await queue.openSubtitles(inputs).count == 1)
        #expect(await queue.addSubtitleTranslations(inputs).count == 1)
        #expect(try await snapshot(queue).map(\.sourceURL) == [media, subtitle, subtitle])
    }

    @Test func vocabularyMismatchIsReportedBeforeOpeningTheWeights() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let selected = try model()
        _ = try file("vad/whisper-vad-asmr.onnx")
        // Deliberately unreadable as weights. A preflight failure must take precedence.
        _ = try file("test/mlx/model.safetensors")
        let config = try file("test/mlx/config.json")
        let dimensions = [
            "n_mels": 128, "n_audio_ctx": 1500, "n_audio_state": 1280, "n_audio_head": 20, "n_audio_layer": 32,
            "n_vocab": 51865, "n_text_ctx": 448, "n_text_state": 1280, "n_text_head": 20, "n_text_layer": 32,
        ]
        try JSONEncoder().encode(dimensions).write(to: config)
        let tokenizer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WhisperDecodingTests/Fixtures/whisper-ja-1.5b.tokenizer.json")
        try FileManager.default.copyItem(at: tokenizer, to: selected.files.tokenizer)
        let engine = TranscriptionEngine()
        await #expect(throws: TranscriptionEngineError.vocabularyMismatch(tokenizer: 51866, model: 51865)) {
            try await engine.pipeline(for: selected, settings: .init(modelsDirectory: folder, concurrentChunkCount: 4))
        }
        #expect(await !engine.isLoaded)
    }

    @Test func invalidMLXHeadCountFailsBeforeAllocatingTheModel() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let selected = try model()
        _ = try file("vad/whisper-vad-asmr.onnx")
        _ = try file("test/tokenizer.json")
        _ = try file("test/mlx/model.safetensors")
        let config = try file("test/mlx/config.json")
        let dimensions = [
            "n_mels": 128, "n_audio_ctx": 1500, "n_audio_state": 1280, "n_audio_head": 20, "n_audio_layer": 32,
            "n_vocab": 51866, "n_text_ctx": 448, "n_text_state": 1280, "n_text_head": 0, "n_text_layer": 32,
        ]
        try JSONEncoder().encode(dimensions).write(to: config)
        let engine = TranscriptionEngine()
        do {
            _ = try await engine.pipeline(for: selected, settings: .init(modelsDirectory: folder, concurrentChunkCount: 4))
            Issue.record("A zero attention head count is invalid")
        } catch {
            #expect(error.localizedDescription.contains("Invalid Whisper model dimensions"))
        }
        #expect(await !engine.isLoaded)
    }

    @Test func queuedModelUsesItsOwnVoiceDetectorFolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue()
        let selected = try model()
        await queue.add([try file("movie.wav")], model: selected)
        await queue.start(configuration: configuration)
        let state = try await idle(queue)
        guard case .failed(let message) = state.jobs.first?.status else { Issue.record("Expected missing VAD"); return }
        #expect(message.contains(selected.directory.deletingLastPathComponent().appendingPathComponent("vad/\(selected.vadModelName).onnx").path))
        #expect(state.finishedRun?.failed == 1)
    }

    @Test func stopAndImmediateRestartTranslateTheEditorInput() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = HeldChat()
        let queue = JobQueue(makeChatClient: { _, _ in chat })
        await queue.addSubtitleTranslations([(try file("a.srt"), nil), (try file("b.srt"), nil)], lines: edited)
        await queue.start(configuration: configuration)
        await waitForTranslation(queue)
        await queue.stop()
        await queue.start(configuration: configuration)
        chat.release()
        let state = try await idle(queue)
        #expect(state.jobs.map(\.status) == [.completed, .completed])
        #expect(state.jobs.flatMap(\.segments).map(\.text) == ["EN: edited", "EN: edited"])
        #expect(state.jobs.allSatisfy { $0.translationLanguage == "English" })
        #expect(state.finishedRun?.completed == 2)
        let id = state.jobs[0].id
        await queue.cancel(id)
        #expect(try await snapshot(queue)[0].status == .completed)
        let result = try await queue.retranslate([0, 0], of: state.jobs[0].segments, in: id, with: #require(configuration.llm))
        #expect(result.unansweredCount == 0)
    }

    @Test func cancelAndRemoveWaitingTranslationsWhileFirstIsHeld() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = HeldChat()
        let queue = JobQueue(makeChatClient: { _, _ in chat })
        let urls = try ["a.srt", "b.srt", "c.srt", "d.srt"].map(file)
        let ids = await queue.addSubtitleTranslations(urls.map { ($0, nil) })
        await queue.start(configuration: configuration)
        await waitForTranslation(queue)
        await queue.cancel(ids[1])
        await queue.remove(ids[2])
        #expect(try await snapshot(queue)[1].status == .cancelled)
        await queue.removeFinished()
        await queue.cancel(ids[0])
        chat.release()
        let state = try await idle(queue)
        #expect(state.jobs.map(\.status) == [.cancelled, .completed])
        #expect(state.jobs.last?.sourceURL == urls.last)
        #expect(state.finishedRun?.completed == 1)
        for stem in ["a", "b", "c"] {
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(stem).English.srt").path))
        }
    }

    @Test func stopReleasesTheDriverEvenWhenTheEditorHoldsRecognition() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue()
        await queue.beginRecognition()
        let model = try model()
        await queue.add([try file("a.wav")], model: model)
        await queue.start(configuration: configuration)
        for await entry in await queue.logs() where entry.message.hasSuffix(": started") { break }
        let job = try #require(try await snapshot(queue).first)
        #expect(job.status == .loadingModel)
        #expect(await !queue.canChangeModel(of: job.id))
        await queue.stop()
        let stopped = try await idle(queue)
        #expect(stopped.jobs.first?.status == .queued)
        #expect(stopped.finishedRun == nil)
        await queue.endRecognition()
    }

    @Test func shutdownCancelsAnEditorWaitingForRecognition() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue()
        let model = try model()
        let ids = await queue.openSubtitles([(try file("a.srt"), try file("a.wav"))])
        await queue.beginRecognition()
        let operation = Task { try await queue.retranscribe([0], of: edited, in: ids[0], model: model, configuration: configuration) }
        for await entry in await queue.logs() where entry.message.hasPrefix("Transcribing ") { break }
        await queue.shutDown()
        await #expect(throws: CancellationError.self) { try await operation.value }
        await queue.endRecognition()
    }

    @Test func sameStemOutputsKeepAllFormatsTogetherAndSkipExistingAlternates() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try file("a.mp4")
        let second = try file("a.mkv")
        _ = try file("a (2).vtt")
        let settings = OutputSettings(formats: [.srt, .vtt], directory: nil)
        let firstURLs = SubtitleFileWriter.destinations(for: first, settings: settings, nameSuffix: "", reserved: [])
        let reserved = Set(firstURLs.map(SubtitleFileWriter.pathKey))
        let secondURLs = SubtitleFileWriter.destinations(for: second, settings: settings, nameSuffix: "", reserved: reserved)
        #expect(firstURLs.map(\.lastPathComponent) == ["a.srt", "a.vtt"])
        #expect(secondURLs.map(\.lastPathComponent) == ["a (3).srt", "a (3).vtt"])
    }

    @Test func exportUsesANumberedFileAndSaveOnlyRewritesTheJobsOutput() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try file("movie.srt")
        let existing = try file("movie.English.srt")
        let existingContents = try Data(contentsOf: existing)
        let queue = JobQueue(makeChatClient: { _, _ in StubChat(fails: false) })
        await queue.addSubtitleTranslations([(source, nil)])
        await queue.start(configuration: configuration)
        let job = try #require(try await idle(queue).jobs.first)
        let output = try #require(job.outputURLs.first)
        #expect(output.lastPathComponent == "movie.English (2).srt")
        #expect(try SubtitleParser.parse(fileAt: output).map(\.text) == ["EN: disk"])
        await queue.replaceSegments(of: job.id, with: edited)
        #expect(try await queue.saveSubtitles(of: job.id) == [output])
        #expect(try SubtitleParser.parse(fileAt: output) == edited)
        #expect(try Data(contentsOf: existing) == existingContents)
    }

    @Test func exportRejectsAFileCreatedAfterSelectingDestinations() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try file("movie.wav")
        let settings = OutputSettings(formats: [.srt], directory: nil)
        let urls = SubtitleFileWriter.destinations(for: source, settings: settings, nameSuffix: "", reserved: [])
        let existing = try file("movie.srt")
        let existingContents = try Data(contentsOf: existing)
        #expect(throws: CocoaError.self) {
            try SubtitleFileWriter.export(edited, originals: [], to: urls)
        }
        #expect(try Data(contentsOf: existing) == existingContents)
    }

    @Test func removingAJobReleasesItsReservationButDoesNotOverwriteItsFiles() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue(makeChatClient: { _, _ in StubChat(fails: false) })
        let source = try file("movie.srt")
        await queue.addSubtitleTranslations([(source, nil)])
        await queue.start(configuration: configuration)
        let job = try #require(try await idle(queue).jobs.first)
        let output = SubtitleFileWriter.pathKey(try #require(job.outputURLs.first))
        #expect(await queue.reservedPaths.contains(output))
        await queue.remove(job.id)
        #expect(await queue.reservedPaths.isEmpty)
        await queue.addSubtitleTranslations([(source, nil)])
        await queue.start(configuration: configuration)
        #expect(try await idle(queue).jobs.first?.outputURLs.map(\.lastPathComponent) == ["movie.English (2).srt"])
    }

    @Test func translationsProtectOpenFilesAndOtherJobsInASharedOutputDirectory() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue(makeChatClient: { _, _ in StubChat(fails: false) })
        let open = try file("movie.English.srt")
        _ = await queue.openSubtitles([(open, nil)])
        await queue.addSubtitleTranslations([(try file("one/movie.srt"), nil)], lines: edited)
        await queue.addSubtitleTranslations([(try file("two/movie.srt"), nil)])
        var config = configuration
        config.output.directory = folder
        await queue.start(configuration: config)
        let jobs = try await idle(queue).jobs
        let outputs = jobs.flatMap(\.outputURLs)
        #expect(Set(outputs).count == 3)
        #expect(try outputs.map { try SubtitleParser.parse(fileAt: $0)[0].text } == ["disk", "EN: edited", "EN: disk"])
    }

    @Test func failedExportPreservesTheResultAndSaveRetriesOnlyTheWrite() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue(makeChatClient: { _, _ in StubChat(fails: false) })
        let blocked = try file("output")
        var config = configuration
        config.output.directory = blocked
        await queue.addSubtitleTranslations([(try file("movie.srt"), nil)])
        await queue.start(configuration: config)
        let state = try await idle(queue)
        let failed = try #require(state.jobs.first)
        guard case .failed = failed.status else { Issue.record("Write should fail"); return }
        #expect(failed.segments.map(\.text) == ["EN: disk"])
        #expect(failed.outputURLs.isEmpty)
        await queue.removeFinished()
        try FileManager.default.removeItem(at: blocked)
        let urls = try await queue.saveSubtitles(of: failed.id)
        #expect(try SubtitleParser.parse(fileAt: urls[0]) == failed.segments)
        #expect(try await snapshot(queue).first?.status == .completed)
    }

    @Test func failedMultiFormatExportRemovesPartialOutputAndSaveAgainSucceeds() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue(makeChatClient: { _, _ in StubChat(fails: false) })
        let source = try file("movie.srt")
        let first = folder.appendingPathComponent("movie.English.srt")
        let blocked = folder.appendingPathComponent("movie.English.vtt")
        let missing = folder.appendingPathComponent("missing.vtt")
        try FileManager.default.createSymbolicLink(at: blocked, withDestinationURL: missing)
        var config = configuration
        config.output.formats = [.srt, .vtt]
        await queue.addSubtitleTranslations([(source, nil)])
        await queue.start(configuration: config)
        let failed = try #require(try await idle(queue).jobs.first)
        guard case .failed = failed.status else { Issue.record("Second write should fail"); return }
        #expect(failed.pendingOutputURLs == [first, blocked])
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: blocked.path) == missing.path)
        try FileManager.default.removeItem(at: blocked)
        let saved = try await queue.saveSubtitles(of: failed.id)
        #expect(saved == [first, blocked])
        #expect(try saved.map { try SubtitleParser.parse(fileAt: $0) } == [failed.segments, failed.segments])
        #expect(try await snapshot(queue).first?.status == .completed)
    }

    @Test(arguments: [String.Encoding.utf8, .utf16, .utf16BigEndian, .utf16LittleEndian])
    func savingAnEditedVTTKeepsItsMetadataInPlace(_ encoding: String.Encoding) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file("movie.vtt")
        let existing = """
            WEBVTT - Hand edited
            Kind: captions

            STYLE
            ::cue { color: lime }

            REGION
            id:scene

            cue-1
            00:00.000 --> 00:01.000\tregion:scene align:start
            disk

            NOTE keep this draft
            00:01.000 --> 00:02.000
            draft
            """
        try #require(existing.data(using: encoding)).write(to: url)
        let queue = JobQueue()
        let id = try #require(await queue.openSubtitles([(url, nil)]).first)
        await queue.replaceSegments(of: id, with: edited)
        #expect(try await queue.saveSubtitles(of: id) == [url])
        #expect(try SubtitleParser.parse(fileAt: url) == edited)
        let saved = try String(contentsOf: url, encoding: .utf8)
        #expect(saved == existing
            .replacingOccurrences(of: "00:00.000 --> 00:01.000", with: "00:00:00.000 --> 00:00:01.000")
            .replacingOccurrences(of: "\ndisk\n", with: "\nedited\n") + "\n\n")
    }

    @Test func savingAnUnreadableVTTFailsWithoutReplacingIt() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file("movie.vtt")
        try "WEBVTT\n\n00:00.000 --> 00:01.000\ndisk\n".write(to: url, atomically: true, encoding: .utf8)
        let queue = JobQueue()
        let id = try #require(await queue.openSubtitles([(url, nil)]).first)
        await queue.replaceSegments(of: id, with: edited)
        let unreadable = Data([0xFF, 0xFF, 0xFF])
        try unreadable.write(to: url)
        await #expect(throws: SubtitleParserError.unreadable) { try await queue.saveSubtitles(of: id) }
        #expect(try Data(contentsOf: url) == unreadable)
    }

    @Test func keyReadFailureIsReportedBeforeSendingSubtitles() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = JobQueue(makeChatClient: { _, _ in Issue.record("Unexpected request"); return StubChat(fails: false) })
        var config = configuration
        config.llm?.keyReadError = "Locked key store"
        await queue.addSubtitleTranslations([(try file("movie.srt"), nil)])
        await queue.start(configuration: config)
        #expect(try await idle(queue).jobs.first?.status == .failed(message: "Locked key store"))
    }
}
