import Foundation
import Observation
import TranscriberCore

/// An Aegisub-style editor over one job's subtitles: a grid of lines, the
/// selected line's times and text, and commands that each make one undo step.
///
/// While a job runs, the lines follow it (translations appear batch by
/// batch) and nothing can be edited. Once it is done the editor holds the
/// lines; every change is reported through `onChange` so the queue keeps it.
@Observable
final class SubtitleEditorViewModel {
    struct Row: Equatable {
        let number: Int
        let start: String
        let end: String
        let duration: String
        let charactersPerSecond: String
        /// 0 up to the QA threshold, rising to 1: how red the CPS cell is (Aegisub).
        let readingSpeedWarning: Double
        let text: String
        /// The line before the language model changed it; empty if unknown.
        let source: String
        var isPlaying: Bool
        /// The speech model's own checks failed for this line.
        let isDoubtful: Bool
        /// The model's numbers, for the row's tooltip; empty without them.
        let confidenceSummary: String
        /// Overlaps the active line in time (Aegisub shows it in red).
        var overlapsActiveLine: Bool
    }

    /// Aegisub's warning (15 CPS) and error (30 CPS) thresholds are 15 CPS apart.
    private static let readingSpeedWarningRange = 15.0
    /// Typing into one line within this long is one undo step (Aegisub).
    private static let typingUndoWindow: TimeInterval = 30

    private(set) var lines: [TimedText] = [] {
        didSet { clearSearchMatch() }
    }
    /// The lines before the language model ran, for the Source column.
    private(set) var originalLines: [TimedText] = []
    /// Times being dragged on the waveform, shown before they are applied.
    private(set) var timingPreview: [TimedText]?
    /// Keep row identities fixed while dragging. Sort a shift only on release.
    @ObservationIgnored private(set) var sortsTimingPreview = false
    @ObservationIgnored private(set) var timingPreviewSelection: [Int] = []
    /// Sorted line indices.
    private(set) var selection: [Int] = [] {
        didSet {
            if selection != oldValue { clearSearchMatch() }
        }
    }
    private(set) var isEditable = false
    /// The line under the playhead.
    private(set) var playingIndex: Int?
    private(set) var playbackPosition: AudioTime?
    var playbackTime: AudioTime { playbackPosition ?? .zero }

    /// The cursor is in the edit box: playback must not change the line.
    @ObservationIgnored var isEditingInEditBox = false

    /// The window's undo manager; set by the view.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// Ordinary edits leave the queue's originals alone. A retranscription and
    /// its undo/redo replace the two tracks together, even for a source-only edit.
    @ObservationIgnored var onChange: ([TimedText], [TimedText]?) -> Void = { _, _ in }

    @ObservationIgnored private var lastTyping: (index: Int, date: Date)?
    @ObservationIgnored private(set) var editingSession = UUID()
    @ObservationIgnored var consistencyGlossaryTerms: [String] = []

    /// Finds misspelled words; nil turns spell checking off.
    @ObservationIgnored let spellChecker: (any SpellChecking)?
    /// The subtitles' language code for the spell checker; nil when unknown.
    private(set) var spellingLanguage: String?
    /// The user's choice: the edit box marks misspelled words as they are typed.
    private(set) var checksSpellingWhileTyping = true

    @ObservationIgnored private let userDefaults: UserDefaults
    private(set) var qaThresholds: SubtitleQA.Thresholds

    init(spellChecker: (any SpellChecking)? = nil, userDefaults: UserDefaults = .standard) {
        self.spellChecker = spellChecker
        self.userDefaults = userDefaults
        qaThresholds = Self.loadQAThresholds(from: userDefaults)
    }

    func updateQAThresholds(_ thresholds: SubtitleQA.Thresholds) {
        guard thresholds.isValid, let data = try? JSONEncoder().encode(thresholds) else { return }
        qaThresholds = thresholds
        userDefaults.set(data, forKey: Self.qaThresholdsKey)
    }

    /// The lines as shown: with a drag in progress applied.
    var displayedLines: [TimedText] {
        timingPreview ?? lines
    }

    /// The table and edit box share one mapping, including simultaneous
    /// speakers. Playback and selection only change the two row highlights.
    private struct Grid {
        let lines: [TimedText]
        let originals: [TimedText]
        let sources: [String?]?
        let warningThreshold: Double
        let activeIndex: Int?
        let playingIndex: Int?
        let rows: [Row]
    }
    @ObservationIgnored private var cachedGrid: Grid?

    var hasSources: Bool {
        !originalLines.isEmpty
    }

    /// The user's choice; the column only shows when there are sources.
    private(set) var prefersSourceColumn = true

    var showsSourceColumn: Bool {
        prefersSourceColumn && hasSources
    }

    func setPrefersSourceColumn(_ prefers: Bool) {
        prefersSourceColumn = prefers
    }

    func setChecksSpellingWhileTyping(_ checks: Bool) {
        checksSpellingWhileTyping = checks
    }

    /// The shown job's language; see `SpellingLanguage`.
    func setSpellingLanguage(_ language: String?) {
        if language != spellingLanguage {
            spellingLanguage = language
        }
    }

    var activeSource: String? {
        guard showsSourceColumn, let index = activeIndex else { return nil }
        return grid.sources?[index]
    }

    var rows: [Row] { grid.rows }

    private var grid: Grid {
        let lines = displayedLines
        let originals = showsSourceColumn ? originalLines : []
        let warningThreshold = qaThresholds.maxCharactersPerSecond
        let active = activeIndex
        let playing = playingIndex
        let previous = cachedGrid
        if let previous, previous.activeIndex == active, previous.playingIndex == playing,
           previous.warningThreshold == warningThreshold, previous.lines == lines, previous.originals == originals {
            return previous
        }
        let sources: [String?]?
        if originals.isEmpty {
            sources = nil
        } else if let previous, previous.originals == originals,
                  previous.lines.elementsEqual(lines, by: { $0.start == $1.start && $0.end == $1.end }) {
            sources = previous.sources
        } else {
            sources = SubtitleSources.originals(of: lines, in: originals)
        }
        let overlaps = active.map { SubtitleEditing.overlapping($0, in: lines) } ?? []
        let rows: [Row] = lines.enumerated().map { index, line in
            let source = sources?[index]
            if let previous, previous.warningThreshold == warningThreshold,
               previous.lines.indices.contains(index), previous.lines[index] == line,
               previous.sources?[index] == source {
                var row = previous.rows[index]
                row.isPlaying = index == playing
                row.overlapsActiveLine = overlaps.contains(index)
                return row
            }
            let speed = SubtitleEditing.charactersPerSecond(line)
            let warning = speed.map { speed in
                speed <= warningThreshold ? 0
                    : min((speed - warningThreshold + 1) / (Self.readingSpeedWarningRange + 1), 1)
            } ?? 0
            return Row(
                number: index + 1,
                start: SubtitleTimeFormat.string(line.start),
                end: SubtitleTimeFormat.string(line.end),
                duration: SubtitleTimeFormat.string(line.end - line.start),
                charactersPerSecond: speed.map { String(Int($0.rounded())) } ?? "",
                readingSpeedWarning: warning,
                // The grid shows breaks as Aegisub does; the edit box has the real text.
                text: line.text.replacingOccurrences(of: "\n", with: " ⏎ "),
                source: source?.replacingOccurrences(of: "\n", with: " ⏎ ") ?? "",
                isPlaying: index == playing,
                isDoubtful: line.confidence?.isDoubtful ?? false,
                confidenceSummary: line.confidence.map(Self.summary(of:)) ?? "",
                overlapsActiveLine: overlaps.contains(index)
            )
        }
        let grid = Grid(lines: lines, originals: originals, sources: sources, warningThreshold: warningThreshold,
                        activeIndex: active, playingIndex: playing, rows: rows)
        cachedGrid = grid
        return grid
    }

    private static func summary(of confidence: RecognitionConfidence) -> String {
        let numbers = String(
            format: "avg log prob %.2f, no speech %.2f, compression %.2f",
            confidence.averageLogProbability, confidence.noSpeechProbability, confidence.compressionRatio
        )
        return confidence.isDoubtful ? String(localized: "Doubtful: the model's checks failed (\(numbers))") : numbers
    }

    /// "12/40": the active line's longest line against the QA limit.
    var characterCount: (count: Int, limit: Int)? {
        activeLine.map { (SubtitleEditing.longestLineLength($0.text), qaThresholds.maxCharactersPerLine) }
    }

    /// The line the edit box shows: the first selected one.
    var activeIndex: Int? {
        selection.first
    }

    var activeLine: TimedText? {
        activeIndex.map { displayedLines[$0] }
    }

    var canEditSelection: Bool {
        isEditable && !selection.isEmpty
    }

    var canMerge: Bool {
        isEditable && selection.count >= 2
    }

    // MARK: Loading and playback

    /// A different job: its lines, no selection, no undo history.
    func load(_ newLines: [TimedText], originalLines newOriginals: [TimedText] = [], isEditable: Bool) {
        resetEditingSession()
        resetPlayback()
        lines = newLines
        originalLines = newOriginals
        self.isEditable = isEditable
    }

    private func resetEditingSession() {
        cachedGrid = nil
        undoManager?.removeAllActions(withTarget: self)
        lastTyping = nil
        editingSession = UUID()
        consistencyGlossaryTerms = []
        isEditingInEditBox = false
        selection = []
        cancelTimingPreview()
    }

    func resetPlayback() {
        playbackPosition = nil
        playingIndex = nil
    }

    /// The same job changed in the queue. A running job's lines follow it;
    /// once editable, the editor's own lines win (a snapshot may be stale).
    func follow(_ newLines: [TimedText], originalLines newOriginals: [TimedText] = [], isEditable editable: Bool) {
        // Transcribe Again reuses the job ID. The old edit history must
        // never be applied to a running job or to its new transcript.
        if isEditable && !editable {
            resetEditingSession()
        }
        if newOriginals != originalLines {
            originalLines = newOriginals
        }
        if (!isEditable || !editable), newLines != lines {
            lines = newLines
            selection = selection.filter(newLines.indices.contains)
            refreshPlayingIndex()
        }
        isEditable = editable
    }

    /// While playing, the grid follows: the line being spoken becomes the
    /// selected one (unless the user is typing in the edit box).
    func playbackTimeChanged(to time: AudioTime, isPlaying: Bool) {
        playbackPosition = time
        let previous = playingIndex
        refreshPlayingIndex()
        if isPlaying, let index = playingIndex, index != previous, !isEditingInEditBox, timingPreview == nil, selection != [index] {
            select([index])
        }
    }

    /// A paused player sends no more time updates when rows move or disappear.
    private func refreshPlayingIndex() {
        let index = playbackPosition.flatMap { time in
            lines.firstIndex { time >= $0.start && time < $0.end }
        }
        if index != playingIndex {
            playingIndex = index
        }
    }

    // MARK: Intents

    func select(_ indices: [Int]) {
        let valid = Set(indices.filter(lines.indices.contains)).sorted()
        if valid != selection {
            cancelTimingPreview()
            selection = valid
            lastTyping = nil
        }
    }

    /// The edit box's text for the active line, as it is typed. Typing in
    /// one line is one undo step until 30 s pass or another line is edited.
    func setText(_ text: String) {
        guard isEditable, let index = activeIndex, lines[index].text != text else {
            return
        }
        cancelTimingPreview()
        let outcome = SubtitleEditing.setText(index, to: text, in: lines)
        if let lastTyping, lastTyping.index == index, Date().timeIntervalSince(lastTyping.date) < Self.typingUndoWindow {
            lines = outcome.lines  // part of the current undo step
            onChange(lines, nil)
        } else {
            apply(outcome, actionName: String(localized: "Edit Text"), keepsSelection: true)
            lastTyping = (index, Date())
        }
    }

    /// Aegisub's Enter: go to the next line, or make one after the last.
    func advance() {
        guard let index = activeIndex else { return }
        lastTyping = nil
        if index + 1 < lines.count {
            select([index + 1])
        } else if isEditable {
            insertAfter()
        }
    }

    func makeContinuous(changing edge: SubtitleEditing.ContinuousEdge) {
        guard canEditSelection else { return }
        apply(SubtitleEditing.makeContinuous(selection, changing: edge, in: lines), actionName: String(localized: "Make Times Continuous"))
    }

    /// Aegisub "Shift to current frame": moves the selection so the active
    /// line starts at the playhead.
    func shiftToPlayback() {
        guard canEditSelection, let index = activeIndex else { return }
        let offset = playbackTime - lines[index].start
        guard offset != .zero else { return }
        shift(by: offset, changing: .both, scope: .selectedLines)
    }

    // MARK: Find and replace

    struct SearchOptions: Equatable {
        var matchesCase = false
        var usesRegularExpression = false
    }

    struct SearchMatch: Equatable {
        let lineIndex: Int
        let range: NSRange
    }

    enum ReplaceScope {
        case allCues
        case selectedCues
    }

    private var searchCursor: (query: String, options: SearchOptions, match: SearchMatch)?

    func activeMatch(for query: String, options: SearchOptions) -> SearchMatch? {
        guard let searchCursor, searchCursor.query == query, searchCursor.options == options else { return nil }
        return searchCursor.match
    }

    func clearSearchMatch() {
        if searchCursor != nil { searchCursor = nil }
    }

    func searchMatches(_ query: String, options: SearchOptions) -> [SearchMatch]? {
        Self.pattern(for: query, options: options).map { Self.searchMatches(in: lines, using: $0) }
    }

    @discardableResult
    func findNext(_ query: String, options: SearchOptions) -> Bool {
        guard let matches = searchMatches(query, options: options), let first = matches.first else { return false }
        let next: SearchMatch
        if let current = activeMatch(for: query, options: options), let index = matches.firstIndex(of: current) {
            next = matches[(index + 1) % matches.count]
        } else {
            next = matches.first { $0.lineIndex > (activeIndex ?? -1) } ?? first
        }
        activate(next, query: query, options: options)
        return true
    }

    @discardableResult
    func replaceMatch(_ query: String, with replacement: String, options: SearchOptions) -> Bool {
        guard isEditable, let current = activeMatch(for: query, options: options),
              let pattern = Self.pattern(for: query, options: options) else { return false }
        let original = lines[current.lineIndex].text
        guard let result = pattern.matches(in: original, range: NSRange(original.startIndex..., in: original))
            .first(where: { $0.range == current.range }) else { return false }
        let insertion = options.usesRegularExpression
            ? pattern.replacementString(for: result, in: original, offset: 0, template: replacement)
            : replacement
        let text = (original as NSString).replacingCharacters(in: current.range, with: insertion)
        guard text != original else { return findNext(query, options: options) }

        var newLines = lines
        newLines[current.lineIndex].text = text
        newLines[current.lineIndex].confidence = nil
        let matches = Self.searchMatches(in: newLines, using: pattern)
        let insertionEnd = current.range.location + insertion.utf16.count
        let next = matches.first {
            $0.lineIndex > current.lineIndex || ($0.lineIndex == current.lineIndex && (
                $0.range.location > insertionEnd || ($0.range.location == insertionEnd && current.range.length > 0)
            ))
        } ?? matches.first {
            $0.lineIndex < current.lineIndex || ($0.lineIndex == current.lineIndex
                && $0.range.location < current.range.location && NSMaxRange($0.range) <= current.range.location)
        }
        replace(lines: newLines, selection: next.map { [$0.lineIndex] } ?? selection, actionName: String(localized: "Replace"))
        if let next { activate(next, query: query, options: options) }
        return true
    }

    /// Replaces every match in the requested cues; returns how many cues changed.
    @discardableResult
    func replaceAll(_ query: String, with replacement: String, options: SearchOptions, scope: ReplaceScope = .allCues) -> Int {
        guard isEditable, let pattern = Self.pattern(for: query, options: options) else {
            return 0
        }
        let template = options.usesRegularExpression ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        var changed = 0
        var newLines = lines
        let indices = scope == .selectedCues ? selection : Array(lines.indices)
        for index in indices {
            let original = lines[index].text
            let text = pattern.stringByReplacingMatches(in: original, range: NSRange(original.startIndex..., in: original), withTemplate: template)
            guard text != original else { continue }
            newLines[index].text = text
            newLines[index].confidence = nil
            changed += 1
        }
        if changed > 0 {
            replace(lines: newLines, selection: selection, actionName: String(localized: "Replace All"))
        }
        return changed
    }

    private func activate(_ match: SearchMatch, query: String, options: SearchOptions) {
        select([match.lineIndex])
        searchCursor = (query, options, match)
    }

    private static func searchMatches(in lines: [TimedText], using pattern: NSRegularExpression) -> [SearchMatch] {
        lines.enumerated().flatMap { index, line in
            pattern.matches(in: line.text, range: NSRange(line.text.startIndex..., in: line.text)).map {
                SearchMatch(lineIndex: index, range: $0.range)
            }
        }
    }

    static func pattern(for query: String, options: SearchOptions) -> NSRegularExpression? {
        guard !query.isEmpty else {
            return nil
        }
        let source = options.usesRegularExpression ? query : NSRegularExpression.escapedPattern(for: query)
        return try? NSRegularExpression(pattern: source, options: options.matchesCase ? [] : [.caseInsensitive])
    }

    /// Returns false for text that is not a time.
    @discardableResult
    func setStart(_ text: String) -> Bool {
        guard let time = SubtitleTimeFormat.time(from: text) else {
            return false
        }
        setTimes(start: time)
        return true
    }

    @discardableResult
    func setEnd(_ text: String) -> Bool {
        guard let time = SubtitleTimeFormat.time(from: text) else {
            return false
        }
        setTimes(end: time)
        return true
    }

    func setStartToPlayback() {
        setTimes(start: playbackTime)
    }

    func setEndToPlayback() {
        setTimes(end: playbackTime)
    }

    func insertBefore() {
        guard isEditable else { return }
        apply(SubtitleEditing.insert(before: activeIndex ?? 0, in: lines), actionName: String(localized: "Insert Line"))
    }

    func insertAfter() {
        guard isEditable else { return }
        apply(SubtitleEditing.insert(after: selection.last ?? lines.count - 1, in: lines), actionName: String(localized: "Insert Line"))
    }

    func duplicate() {
        guard canEditSelection else { return }
        apply(SubtitleEditing.duplicate(selection, in: lines), actionName: String(localized: "Duplicate Lines"))
    }

    func delete() {
        guard canEditSelection else { return }
        apply(SubtitleEditing.delete(selection, in: lines), actionName: String(localized: "Delete Lines"))
    }

    func merge() {
        guard canMerge else { return }
        apply(SubtitleEditing.merge(selection, in: lines), actionName: String(localized: "Join Lines"))
    }

    /// Splits the active line where the edit box's cursor is.
    func split(atCharacter offset: Int) {
        guard isEditable, let index = activeIndex else { return }
        apply(SubtitleEditing.split(index, atCharacter: offset, in: lines), actionName: String(localized: "Split Line"))
    }

    /// The selected lines, or all of them when none is selected.
    func shift(byMilliseconds offset: Int) {
        guard isEditable, offset != 0 else { return }
        apply(SubtitleEditing.shift(selection, by: offset, in: lines), actionName: String(localized: "Shift Times"), keepsSelection: selection.isEmpty)
    }

    /// New text for lines that were sent to the language model, as one undo
    /// step. Leave alone any line edited, retimed or deleted meanwhile.
    /// - Parameters:
    ///   - sentLines: the lines as they were when the request was made.
    ///   - newLines: the same lines with the answered ones replaced.
    func applyRetranslation(_ newLines: [TimedText], sentLines: [TimedText]) {
        applyAnswers(newLines, sentLines: sentLines, actionName: String(localized: "Retranslate"))
    }

    /// Corrected text for proofread lines, as one undo step; the same rules
    /// as `applyRetranslation`.
    func applyProofreading(_ newLines: [TimedText], sentLines: [TimedText]) {
        applyAnswers(newLines, sentLines: sentLines, actionName: String(localized: "Proofread"))
    }

    private func applyAnswers(_ newLines: [TimedText], sentLines: [TimedText], actionName: String) {
        guard isEditable, newLines.count == sentLines.count else { return }
        var updated = lines
        for index in newLines.indices where newLines[index] != sentLines[index] && updated.indices.contains(index) {
            if updated[index] == sentLines[index] {
                updated[index].text = newLines[index].text
            }
        }
        guard updated != lines else { return }
        replace(lines: updated, selection: selection, actionName: actionName)
    }

    /// The lines with a stretch transcribed again, as one undo step; the
    /// new lines are selected. Nothing happens if the lines changed since
    /// the request (returns false).
    @discardableResult
    func applyRetranscription(
        _ newLines: [TimedText], sentLines: [TimedText], newLineIndices: [Int], originals: [TimedText]? = nil
    ) -> Bool {
        guard isEditable, lines == sentLines else { return false }
        replace(lines: newLines, selection: newLineIndices, actionName: String(localized: "Retranscribe"), originals: originals)
        return true
    }

    // MARK: Private

    private func setTimes(start: AudioTime? = nil, end: AudioTime? = nil) {
        guard isEditable, let index = activeIndex else { return }
        let outcome = SubtitleEditing.setTimes(index, start: start, end: end, in: lines)
        guard outcome.lines != lines else { return }
        apply(outcome, actionName: String(localized: "Change Times"), keepsSelection: true)
    }

    func setTimingPreview(_ preview: [TimedText]?, selection newSelection: [Int], sortsByStart: Bool = false) {
        timingPreview = preview
        timingPreviewSelection = newSelection
        sortsTimingPreview = sortsByStart
    }

    /// For the editing extensions in other files.
    func apply(_ outcome: SubtitleEditing.Outcome, actionName: String, keepsSelection: Bool = false) {
        replace(lines: outcome.lines, selection: keepsSelection ? selection : outcome.selection, actionName: actionName)
    }

    /// Proofreading can update the source track outside the undo stack. Carry
    /// those corrections across a split/join by matching unchanged source cues,
    /// including their text. Identical cues are paired in file order.
    private func restoredOriginals(_ previous: [TimedText], replacing expected: [TimedText]) -> [TimedText]? {
        guard originalLines != expected else { return previous }
        guard originalLines.count == expected.count else { return nil }
        let before = Dictionary(grouping: previous.indices) { previous[$0] }
        let after = Dictionary(grouping: expected.indices) { expected[$0] }
        var restored = previous
        for (cue, indices) in after where indices.contains(where: { originalLines[$0] != cue }) {
            guard let destinations = before[cue], destinations.count == indices.count else { return nil }
            for (index, destination) in zip(indices, destinations) {
                let corrected = originalLines[index]
                guard corrected.start == cue.start, corrected.end == cue.end else { return nil }
                restored[destination] = corrected
            }
        }
        return restored
    }

    /// One undo step; undoing registers the redo the same way.
    func replace(lines newLines: [TimedText], selection newSelection: [Int], actionName: String, originals: [TimedText]? = nil) {
        lastTyping = nil
        cancelTimingPreview()
        let changedOriginals = originals.flatMap { $0 == originalLines ? nil : $0 }
        guard newLines != lines || changedOriginals != nil else {
            select(newSelection)
            return
        }
        let previousLines = lines
        let previousOriginals = changedOriginals == nil ? nil : originalLines
        let previousSelection = selection
        undoManager?.registerUndo(withTarget: self) { editor in
            var originals: [TimedText]?
            if let previousOriginals, let changedOriginals {
                guard let restored = editor.restoredOriginals(previousOriginals, replacing: changedOriginals) else {
                    // A correction to the replaced cue itself has no safe
                    // destination. Older whole-track snapshots are stale too.
                    editor.undoManager?.removeAllActions(withTarget: editor)
                    return
                }
                originals = restored
            }
            editor.replace(lines: previousLines, selection: previousSelection, actionName: actionName, originals: originals)
        }
        undoManager?.setActionName(actionName)
        if let changedOriginals { originalLines = changedOriginals }
        lines = newLines
        selection = newSelection.filter(newLines.indices.contains)
        refreshPlayingIndex()
        onChange(newLines, changedOriginals)
    }
}
