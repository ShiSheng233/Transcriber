import Foundation
import Testing
import TranscriberCore

struct JobInspectorContentTests {
    private let source = URL(filePath: "/nonexistent/movie.srt")

    private func nextStep(_ job: Job, isEdited: Bool = false, isQueueRunning: Bool = false, canRetry: Bool = true) -> JobInspectorContent.NextStep? {
        JobInspectorContent(job: job, isEdited: isEdited, isQueueRunning: isQueueRunning, canRetry: canRetry).nextStep
    }

    @Test func offersTheOneThingToDoNext() {
        var job = Job(subtitlesAt: source, mediaURL: nil)
        #expect(nextStep(job) == .start)
        #expect(nextStep(job, isQueueRunning: true) == .cancel)
        job.status = .refining(completedBatches: 1, totalBatches: 3)
        #expect(nextStep(job) == .cancel)
        job.status = .failed(message: "no key")
        #expect(nextStep(job) == .retry)
        #expect(nextStep(job, canRetry: false) == nil)
        job.status = .completed
        job.outputURLs = [source]
        #expect(nextStep(job) == .showSubtitles)
        #expect(nextStep(job, isEdited: true) == .save)
    }

    @Test func subtitlesThatCouldNotBeWrittenAreSavedNotMadeAgain() {
        var job = Job(subtitlesAt: source, mediaURL: nil)
        job.status = .failed(message: "disk full")
        job.pendingOutputURLs = [source]
        #expect(nextStep(job) == .save)
    }

    @Test func factsLeaveOutWhatIsNotKnown() {
        var job = Job(editing: source, mediaURL: nil, lines: [])
        func facts(_ job: Job) -> [String] {
            JobInspectorContent(job: job, isEdited: false, isQueueRunning: false, canRetry: false).facts.map { "\($0.name): \($0.value)" }
        }
        #expect(nextStep(job) == .translate)
        #expect(facts(job) == ["Task: Editing"])
        job.segments = Array(TestLines.three.prefix(2))
        job.translationLanguage = "English"
        #expect(facts(job) == ["Task: Editing", "Translated into: English"])

        var translation = Job(subtitlesAt: source, mediaURL: nil)
        translation.segments = job.segments
        #expect(facts(translation) == ["Task: Translation", "Subtitles: 2"])
    }
}
