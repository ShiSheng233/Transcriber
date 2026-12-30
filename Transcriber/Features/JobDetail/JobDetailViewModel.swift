import AudioOverview
import CoreMedia
import Foundation
import Observation
import TranscriberCore

/// The selected job: its media for the player, and its subtitles in the
/// editor (editable once the job is done).
@Observable
final class JobDetailViewModel {
    enum FrameStep {
        case previousFrame
        case nextFrame
        case previousKeyframe
        case nextKeyframe
    }

    private static let showsPlayerKey = "ShowsPlayer"
    private static let spatialStageKey = "ShowsSpatialStage"
    private static let timingModeKey = "ShowsTimingMode"
    private static let spectrogramKey = "ShowsSpectrogram"
    private static let commitAndAdvanceKey = "UsesCommitAndAdvanceTiming"
    private static let editingToolsKey = "ShowsEditingTools"
    private static let sourceColumnKey = "ShowsSourceColumn"
    private static let spellingWhileTypingKey = "ChecksSpellingWhileTyping"
    private static let playerVolumeKey = "PlayerVolume"
    private static let playerMutedKey = "PlayerMuted"
    private static let audioExtensions: Set<String> = ["mp3", "wav", "flac", "m4a", "aac", "ogg", "opus", "wma"]
    /// Give the player first access to a newly selected file. Opening the
    /// timing tools bypasses this delay and requests the frame index now.
    private static let frameReadDelay = Duration.milliseconds(250)
    private static let spatialAnalysisDelay = Duration.milliseconds(500)
    private let userDefaults: UserDefaults

    let editor: SubtitleEditorViewModel
    let waveform: WaveformViewModel
    let videoFrames: VideoFramesViewModel
    private(set) var mediaURL: URL?
    /// Off: only the subtitles; the media is not loaded at all.
    private(set) var showsPlayer: Bool
    private(set) var isSpatialStageEnabled: Bool
    /// The waveform and its timing tools; off: nothing is decoded for it.
    private(set) var isTimingModeOn: Bool
    /// The editor's action bar; off by default, opened from the window toolbar.
    private(set) var showsEditingTools: Bool
    /// The player's volume (0…1) and mute, kept between files and launches.
    private(set) var playerVolume: Float
    private(set) var isPlayerMuted: Bool
    private(set) var hasSelection = false
    /// Shown over the grid while it is empty.
    private(set) var subtitlesPlaceholder: String?
    private(set) var shownJobID: UUID?
    /// Edit or Translate for a subtitle file; nil for a transcription.
    private(set) var subtitleMode: JobQueueViewModel.SubtitleMode?

    private struct CueTime: Hashable {
        let start: AudioTime
        let end: AudioTime

        init(_ cue: TimedText) {
            start = cue.start
            end = cue.end
        }
    }

    private var spatialPlacements: [CueTime: SpatialPlacement] = [:]
    @ObservationIgnored private var hasFinalTimeline = false
    @ObservationIgnored private var spatialAnalysisURL: URL?
    @ObservationIgnored private var spatialAnalysisTimes: [CueTime] = []
    @ObservationIgnored private(set) var spatialAnalysisTask: Task<Void, Never>?

    /// Edits to the shown job, for the queue to keep.
    @ObservationIgnored var onEdit: (UUID, [TimedText], [TimedText]?) -> Void = { _, _, _ in }
    /// Switches the shown subtitle file to the other mode, with the editor's lines.
    @ObservationIgnored var onSwitchMode: (UUID, JobQueueViewModel.SubtitleMode, [TimedText]) -> Void = { _, _, _ in }

    init(
        userDefaults: UserDefaults = .standard,
        waveformLoader: WaveformLoader,
        videoFramesLoader: VideoFramesLoader = VideoFramesLoader(),
        spellChecker: (any SpellChecking)? = nil
    ) {
        self.userDefaults = userDefaults
        editor = SubtitleEditorViewModel(spellChecker: spellChecker, userDefaults: userDefaults)
        waveform = WaveformViewModel(loader: waveformLoader)
        videoFrames = VideoFramesViewModel(loader: videoFramesLoader)
        showsPlayer = userDefaults.object(forKey: Self.showsPlayerKey) == nil || userDefaults.bool(forKey: Self.showsPlayerKey)
        isSpatialStageEnabled = userDefaults.bool(forKey: Self.spatialStageKey)
        isTimingModeOn = userDefaults.bool(forKey: Self.timingModeKey)
        showsEditingTools = userDefaults.bool(forKey: Self.editingToolsKey)
        playerVolume = userDefaults.object(forKey: Self.playerVolumeKey) == nil ? 1 : userDefaults.float(forKey: Self.playerVolumeKey)
        isPlayerMuted = userDefaults.bool(forKey: Self.playerMutedKey)
        editor.setPrefersSourceColumn(userDefaults.object(forKey: Self.sourceColumnKey) == nil || userDefaults.bool(forKey: Self.sourceColumnKey))
        waveform.setShowsSpectrogram(userDefaults.bool(forKey: Self.spectrogramKey))
        waveform.setCommitAndAdvance(userDefaults.bool(forKey: Self.commitAndAdvanceKey))
        editor.setChecksSpellingWhileTyping(
            userDefaults.object(forKey: Self.spellingWhileTypingKey) == nil || userDefaults.bool(forKey: Self.spellingWhileTypingKey)
        )
        editor.onChange = { [weak self] lines, originals in
            guard let self else { return }
            updateSpatialAnalysis()
            if let jobID = shownJobID { onEdit(jobID, lines, originals) }
        }
    }

    deinit {
        spatialAnalysisTask?.cancel()
    }

    /// Remembers what the player's controls were set to.
    func setPlayerVolume(_ volume: Float, isMuted: Bool) {
        guard volume != playerVolume || isMuted != isPlayerMuted else { return }
        playerVolume = volume
        isPlayerMuted = isMuted
        userDefaults.set(volume, forKey: Self.playerVolumeKey)
        userDefaults.set(isMuted, forKey: Self.playerMutedKey)
    }

    /// Audio files get only the playback controls, no picture area.
    var isAudioOnly: Bool {
        mediaURL.map { Self.audioExtensions.contains($0.pathExtension.lowercased()) } ?? false
    }

    /// The video (or audio controls): shown unless hidden by the user, in
    /// timing mode, or with nothing to play (a subtitle file on its own).
    var showsVideo: Bool {
        showsPlayer && !isTimingModeOn && mediaURL != nil
    }

    /// The waveform takes the video's place in timing mode.
    var showsWaveform: Bool {
        isTimingModeOn && mediaURL != nil
    }

    /// Something to play is loaded: the video or the waveform is shown.
    var showsPlayerArea: Bool {
        showsVideo || showsWaveform
    }

    /// What the player should load: nothing while neither is shown.
    var playerURL: URL? {
        showsPlayerArea ? mediaURL : nil
    }

    /// The line being spoken, shown over the video.
    var currentSubtitle: String? {
        currentCue?.text
    }

    private var currentCue: TimedText? {
        editor.playingIndex.flatMap { editor.lines.indices.contains($0) ? editor.lines[$0] : nil }
    }

    var currentSpatialPlacement: SpatialPlacement? {
        guard isSpatialStageEnabled, let cue = currentCue else { return nil }
        return spatialPlacements[CueTime(cue)]
    }

    var currentSpatialPan: Double? {
        guard let placement = currentSpatialPlacement, let cue = currentCue,
              let position = editor.playbackPosition, cue.start < cue.end else { return nil }
        let progress = Double(position.samples - cue.start.samples) / Double(cue.end.samples - cue.start.samples)
        return placement.interpolatedPan(atProgress: progress)
    }

    /// Timing mode needs something to play.
    var canUseTimingMode: Bool {
        mediaURL != nil
    }

    func togglePlayer() {
        showsPlayer.toggle()
        userDefaults.set(showsPlayer, forKey: Self.showsPlayerKey)
        updateLoadedMedia()
    }

    func toggleSpatialStage() {
        isSpatialStageEnabled.toggle()
        userDefaults.set(isSpatialStageEnabled, forKey: Self.spatialStageKey)
        updateSpatialAnalysis()
    }

    private func updateSpatialAnalysis() {
        // Recognition and translation publish provisional lines as they go.
        // A spatial pass reads the entire audio track, so wait for final cues.
        let url = hasFinalTimeline && isSpatialStageEnabled && showsVideo && !editor.lines.isEmpty ? mediaURL : nil
        let lines = url == nil ? [] : editor.lines
        guard url != spatialAnalysisURL || !lines.elementsEqual(spatialAnalysisTimes, by: { CueTime($0) == $1 }) else { return }
        spatialAnalysisTask?.cancel()
        spatialAnalysisTask = nil
        if url != spatialAnalysisURL { spatialPlacements = [:] }
        spatialAnalysisURL = url
        spatialAnalysisTimes = lines.map(CueTime.init)
        guard let url else { return }

        spatialAnalysisTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.spatialAnalysisDelay) } catch { return }
            guard let placed = try? await StereoPanAnalyzer().analyzePreview(mediaAt: url, segments: lines),
                  !Task.isCancelled, let self else { return }
            var placements: [CueTime: SpatialPlacement] = [:]
            for cue in placed {
                if let placement = cue.spatialPlacement { placements[CueTime(cue)] = placement }
            }
            spatialPlacements = placements
        }
    }

    func toggleEditingTools() {
        showsEditingTools.toggle()
        userDefaults.set(showsEditingTools, forKey: Self.editingToolsKey)
        updateVideoFrames()
    }

    func toggleTimingMode() {
        isTimingModeOn.toggle()
        userDefaults.set(isTimingModeOn, forKey: Self.timingModeKey)
        updateLoadedMedia()
    }

    /// Timing mode's audio as a spectrogram or as peaks; off by default.
    func toggleSpectrogram() {
        let shows = !waveform.showsSpectrogram
        waveform.setShowsSpectrogram(shows)
        userDefaults.set(shows, forKey: Self.spectrogramKey)
    }

    func toggleCommitAndAdvance() {
        let on = !waveform.isCommitAndAdvanceOn
        waveform.setCommitAndAdvance(on)
        userDefaults.set(on, forKey: Self.commitAndAdvanceKey)
        if !on { editor.cancelTimingPreview() }
    }

    func toggleSourceColumn() {
        let prefers = !editor.prefersSourceColumn
        editor.setPrefersSourceColumn(prefers)
        userDefaults.set(prefers, forKey: Self.sourceColumnKey)
    }

    func toggleSpellingWhileTyping() {
        let checks = !editor.checksSpellingWhileTyping
        editor.setChecksSpellingWhileTyping(checks)
        userDefaults.set(checks, forKey: Self.spellingWhileTypingKey)
    }

    /// What timing reads from the media while the player is visible.
    private func updateLoadedMedia() {
        if playerURL == nil { editor.resetPlayback() }
        if !showsWaveform { editor.cancelTimingPreview() }
        waveform.show(showsWaveform ? mediaURL : nil)
        updateVideoFrames()
        updateSpatialAnalysis()
    }

    private func updateVideoFrames() {
        let needsFrames = showsWaveform || showsEditingTools
        let url = needsFrames || hasFinalTimeline || isAudioOnly ? playerURL : nil
        videoFrames.show(url, audioOnly: isAudioOnly, delay: needsFrames ? .zero : Self.frameReadDelay)
    }

    /// Why keyframe snapping and frame alignment are unavailable; `nil` when
    /// the video's frames are known.
    var videoFramesUnavailableReason: String? {
        guard mediaURL != nil else { return String(localized: "These subtitles have no video.") }
        if showsPlayerArea, videoFrames.availability == .notRead {
            return String(localized: "Show Editing Tools or turn on Timing Mode to load keyframes before processing finishes.")
        }
        return videoFrames.unavailableReason
    }

    /// The video frame on screen at `time`; `nil` until the frames are known.
    func frameNumber(at time: AudioTime) -> Int? {
        videoFrames.frames?.frame(shownAt: time)
    }

    /// "Frame 42", noting a keyframe; `nil` until the frames are known.
    func frameDescription(at time: AudioTime) -> String? {
        guard let frames = videoFrames.frames else { return nil }
        let frame = frames.frame(shownAt: time)
        return frames.keyframes.contains(frame)
            ? String(localized: "Frame \(String(frame)) (Keyframe)")
            : String(localized: "Frame \(String(frame))")
    }

    /// The playhead while playing at `seconds`, rounded down: rounding to the
    /// nearest sample would reach a frame that is not on screen yet.
    func playheadTime(playingAt seconds: Double) -> AudioTime {
        AudioTime(samples: Int(max(seconds, 0) * Double(AudioTime.sampleRate)))
    }

    /// Where to seek to show the frame appearing at `time`. Frame times are
    /// rounded to samples, so the frame can start almost half a sample later.
    /// Seeking that far in is inside the frame and still reads back as `time`.
    func seekTarget(for time: AudioTime) -> CMTime {
        let ticksPerSample: CMTimeValue = 1_000
        return CMTime(
            value: CMTimeValue(time.samples) * ticksPerSample + ticksPerSample / 2 - 1,
            timescale: CMTimeScale(AudioTime.sampleRate) * CMTimeScale(ticksPerSample))
    }

    /// When the frame that `step` leads to from `time` appears; `nil` when
    /// there is no such frame or the frames are not known.
    func frameTime(_ step: FrameStep, from time: AudioTime) -> AudioTime? {
        guard let frames = videoFrames.frames else { return nil }
        let current = frames.frame(shownAt: time)
        let target: Int? = switch step {
        case .previousFrame: current > 0 ? current - 1 : nil
        case .nextFrame: current < frames.frameCount - 1 ? current + 1 : nil
        case .previousKeyframe: frames.keyframe(before: current)
        case .nextKeyframe: frames.keyframe(after: current)
        }
        return target.map(frames.time(ofFrame:))
    }

    /// Shows `job`, or nothing. A finished job with written files can be edited.
    /// - Parameter subtitleLanguage: its subtitles' language code, for the
    ///   spell checker (see `SpellingLanguage`); nil when unknown.
    func show(_ job: Job?, subtitleLanguage: String? = nil) {
        hasSelection = job != nil
        hasFinalTimeline = job?.status.isFinished == true
        editor.setSpellingLanguage(subtitleLanguage)
        guard let job else {
            shownJobID = nil
            subtitleMode = nil
            mediaURL = nil
            editor.load([], isEditable: false)
            waveform.setSpeechSpans([])
            updateLoadedMedia()
            subtitlesPlaceholder = nil
            return
        }
        subtitleMode = JobQueueViewModel.subtitleMode(of: job)
        let isEditable = job.status == .completed && !job.outputURLs.isEmpty
        if shownJobID != job.id {
            // Switching Edit/Translate for the same movie keeps the player item.
            let position = playerURL == job.mediaURL ? editor.playbackPosition : nil
            shownJobID = job.id
            mediaURL = job.mediaURL
            editor.load(job.segments, originalLines: job.linesBeforeLanguageModel, isEditable: isEditable)
            if let position { editor.playbackTimeChanged(to: position, isPlaying: false) }
            updateLoadedMedia()
        } else {
            editor.follow(job.segments, originalLines: job.linesBeforeLanguageModel, isEditable: isEditable)
            updateVideoFrames()
            updateSpatialAnalysis()
        }
        waveform.setSpeechSpans(job.speechSpans)
        let isEmpty = editor.lines.isEmpty
        subtitlesPlaceholder = switch job.status {
        case .completed: isEmpty ? String(localized: "No speech was found in this file.") : nil
        case .failed, .cancelled: isEmpty ? String(localized: "No subtitles.") : nil
        default: isEmpty ? String(localized: "Subtitles appear here as they are made.") : nil
        }
    }

    func switchMode(to mode: JobQueueViewModel.SubtitleMode) {
        if let jobID = shownJobID, mode != subtitleMode {
            onSwitchMode(jobID, mode, editor.lines)
        }
    }

    func playbackTimeChanged(to seconds: Double, isPlaying: Bool = false) {
        guard playerURL != nil, seconds.isFinite, seconds <= AudioTime.maximumSubtitleTime.seconds else { return }
        editor.playbackTimeChanged(to: AudioTime(seconds: max(seconds, 0)), isPlaying: isPlaying)
    }
}
