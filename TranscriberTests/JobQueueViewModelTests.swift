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
    private let viewModel: JobQueueViewModel

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(userDefaults: defaults)
        let root = folder
        settings.update { $0.modelsDirectory = root }
        viewModel = JobQueueViewModel(queue: queue, settingsStore: settings, apiKeyStore: Keys(), library: ModelLibrary(settingsStore: settings))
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

    @Test func jobSummariesAreSeparatedByPunctuation() async throws {
        let opened = try makeFile("a.srt")
        viewModel.addFiles([opened])
        try await waitUntil { self.viewModel.selectedJob != nil }
        #expect(viewModel.rows.first?.shortStatus.hasPrefix("Subtitles: ") == true)

        let ids = await queue.addSubtitleTranslations(
            [(try makeFile("b.srt"), nil)], lines: [TestLines.line(0, 1_000, "a"), TestLines.line(2_000, 3_000, "b")]
        )
        try await waitUntil { self.viewModel.rows.count == 2 }
        viewModel.select(jobID: ids.first)
        #expect(viewModel.rows.last?.shortStatus == "Translation: Waiting")
        #expect(viewModel.windowSubtitle == "Translation, 2 subtitles")
    }

    @Test func noModelsStillOpensSubtitleFiles() async throws {
        let subtitle = try makeFile("a.srt")
        viewModel.addFiles([subtitle, try makeFile("b.wav")])
        #expect(viewModel.isMissingModels)
        try await waitUntil { self.viewModel.selectedJob?.sourceURL == subtitle }
        #expect(viewModel.jobs.map(\.sourceURL) == [subtitle])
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
