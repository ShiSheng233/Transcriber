import Foundation
import JobQueue
import Testing
import TranscriberCore

struct ActivityViewModelTests {
    private static let timeout = Duration.seconds(2)
    private static let pollInterval = Duration.milliseconds(10)

    private func waitForEntries(_ count: Int, in activity: ActivityViewModel) async throws {
        let deadline = ContinuousClock.now + Self.timeout
        while activity.entries.count < count {
            try #require(ContinuousClock.now < deadline, "Activity did not receive the queue log")
            try await Task.sleep(for: Self.pollInterval)
        }
    }

    @Test func historyAndLiveErrorsStayInOrderWhenDetailsAreRestored() async throws {
        let queue = JobQueue()
        let queued = URL(filePath: "/nonexistent/TranscriberTests/queued.srt")
        await queue.addSubtitleTranslations([(queued, nil)])
        let activity = ActivityViewModel(queue: queue)
        try await waitForEntries(1, in: activity)
        let detail = try #require(activity.visibleEntries.first)
        #expect(detail.message.contains(queued.lastPathComponent))
        activity.setShowsDetails(false)
        #expect(activity.visibleEntries.isEmpty)

        let missing = URL(filePath: "/nonexistent/TranscriberTests/missing.srt")
        _ = await queue.openSubtitles([(missing, nil)])
        try await waitForEntries(2, in: activity)
        let failure = try #require(activity.visibleEntries.first)
        #expect(failure.message.contains(missing.lastPathComponent))
        #expect(activity.visibleEntries == [failure])
        activity.setShowsDetails(true)
        #expect(activity.visibleEntries == [detail, failure])
    }

    @Test func clearRemovesHiddenHistoryAndKeepsReceivingNewActivity() async throws {
        let queue = JobQueue()
        let activity = ActivityViewModel(queue: queue)
        let first = URL(filePath: "/nonexistent/TranscriberTests/first.srt")
        let next = URL(filePath: "/nonexistent/TranscriberTests/next.srt")
        await queue.addSubtitleTranslations([(first, nil)])
        try await waitForEntries(1, in: activity)
        activity.setShowsDetails(false)
        activity.clear()
        activity.setShowsDetails(true)
        #expect(activity.visibleEntries.isEmpty)

        await queue.addSubtitleTranslations([(next, nil)])
        try await waitForEntries(1, in: activity)
        let entry = try #require(activity.visibleEntries.first)
        #expect(entry.message.contains(next.lastPathComponent))
        #expect(activity.visibleEntries == [entry])
    }
}
