import Foundation
import LLMTranslation
import SubtitleExport
import Testing
import TranscriberCore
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

    private func model() throws -> RecognitionModel {
        let url = try file("test/model.json")
        try Data(#"{"id":"test","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate"}"#.utf8).write(to: url)
        return try #require(ModelCatalog.scan(folder).models.first)
    }

    private var configuration: JobQueue.Configuration {
        var settings = LLMSettings.defaults
        settings.model = "test"
        settings.isEnabled = true
        settings.targetLanguage = "English"
        return .init(engine: .init(modelsDirectory: folder.appendingPathComponent("changed"), backend: .whisperCpp, concurrentChunkCount: 1),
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
