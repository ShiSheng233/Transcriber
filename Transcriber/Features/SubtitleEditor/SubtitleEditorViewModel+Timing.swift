import Foundation
import TranscriberCore

/// Timing commands: the Shift Times and Timing Post-Processor sheets,
/// aligning to video frames, the waveform's handles, and the playback
/// ranges of the Playback menu.
extension SubtitleEditorViewModel {
    /// Which lines Shift Times moves (Aegisub's "Affect").
    enum ShiftScope: CaseIterable {
        case selectedLines
        case allLines
        case selectedLineOnward
    }

    /// What a Playback command plays.
    enum PlaybackRange {
        case activeLine
        case selection
        case beforeStart
        case afterStart
        case beforeEnd
        case afterEnd
    }

    /// How far the before/after playback commands reach (Aegisub's 500 ms).
    static let playbackContext = AudioTime(milliseconds: 500)

    func lineIndices(for scope: ShiftScope) -> [Int] {
        switch scope {
        case .selectedLines: selection
        case .allLines: Array(lines.indices)
        case .selectedLineOnward: activeIndex.map { Array($0..<lines.count) } ?? []
        }
    }

    func shift(by offset: AudioTime, changing edges: SubtitleEditing.TimeEdges, scope: ShiftScope) {
        let indices = lineIndices(for: scope)
        guard isEditable, offset != .zero, !indices.isEmpty else { return }
        let moved = SubtitleEditing.shiftedTimes(indices, by: offset, changing: edges, in: lines)
        let outcome = SubtitleEditing.sortedByStart(moved, keeping: scope == .allLines ? selection : indices)
        apply(outcome, actionName: String(localized: "Shift Times"))
    }

    /// How many lines the post-processor would change, for the sheet's summary.
    /// - Parameter video: the frames to snap to keyframes of; `nil` skips that step.
    func postProcessingChangeCount(_ settings: TimingPostProcessing.Settings, allLines: Bool, sound: [SpeechSpan], video: VideoFrames? = nil) -> Int {
        let outcome = TimingPostProcessing.processed(allLines ? [] : selection, in: lines, settings: settings, speech: sound, video: video)
        return zip(outcome.lines, lines).filter { $0 != $1 }.count
    }

    func postProcessTiming(_ settings: TimingPostProcessing.Settings, allLines: Bool, sound: [SpeechSpan], video: VideoFrames? = nil) {
        guard isEditable, allLines || !selection.isEmpty else { return }
        let outcome = TimingPostProcessing.processed(allLines ? [] : selection, in: lines, settings: settings, speech: sound, video: video)
        guard outcome.lines != lines else { return }
        replace(lines: outcome.lines, selection: selection, actionName: String(localized: "Adjust Timing"))
    }

    var canAlignToFrames: Bool {
        isEditable && !lines.isEmpty
    }

    /// Moves the selected lines' times (all lines' when none is selected)
    /// onto the video's frame boundaries, as one undo step.
    func alignTimesToFrames(_ frames: VideoFrames) {
        guard canAlignToFrames else { return }
        let outcome = SubtitleEditing.alignedToFrames(selection, in: lines, frames: frames)
        guard outcome.lines != lines else { return }
        replace(lines: outcome.lines, selection: selection, actionName: String(localized: "Align Times to Video Frames"))
    }

    var canSplitAtPlayback: Bool {
        guard canEditSelection, let index = activeIndex else { return false }
        let line = lines[index]
        return line.start < playbackTime && playbackTime < line.end
    }

    /// Splits the active line at the playhead; the text splits at the edit
    /// box's cursor when it has one, else in proportion to the time.
    func splitAtPlayback(atCharacter offset: Int?) {
        guard canSplitAtPlayback, let index = activeIndex else { return }
        apply(SubtitleEditing.split(index, at: playbackTime, atCharacter: offset, in: lines), actionName: String(localized: "Split Line"))
    }

    // MARK: Waveform handles

    var hasTimingPreview: Bool { timingPreview != nil }

    func previewStart(of index: Int, to time: AudioTime, movesNeighbours: Bool) {
        guard displayedLines.indices.contains(index) else { return }
        let line = displayedLines[index]
        let start = max(time, .zero)
        let end = start < line.end ? line.end : start + max(line.end - line.start, AudioTime(milliseconds: 1))
        previewTimes(of: index, start: start, end: end, movesNeighbours: movesNeighbours, preservesUnchangedNeighbours: true)
    }

    func previewEnd(of index: Int, to time: AudioTime, movesNeighbours: Bool) {
        guard displayedLines.indices.contains(index) else { return }
        let start = displayedLines[index].start
        let end = time > start ? time : start + AudioTime(milliseconds: 1)
        previewTimes(of: index, start: start, end: end, movesNeighbours: movesNeighbours, preservesUnchangedNeighbours: true)
    }

    /// Shows new times for one line while its handle is dragged; with
    /// `movesNeighbours`, the touching end of the neighbouring line follows.
    func previewTimes(of index: Int, start: AudioTime, end: AudioTime, movesNeighbours: Bool, preservesUnchangedNeighbours: Bool = false) {
        guard isEditable, lines.indices.contains(index) else { return }
        var preview = preservesUnchangedNeighbours ? displayedLines : lines
        let old = lines[index]
        let newStart = min(start, end)
        let newEnd = max(start, end)
        if index > 0, lines[index - 1].end == old.start,
           !preservesUnchangedNeighbours || newStart != preview[index].start {
            preview[index - 1].end = movesNeighbours && newStart != old.start ? max(newStart, lines[index - 1].start) : old.start
        }
        if index + 1 < lines.count, lines[index + 1].start == old.end,
           !preservesUnchangedNeighbours || newEnd != preview[index].end {
            preview[index + 1].start = movesNeighbours && newEnd != old.end ? min(newEnd, lines[index + 1].end) : old.end
        }
        preview[index].start = newStart
        preview[index].end = newEnd
        setTimingPreview(preview, selection: selection)
    }

    /// Shows the selected lines moved while the active line is dragged.
    func previewShift(by offset: AudioTime) {
        guard isEditable, !selection.isEmpty else { return }
        let moved = SubtitleEditing.shiftedTimes(selection, by: offset, changing: .both, in: lines)
        setTimingPreview(moved, selection: selection, sortsByStart: true)
    }

    /// Applies the dragged times as one undo step.
    func commitTimingPreview(actionName: String) {
        guard isEditable, let preview = timingPreview else { return }
        if sortsTimingPreview, preview != lines {
            apply(SubtitleEditing.sortedByStart(preview, keeping: timingPreviewSelection), actionName: actionName)
        } else {
            replace(lines: preview, selection: timingPreviewSelection, actionName: actionName)
        }
    }

    func cancelTimingPreview() {
        if timingPreview != nil {
            setTimingPreview(nil, selection: [])
        }
    }

    @discardableResult
    func commitTimingPreviewAndAdvance(actionName: String = String(localized: "Change Times")) -> Bool {
        if hasTimingPreview { commitTimingPreview(actionName: actionName) }
        return selectNextLine()
    }

    func discardTimingPreview() {
        cancelTimingPreview()
    }

    // MARK: Playback ranges

    /// Start and end of what to play; `nil` when there is nothing to play.
    func playbackRange(_ range: PlaybackRange) -> (start: AudioTime, end: AudioTime)? {
        guard let line = activeLine else { return nil }
        let context = Self.playbackContext
        func clampedStart(_ time: AudioTime) -> AudioTime { max(time, .zero) }
        let interval: (start: AudioTime, end: AudioTime) = switch range {
        case .activeLine:
            (line.start, line.end)
        case .selection:
            (selection.map { displayedLines[$0].start }.min() ?? line.start, selection.map { displayedLines[$0].end }.max() ?? line.end)
        case .beforeStart:
            (clampedStart(line.start - context), line.start)
        case .afterStart:
            (line.start, min(line.start + context, line.end))
        case .beforeEnd:
            (clampedStart(max(line.end - context, line.start)), line.end)
        case .afterEnd:
            (line.end, line.end + context)
        }
        return interval.start < interval.end ? interval : nil
    }

    /// Selects the next line (for Play Next Line), or the first when none is
    /// selected; false at the last line.
    @discardableResult
    func selectNextLine() -> Bool {
        if activeIndex == nil, !lines.isEmpty {
            select([0])
            return true
        }
        guard let index = activeIndex, index + 1 < lines.count else { return false }
        select([index + 1])
        return true
    }

    @discardableResult
    func selectPreviousLine() -> Bool {
        guard let index = activeIndex, index > 0 else { return false }
        select([index - 1])
        return true
    }
}
