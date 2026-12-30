import Foundation
import JobQueue
import Testing
import TranscriberCore

struct ActivityViewModelTests {
    private static let timeout = Duration.seconds(2)
    private static let pollInterval = Duration.milliseconds(10)

    @Test func theActivityBarReportsParallelRecognitionWithoutCountingWaitingLLMSteps() {
        let speech = JobStatus.transcribing(completedChunks: 2, totalChunks: 5)
        let refining = JobStatus.refining(completedBatches: 0, totalBatches: 1)
        #expect(ActivityViewModel.positionText(for: [speech]) == nil)
        #expect(ActivityViewModel.positionText(for: [.completed, speech, .queued]) == "2 of 3")
        #expect(ActivityViewModel.positionText(for: [.completed, speech, .decodingAudio, .queued]) == "2 in parallel")
        #expect(ActivityViewModel.positionText(for: [refining, refining, .detectingSpeech, speech]) == "+ 2 transcribing")
        #expect(ActivityViewModel.positionText(for: [refining, refining, speech]) == "1 of 3")
    }

    private func waitForEntries(_ count: Int, in activity: ActivityViewModel) async throws {
        let deadline = ContinuousClock.now + Self.timeout
        while activity.entries.count < count {
            try #require(ContinuousClock.now < deadline, "Activity did not receive the queue log")
            try await Task.sleep(for: Self.pollInterval)
        }
    }

    @Test func theStatusBarDoesNotRepeatWhatTheListShows() async throws {
        let queue = JobQueue()
        let activity = ActivityViewModel(queue: queue)
        _ = await queue.openSubtitles([(URL(filePath: "/nonexistent/TranscriberTests/missing.srt"), nil)])
        try await waitForEntries(1, in: activity)
        let deadline = ContinuousClock.now + Self.timeout
        while activity.latestLevel != nil {
            try #require(ContinuousClock.now < deadline, "Activity did not receive the failed job")
            try await Task.sleep(for: Self.pollInterval)
        }
        #expect(activity.idleText.isEmpty)
    }

    @Test func historyAndLiveErrorsStayInOrderWhenDetailsAreRestored() async throws {
        let queue = JobQueue()
        let queued = URL(filePath: "/nonexistent/TranscriberTests/queued.srt")
        await queue.addSubtitleTranslations([(queued, nil)])
        let activity = ActivityViewModel(queue: queue)
        try await waitForEntries(1, in: activity)
        let detail = try #require(activity.visibleEntries.first)
        #expect(detail.message.contains(queued.lastPathComponent))
        activity.setScope(.steps)
        #expect(activity.visibleEntries.isEmpty)

        let missing = URL(filePath: "/nonexistent/TranscriberTests/missing.srt")
        _ = await queue.openSubtitles([(missing, nil)])
        try await waitForEntries(2, in: activity)
        let failure = try #require(activity.visibleEntries.first)
        #expect(failure.message.contains(missing.lastPathComponent))
        #expect(activity.visibleEntries == [failure])
        activity.setScope(.everything)
        #expect(activity.visibleEntries == [detail, failure])
    }

    @Test func clearRemovesHiddenHistoryAndKeepsReceivingNewActivity() async throws {
        let queue = JobQueue()
        let activity = ActivityViewModel(queue: queue)
        let first = URL(filePath: "/nonexistent/TranscriberTests/first.srt")
        let next = URL(filePath: "/nonexistent/TranscriberTests/next.srt")
        await queue.addSubtitleTranslations([(first, nil)])
        try await waitForEntries(1, in: activity)
        activity.setScope(.steps)
        activity.clear()
        activity.setScope(.everything)
        #expect(activity.visibleEntries.isEmpty)

        await queue.addSubtitleTranslations([(next, nil)])
        try await waitForEntries(1, in: activity)
        let entry = try #require(activity.visibleEntries.first)
        #expect(entry.message.contains(next.lastPathComponent))
        #expect(activity.visibleEntries == [entry])
    }

    @Test func logGroupsEntriesByFileAndNarrowsToIssuesAndSearch() async throws {
        let queue = JobQueue()
        let activity = ActivityViewModel(queue: queue)
        let queued = URL(filePath: "/nonexistent/TranscriberTests/queued.srt")
        let missing = URL(filePath: "/nonexistent/TranscriberTests/missing.srt")
        await queue.addSubtitleTranslations([(queued, nil)])
        _ = await queue.openSubtitles([(missing, nil)])
        try await waitForEntries(2, in: activity)
        let deadline = ContinuousClock.now + Self.timeout
        func headings() -> [String] {
            activity.logItems.compactMap { if case .file(_, let name) = $0 { name } else { nil } }
        }
        while headings() != ["queued.srt", "missing.srt"] {
            try #require(ContinuousClock.now < deadline, "File names did not arrive")
            try await Task.sleep(for: Self.pollInterval)
        }
        #expect(activity.logItems.compactMap(\.entry) == activity.entries)
        #expect(activity.logSummary == "2 entries, 1 issue")
        #expect(activity.entries.map(activity.message(of:)).allSatisfy { !$0.contains(".srt:") })
        #expect(activity.message(of: activity.entries[0]) == "Queued for translation")

        activity.setScope(.issues)
        #expect(headings() == ["missing.srt"])
        activity.setScope(.everything)
        activity.search("QUEUED")
        #expect(headings() == ["queued.srt"])
        activity.search("no such text")
        #expect(activity.logItems.isEmpty)
    }
}
