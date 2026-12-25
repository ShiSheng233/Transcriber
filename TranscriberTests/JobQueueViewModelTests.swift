import Foundation
import JobQueue
import SubtitleExport
import Testing
import TranscriberCore

final class JobQueueViewModelTests {
    private final class Keys: APIKeyStoring {
        func read(for baseURL: URL) -> String { "" }
        func save(_ key: String, for baseURL: URL) {}
    }

    private let suite = "TranscriberTests.Queue.\(UUID().uuidString)"
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let defaults: UserDefaults
    private let queue = JobQueue()
    private let library: ModelLibrary
    private let viewModel: JobQueueViewModel

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(userDefaults: defaults)
        let root = folder
        settings.update { $0.modelsDirectory = root }
        library = ModelLibrary(settingsStore: settings)
        viewModel = JobQueueViewModel(queue: queue, settingsStore: settings, apiKeyStore: Keys(), library: library)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    isolated deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeFile(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try "1\n00:00:00,000 --> 00:00:01,000\noriginal\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func rowsRepeatNothingShownElsewhere() async throws {
        viewModel.addFiles([try makeFile("a.srt")])
        try await waitUntil { self.viewModel.selectedJob != nil }
        #expect(viewModel.rows.map(\.shortStatus) == [""])

        _ = await queue.addSubtitleTranslations([(try makeFile("b.srt"), nil)])
        try await waitUntil { self.viewModel.rows.count == 2 }
        #expect(viewModel.rows.last?.shortStatus == "Waiting")
        #expect(viewModel.rows.last?.isRunning == false)
    }

    @Test func noModelsStillOpensSubtitleFiles() async throws {
        let subtitle = try makeFile("a.srt")
        viewModel.addFiles([subtitle, try makeFile("b.wav")])
        #expect(viewModel.isMissingModels)
        try await waitUntil { self.viewModel.selectedJob?.sourceURL == subtitle }
        #expect(viewModel.jobs.map(\.sourceURL) == [subtitle])
    }

    @Test func filesWaitForModelSetupAndQueueOnceWhenTheLibraryReloads() async throws {
        let first = try makeFile("a.wav")
        let second = try makeFile("b.wav")
        viewModel.addFiles([first, second])
        #expect(viewModel.isMissingModels)
        #expect(viewModel.pendingMediaURLs == [first, second])
        viewModel.resolveMissingModels(setUp: true)
        library.reload()
        #expect(!viewModel.isMissingModels)
        #expect(viewModel.pendingMediaURLs == [first, second])
        #expect(viewModel.jobs.isEmpty)

        try installTestModel()
        library.reload()
        library.reload()
        try await waitUntil { self.viewModel.jobs.count == 2 }
        #expect(viewModel.jobs.map(\.sourceURL) == [first, second])
        #expect(viewModel.jobs.map { $0.model?.id } == ["test", "test"])
        #expect(viewModel.pendingMediaURLs.isEmpty)
    }

    @Test func cancellingModelSetupDiscardsWaitingMedia() async throws {
        let discarded = try makeFile("discarded.wav")
        viewModel.addFiles([discarded])
        viewModel.resolveMissingModels(setUp: false)
        #expect(!viewModel.isMissingModels)
        #expect(viewModel.pendingMediaURLs.isEmpty)
        try installTestModel()
        library.reload()
        let kept = try makeFile("kept.wav")
        viewModel.addFiles([kept])
        try await waitUntil { !self.viewModel.jobs.isEmpty }
        #expect(viewModel.jobs.map(\.sourceURL) == [kept])
    }

    @Test func cancellingLaterModelSetupKeepsPreviouslyConfirmedMedia() async throws {
        let confirmed = try makeFile("confirmed.wav")
        let discarded = try makeFile("discarded.wav")
        viewModel.addFiles([confirmed])
        viewModel.resolveMissingModels(setUp: true)
        viewModel.addFiles([discarded])
        #expect(viewModel.isMissingModels)

        viewModel.resolveMissingModels(setUp: false)
        #expect(!viewModel.isMissingModels)
        #expect(viewModel.pendingMediaURLs == [confirmed])
        try installTestModel()
        library.reload()
        try await waitUntil { !self.viewModel.jobs.isEmpty }
        #expect(viewModel.jobs.map(\.sourceURL) == [confirmed])
        #expect(viewModel.pendingMediaURLs.isEmpty)
    }

    private func installTestModel() throws {
        let directory = folder.appendingPathComponent("test")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = #"{"id":"test","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate"}"#
        try Data(configuration.utf8).write(to: directory.appendingPathComponent(ModelCatalog.configurationFileName))
    }

    @Test func anotherOpenEventCannotReplaceThePromptAlreadyOnScreen() async throws {
        let first = try makeFile("a.srt")
        let second = try makeFile("b.srt")
        viewModel.addFiles([try makeFile("a.wav")])
        viewModel.addFiles([try makeFile("b.wav")])
        #expect(viewModel.pendingSubtitleChoice?.mediaWithSubtitles.first?.subtitleURL == first)
        viewModel.resolveSubtitleChoice(.cancel)
        #expect(viewModel.pendingSubtitleChoice?.mediaWithSubtitles.first?.subtitleURL == second)
        viewModel.resolveSubtitleChoice(.editSubtitles)
        try await waitUntil { self.viewModel.selectedJob?.sourceURL == second }
        #expect(viewModel.pendingSubtitleChoice == nil)
    }

    @Test func editsSurviveImmediateReselectionAndSaveAllAndFailedSavesStayDirty() async throws {
        let file = try makeFile("a.srt")
        viewModel.addFiles([file])
        try await waitUntil { self.viewModel.selectedJob != nil }
        let job = try #require(viewModel.selectedJob)
        var lines = job.segments
        for text in ["first", "second", "latest"] {
            lines[0].text = text
            viewModel.updateSubtitles(of: job.id, to: lines)
        }
        viewModel.select(jobID: nil)
        viewModel.select(jobID: job.id)
        #expect(viewModel.selectedJob?.segments == lines)
        #expect(!viewModel.hasFinishedJobs)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await self.viewModel.saveAllSubtitles() }
        #expect(viewModel.unsavedJobIDs == [job.id])
        try FileManager.default.removeItem(at: file)
        try await viewModel.saveAllSubtitles()
        #expect(viewModel.unsavedJobIDs.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("latest"))
    }

    @Test func equalRunCountsStillRepresentSeparateRuns() async throws {
        let activity = ActivityViewModel(queue: queue)
        let config = JobQueue.Configuration(engine: .init(modelsDirectory: folder, backend: .whisperCpp, concurrentChunkCount: 1),
                                            output: .init(formats: [.srt], directory: nil))
        var last: ActivityViewModel.RunSummary?
        for name in ["a.srt", "b.srt"] {
            await queue.addSubtitleTranslations([(try makeFile(name), nil)])
            await queue.start(configuration: config)
            try await waitUntil { activity.finishedRun != last }
            #expect(activity.finishedRun?.failed == 1)
            #expect(!activity.isBusy)
            last = activity.finishedRun
        }
    }

    @Test func addingOnlyUnsupportedFilesSaysSo() throws {
        viewModel.addFiles([try makeFile("notes.txt")])
        #expect(viewModel.foundNothingToAdd)
        #expect(viewModel.jobs.isEmpty)
        viewModel.dismissNothingToAdd()
        #expect(!viewModel.foundNothingToAdd)
    }

    @Test func addingAnOpenSubtitleFileAgainShowsIt() async throws {
        let file = try makeFile("a.srt")
        viewModel.addFiles([file])
        try await waitUntil { self.viewModel.selectedJob != nil }
        let opened = viewModel.selectedJobID
        viewModel.select(jobID: nil)
        viewModel.addFiles([file])
        try await waitUntil { self.viewModel.selectedJobID == opened }
        #expect(viewModel.jobs.count == 1)
    }

    @Test func aFileThatCouldNotBeReadOpensOnRetry() async throws {
        let file = folder.appendingPathComponent("late.srt")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        _ = await queue.openSubtitles([(file, nil)])
        try await waitUntil { !self.viewModel.jobs.isEmpty }
        let failed = try #require(viewModel.jobs.first)
        #expect(viewModel.canRetry(jobID: failed.id))
        try FileManager.default.removeItem(at: file)
        _ = try makeFile("late.srt")
        viewModel.retry(jobID: failed.id)
        try await waitUntil { self.viewModel.selectedJob?.status == .completed }
        #expect(viewModel.jobs.count == 1)
        #expect(viewModel.selectedJob?.segments.map(\.text) == ["original"])
    }

    @Test func answersForAFileNoLongerShownReachItsLinesButNotEditedOnes() async throws {
        let file = folder.appendingPathComponent("a.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\none\n\n2\n00:00:01,000 --> 00:00:02,000\ntwo\n".write(to: file, atomically: true, encoding: .utf8)
        viewModel.addFiles([file])
        try await waitUntil { self.viewModel.selectedJob != nil }
        let job = try #require(viewModel.selectedJob)
        let sent = job.segments
        var answered = sent
        answered[0].text = "uno"
        answered[1].text = "dos"
        var edited = sent
        edited[1].text = "edited"
        viewModel.updateSubtitles(of: job.id, to: edited)
        viewModel.select(jobID: nil)
        viewModel.applyRetranslation(answered, sentLines: sent, to: job.id)
        #expect(viewModel.jobs.first?.segments.map(\.text) == ["uno", "edited"])
        #expect(viewModel.unsavedJobIDs == [job.id])
    }
}
