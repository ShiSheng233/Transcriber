import AudioOverview
import CoreMedia
import Foundation
import Testing
import TranscriberCore

/// The detail pane's remembered choices, kept in a defaults suite of the
/// test's own (never the app's), and what showing a job does.
final class JobDetailViewModelTests {
    private let suiteName = "TranscriberTests.JobDetail.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let loader = WaveformLoader()

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
    }

    isolated deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeViewModel() -> JobDetailViewModel {
        JobDetailViewModel(userDefaults: defaults, waveformLoader: loader)
    }

    private static let mediaURL = URL(filePath: "/nonexistent/TranscriberTests/film.mp4")

    private static func editingJob(lines: [TimedText] = TestLines.three, mediaURL: URL? = mediaURL) -> Job {
        Job(editing: URL(filePath: "/nonexistent/TranscriberTests/film.srt"), mediaURL: mediaURL, lines: lines)
    }

    @Test func startsWithThePlayerAndTheOriginalTextOnly() {
        let detail = makeViewModel()
        #expect(detail.showsPlayer)
        #expect(!detail.isTimingModeOn)
        #expect(!detail.showsEditingTools)
        #expect(detail.editor.prefersSourceColumn)
        #expect(detail.editor.checksSpellingWhileTyping)
        #expect(detail.playerVolume == 1)
        #expect(!detail.isPlayerMuted)
    }

    @Test func togglesAreRememberedForTheNextLaunch() {
        let detail = makeViewModel()
        detail.togglePlayer()
        detail.toggleTimingMode()
        detail.toggleEditingTools()
        detail.toggleSourceColumn()
        detail.toggleSpellingWhileTyping()
        let relaunched = makeViewModel()
        #expect(!relaunched.showsPlayer)
        #expect(relaunched.isTimingModeOn)
        #expect(relaunched.showsEditingTools)
        #expect(!relaunched.editor.prefersSourceColumn)
        #expect(!relaunched.editor.checksSpellingWhileTyping)
        relaunched.toggleTimingMode()
        #expect(!makeViewModel().isTimingModeOn)
    }

    @Test func theSpectrogramChoiceIsRemembered() {
        let detail = makeViewModel()
        #expect(!detail.waveform.showsSpectrogram)
        detail.toggleSpectrogram()
        #expect(detail.waveform.showsSpectrogram)
        let relaunched = makeViewModel()
        #expect(relaunched.waveform.showsSpectrogram)
        relaunched.toggleSpectrogram()
        #expect(!makeViewModel().waveform.showsSpectrogram)
    }

    @Test func theCommitAndAdvanceChoiceIsRemembered() {
        let detail = makeViewModel()
        #expect(!detail.waveform.isCommitAndAdvanceOn)
        detail.toggleCommitAndAdvance()
        #expect(defaults.bool(forKey: "UsesCommitAndAdvanceTiming"))
        let relaunched = makeViewModel()
        #expect(relaunched.waveform.isCommitAndAdvanceOn)
        relaunched.toggleCommitAndAdvance()
        #expect(!makeViewModel().waveform.isCommitAndAdvanceOn)
    }

    @Test func leavingCommitAndAdvanceOrHidingTheWaveformDiscardsTheDraft() {
        let detail = makeViewModel()
        detail.show(Self.editingJob())
        detail.toggleTimingMode()
        detail.toggleCommitAndAdvance()
        detail.editor.select([0])
        detail.editor.previewEnd(of: 0, to: AudioTime(milliseconds: 1_200), movesNeighbours: false)
        #expect(detail.editor.hasTimingPreview)
        detail.toggleCommitAndAdvance()
        #expect(!detail.editor.hasTimingPreview)
        #expect(detail.editor.displayedLines == TestLines.three)

        detail.toggleCommitAndAdvance()
        detail.editor.previewEnd(of: 0, to: AudioTime(milliseconds: 1_300), movesNeighbours: false)
        #expect(detail.editor.hasTimingPreview)
        detail.toggleTimingMode()
        #expect(!detail.editor.hasTimingPreview)
        #expect(detail.editor.displayedLines == TestLines.three)
        #expect(detail.waveform.isCommitAndAdvanceOn)
    }

    @Test func spatialSubtitlesAreOptInAndTheChoiceIsRemembered() {
        let detail = makeViewModel()
        #expect(!detail.isSpatialStageEnabled)
        detail.toggleSpatialStage()
        #expect(detail.isSpatialStageEnabled)
        let relaunched = makeViewModel()
        #expect(relaunched.isSpatialStageEnabled)
        relaunched.toggleSpatialStage()
        #expect(!makeViewModel().isSpatialStageEnabled)
    }

    @Test func spatialPreviewStaysCenteredWithoutAnalyzedAudio() {
        let detail = makeViewModel()
        detail.show(Self.editingJob(mediaURL: nil))
        detail.toggleSpatialStage()
        #expect(detail.currentSpatialPlacement == nil)
        #expect(detail.currentSpatialPan == nil)
    }

    @Test func hidingThePlayerPreventsAndCancelsSpatialAnalysis() throws {
        let detail = makeViewModel()
        detail.togglePlayer()
        detail.toggleSpatialStage()
        detail.show(Self.editingJob())
        #expect(!detail.showsVideo)
        #expect(detail.spatialAnalysisTask == nil)

        detail.togglePlayer()
        let analysis = try #require(detail.spatialAnalysisTask)
        #expect(!analysis.isCancelled)
        detail.togglePlayer()
        #expect(analysis.isCancelled)
        #expect(detail.spatialAnalysisTask == nil)

        detail.show(Self.editingJob())
        #expect(detail.spatialAnalysisTask == nil)
    }

    @Test func spatialAnalysisWaitsForFinalCuesAndRestartsOnlyForTimingChanges() throws {
        let detail = makeViewModel()
        detail.toggleSpatialStage()
        var job = Self.editingJob()
        job.status = .transcribing(completedChunks: 1, totalChunks: 3)
        detail.show(job)
        #expect(detail.spatialAnalysisTask == nil)
        job.status = .refining(completedBatches: 1, totalBatches: 2)
        detail.show(job)
        #expect(detail.spatialAnalysisTask == nil)
        job.status = .completed
        detail.show(job)
        let initial = try #require(detail.spatialAnalysisTask)
        detail.editor.select([0])
        detail.editor.setText("edited")
        #expect(detail.spatialAnalysisTask == initial)
        detail.editor.shift(byMilliseconds: 100)
        #expect(initial.isCancelled)
        let shifted = try #require(detail.spatialAnalysisTask)
        detail.editor.shift(byMilliseconds: 100)
        #expect(shifted.isCancelled)
        detail.show(nil)
        #expect(detail.spatialAnalysisTask == nil)
    }

    @Test func playerVolumeAndMuteAreRemembered() {
        makeViewModel().setPlayerVolume(0.25, isMuted: true)
        let relaunched = makeViewModel()
        #expect(relaunched.playerVolume == 0.25)
        #expect(relaunched.isPlayerMuted)
        // A volume of zero is kept, not taken for "never set".
        relaunched.setPlayerVolume(0, isMuted: false)
        #expect(makeViewModel().playerVolume == 0)
    }

    @Test func timingModeShowsTheWaveformInsteadOfTheVideo() {
        let detail = makeViewModel()
        detail.show(Self.editingJob())
        #expect(detail.showsVideo)
        #expect(!detail.showsWaveform)
        #expect(!detail.waveform.isLoading)
        detail.toggleTimingMode()
        #expect(!detail.showsVideo)
        #expect(detail.showsWaveform)
        #expect(detail.waveform.isLoading)
        // Hiding the player keeps the waveform's sound.
        detail.togglePlayer()
        #expect(detail.playerURL == Self.mediaURL)
        detail.toggleTimingMode()
        #expect(detail.playerURL == nil)
        #expect(!detail.waveform.isLoading)
    }

    @Test func aSubtitleFileWithoutMediaHasNothingToPlay() {
        let detail = makeViewModel()
        detail.toggleTimingMode()
        detail.show(Self.editingJob(mediaURL: nil))
        #expect(!detail.canUseTimingMode)
        #expect(!detail.showsPlayerArea)
        #expect(!detail.waveform.isLoading)
    }

    @Test func theVideosFramesAreReadWhileTheVideoOrTheWaveformShows() {
        let detail = makeViewModel()
        detail.show(Self.editingJob())
        #expect(detail.videoFrames.availability != .notRead)
        detail.togglePlayer()
        #expect(detail.videoFrames.availability == .notRead)
        #expect(detail.videoFramesUnavailableReason == "Show video or turn on Timing Mode to load keyframes.")
        detail.toggleTimingMode()
        #expect(detail.videoFrames.availability != .notRead)
    }

    @Test func subtitlesWithoutMediaHaveNoFrames() {
        let detail = makeViewModel()
        detail.show(Self.editingJob(mediaURL: nil))
        #expect(detail.videoFrames.availability == .notRead)
        #expect(detail.videoFramesUnavailableReason == "These subtitles have no video.")
    }

    @Test func automaticFrameReadsWaitForProcessingUnlessTimingToolsAreShown() {
        let detail = makeViewModel()
        var job = Self.editingJob()
        job.status = .decodingAudio
        detail.show(job)
        #expect(detail.videoFrames.availability == .notRead)
        detail.toggleEditingTools()
        #expect(detail.videoFrames.availability == .reading)
        detail.toggleEditingTools()
        #expect(detail.videoFrames.availability == .notRead)
        job.status = .completed
        detail.show(job)
        #expect(detail.videoFrames.availability == .reading)
        detail.show(Self.editingJob(mediaURL: URL(filePath: "/nonexistent/TranscriberTests/song.wav")))
        #expect(detail.videoFrames.availability == .noVideo)
        #expect(detail.videoFramesUnavailableReason == "This file has no video.")
    }

    @Test func editsToTheShownJobAreReportedWithItsID() {
        let detail = makeViewModel()
        let job = Self.editingJob()
        var reported: (UUID, [TimedText])?
        detail.onEdit = { jobID, lines, _ in reported = (jobID, lines) }
        detail.show(job)
        #expect(detail.editor.isEditable)
        detail.editor.select([0])
        detail.editor.setText("edited")
        #expect(reported?.0 == job.id)
        #expect(reported?.1.first?.text == "edited")
    }

    @Test func undoReportsTheOldOriginalForBilingualExport() {
        let detail = makeViewModel()
        let manager = UndoManager()
        detail.editor.undoManager = manager
        var job = Self.editingJob(lines: [TestLines.line(0, 1_000, "one")], mediaURL: nil)
        job.writesOriginalLines = true
        job.linesBeforeLanguageModel = [TestLines.line(0, 1_000, "いち")]
        detail.show(job)
        detail.onEdit = { jobID, lines, originals in
            #expect(jobID == job.id)
            job.segments = lines
            if let originals { job.linesBeforeLanguageModel = originals }
        }
        manager.step {
            detail.editor.applyRetranscription(
                [TestLines.line(0, 1_000, "two")], sentLines: job.segments, newLineIndices: [0],
                originals: [TestLines.line(0, 1_000, "に")]
            )
        }
        #expect(job.originalsToWrite(for: job.segments) == ["に"])
        manager.undo()
        #expect(job.segments.first?.text == "one")
        #expect(job.originalsToWrite(for: job.segments) == ["いち"])
        manager.redo()
        #expect(job.segments.first?.text == "two")
        #expect(job.originalsToWrite(for: job.segments) == ["に"])
    }

    @Test func theSubtitleUnderThePlayheadIsShownOverTheVideo() {
        let detail = makeViewModel()
        detail.show(Self.editingJob())
        detail.playbackTimeChanged(to: 2.5)
        #expect(detail.currentSubtitle == "two")
        // A player without a time yet changes nothing.
        detail.playbackTimeChanged(to: .nan)
        #expect(detail.currentSubtitle == "two")
        detail.playbackTimeChanged(to: 1.5)
        #expect(detail.currentSubtitle == nil)
    }

    @Test func pausedSubtitleFollowsEditsUndoAndMediaChanges() {
        let detail = makeViewModel()
        let undoManager = UndoManager()
        detail.editor.undoManager = undoManager
        detail.show(Self.editingJob())
        detail.playbackTimeChanged(to: 2.5)
        detail.editor.select([0])
        undoManager.step { detail.editor.delete() }
        #expect(detail.currentSubtitle == "two")
        #expect(detail.editor.playingIndex == 0)
        undoManager.step { detail.editor.delete() }
        #expect(detail.currentSubtitle == nil)
        undoManager.undo()
        #expect(detail.currentSubtitle == "two")
        detail.show(Self.editingJob())
        #expect(detail.editor.playingIndex == 1)
        detail.show(Self.editingJob(mediaURL: Self.mediaURL.appendingPathExtension("mov")))
        #expect(detail.currentSubtitle == nil)
        #expect(detail.editor.playbackTime == .zero)
    }

    @Test func unloadingThePlayerClearsItsPositionAndAnyUncommittedDrag() {
        let detail = makeViewModel()
        detail.show(Self.editingJob())
        detail.toggleTimingMode()
        detail.editor.select([0])
        detail.playbackTimeChanged(to: 2.5)
        detail.editor.previewShift(by: AudioTime(seconds: 1))
        detail.toggleTimingMode()
        #expect(detail.editor.timingPreview == nil)
        detail.togglePlayer()
        detail.playbackTimeChanged(to: 2.5)
        #expect(detail.editor.playbackTime == .zero)
        #expect(detail.currentSubtitle == nil)
    }

    @Test func theShownJobsLanguageIsTheSpellCheckers() {
        let detail = makeViewModel()
        detail.show(Self.editingJob(), subtitleLanguage: "en")
        #expect(detail.editor.spellingLanguage == "en")
        detail.show(nil)
        #expect(detail.editor.spellingLanguage == nil)
    }

    @Test func thePlayheadWhilePlayingDoesNotReachAFrameEarly() {
        let detail = makeViewModel()
        let justBefore = 0.1 - 0.000_02
        #expect(detail.playheadTime(playingAt: justBefore) == AudioTime(samples: 1_599))
        #expect(detail.playheadTime(playingAt: -1) == .zero)
    }

    @Test func aFrameSeekIsAlmostHalfASampleInAndReadsBackAsItsTime() {
        let detail = makeViewModel()
        for sample in Array(0..<10_000) + Array(100_000_000..<100_010_000) {
            let target = detail.seekTarget(for: AudioTime(samples: sample))
            #expect(target == CMTime(value: CMTimeValue(sample) * 1_000 + 499, timescale: 16_000_000))
            #expect(AudioTime(seconds: target.seconds) == AudioTime(samples: sample))
        }
    }

    @Test func showingNothingClearsTheEditor() {
        let detail = makeViewModel()
        detail.show(Self.editingJob(lines: []))
        #expect(detail.subtitlesPlaceholder == "No speech was found in this file.")
        detail.show(nil)
        #expect(!detail.hasSelection)
        #expect(detail.editor.lines.isEmpty)
        #expect(!detail.editor.isEditable)
        #expect(detail.subtitlesPlaceholder == nil)
    }

    @Test func stepsThroughAVariableFrameRateVideosOwnFrames() async throws {
        // H.264's maximum keyframe interval does not guarantee which frames
        // are keyframes. Use an exact index here and test real reads separately.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = VideoFramesCache(directory: directory)
        let video = directory.appendingPathComponent("variable.mov")
        try Data().write(to: video)
        let ms = { AudioTime(milliseconds: $0) }
        let frames = try #require(VideoFrames(frameTimes: [0, 100, 140, 180, 480, 580].map(ms), keyframeTimes: [.zero, ms(180)]))
        cache.store(frames, for: video)
        let detail = JobDetailViewModel(userDefaults: defaults, waveformLoader: loader, videoFramesLoader: VideoFramesLoader(diskCache: cache))
        #expect(detail.frameNumber(at: .zero) == nil)
        #expect(detail.frameTime(.nextFrame, from: .zero) == nil)
        detail.show(Self.editingJob(mediaURL: video))
        let deadline = ContinuousClock.now + .seconds(10)
        while detail.videoFrames.availability == .reading {
            try #require(ContinuousClock.now < deadline, "the frames were never read")
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(detail.videoFrames.frames == frames)

        #expect(detail.frameNumber(at: ms(479)) == 3)
        #expect(detail.frameTime(.nextFrame, from: ms(180)) == ms(480))
        #expect(detail.frameTime(.previousFrame, from: ms(480)) == ms(180))
        // From the middle of a held frame, not merely back to its start.
        #expect(detail.frameTime(.previousFrame, from: ms(300)) == ms(140))
        #expect(detail.frameTime(.previousFrame, from: .zero) == nil)
        #expect(detail.frameTime(.nextFrame, from: ms(580)) == nil)

        #expect(detail.frameTime(.nextKeyframe, from: .zero) == ms(180))
        #expect(detail.frameTime(.nextKeyframe, from: ms(180)) == nil)
        #expect(detail.frameTime(.previousKeyframe, from: ms(480)) == ms(180))
        #expect(detail.frameTime(.previousKeyframe, from: ms(180)) == .zero)
        #expect(detail.frameTime(.previousKeyframe, from: .zero) == nil)

        #expect(detail.frameDescription(at: ms(180)) == "Frame 3 (Keyframe)")
        #expect(detail.frameDescription(at: ms(480)) == "Frame 4")
    }
}
