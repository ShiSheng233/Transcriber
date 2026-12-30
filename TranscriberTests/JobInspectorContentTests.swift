import Foundation
import Testing
import TranscriberCore

struct JobInspectorContentTests {
    private let source = URL(filePath: "/nonexistent/movie.srt")

    private func nextStep(_ job: Job, isEdited: Bool = false, isQueueRunning: Bool = false, canRetry: Bool = true) -> JobInspectorContent.NextStep? {
        JobInspectorContent(job: job, isEdited: isEdited, isQueueRunning: isQueueRunning, canRetry: canRetry, selectedModelID: nil).nextStep
    }

    @Test func offersTheOneThingToDoNext() {
        var job = Job(subtitlesAt: source, mediaURL: nil)
        #expect(nextStep(job) == .start)
        #expect(nextStep(job, isQueueRunning: true) == .cancel)
        job.status = .refining(completedBatches: 1, totalBatches: 3)
        #expect(nextStep(job) == .cancel)
        job.status = .exporting
        #expect(nextStep(job) == nil)
        job.status = .failed(message: "no key")
        #expect(nextStep(job) == nil)
        job.status = .cancelled
        #expect(nextStep(job) == .retry)
        #expect(nextStep(job, canRetry: false) == nil)
        job.status = .completed
        job.outputURLs = [source]
        #expect(nextStep(job) == .showSubtitles)
        #expect(nextStep(job, isEdited: true) == .save)
    }

    @Test func anOpenedSubtitleFileCanBeShownInFinder() {
        var job = Job(editing: source, mediaURL: nil, lines: TestLines.three)
        #expect(nextStep(job) == .showSubtitles)
        #expect(nextStep(job, isEdited: true) == .save)
        job = Job(editing: source, mediaURL: nil, lines: [])
        job.outputURLs = []
        #expect(nextStep(job) == nil)
    }

    @Test func aFailuresRemedyIsLeftToTheBanner() {
        var job = Job(subtitlesAt: source, mediaURL: nil)
        job.status = .failed(message: "disk full")
        job.pendingOutputURLs = [source]
        #expect(nextStep(job) == nil)
    }

    @Test func factsLeaveOutWhatIsNotKnown() {
        var job = Job(editing: source, mediaURL: nil, lines: [])
        func facts() -> [String] {
            JobInspectorContent(job: job, isEdited: false, isQueueRunning: false, canRetry: false, selectedModelID: nil).facts.map { "\($0.name): \($0.value)" }
        }
        #expect(facts() == [])
        job.segments = Array(TestLines.three.prefix(2))
        job.translationLanguage = "English"
        #expect(facts() == ["Translated into: English", "Subtitles: 2"])
    }
}
