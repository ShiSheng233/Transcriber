import Foundation
import Testing
import TranscriberCore

/// Select Lines, Find and Replace, the original text, and lines that come
/// back from the queue (a running job, retranslation, retranscription).
struct SubtitleEditorSelectionTests {
    private let undoManager = UndoManager()

    private static let mixed = [
        TestLines.line(0, 1_000, "hello", isDoubtful: true),
        TestLines.line(2_000, 2_100, " "),
        TestLines.line(3_000, 4_000, "Hello world", isDoubtful: false),
    ]

    @Test func criteriaCombineByAllOrAny() {
        let editor = TestLines.editor(Self.mixed)
        let hello = SubtitleEditorViewModel.LineCriterion.text("hello", .init())
        #expect(editor.lines(matching: [hello], requiresAll: true) == [0, 2])
        #expect(editor.lines(matching: [hello, .doubtful], requiresAll: true) == [0])
        #expect(editor.lines(matching: [.emptyText, .doubtful], requiresAll: false) == [0, 1])
        #expect(editor.lines(matching: [.durationBelow(AudioTime(milliseconds: 200))], requiresAll: true) == [1])
        #expect(editor.lines(matching: [], requiresAll: true).isEmpty)
    }

    @Test func aPatternThatCannotMatchIsLeftOutRatherThanMatchingNothing() {
        let editor = TestLines.editor(Self.mixed)
        let broken = SubtitleEditorViewModel.LineCriterion.text("(", .init(usesRegularExpression: true))
        #expect(editor.lines(matching: [broken, .doubtful], requiresAll: true) == [0])
    }

    @Test func matchesCombineWithTheSelection() {
        let editor = TestLines.editor()
        editor.select([0])
        editor.select([2], mode: .add)
        #expect(editor.selection == [0, 2])
        editor.select([0, 1], mode: .subtract)
        #expect(editor.selection == [2])
        editor.select([1], mode: .replace)
        #expect(editor.selection == [1])
    }

    @Test func findNextWrapsAroundFromTheActiveLine() {
        let editor = TestLines.editor()
        editor.select([2])
        #expect(editor.findNext("ONE", options: .init()))
        #expect(editor.selection == [0])
        #expect(!editor.findNext("ONE", options: .init(matchesCase: true)))
        #expect(editor.selection == [0])
    }

    @Test func replaceAllCountsChangedLinesInOneUndoStep() {
        let editor = TestLines.editor(undoManager: undoManager)
        var count = 0
        undoManager.step { count = editor.replaceAll("t(\\w)", with: "T$1", options: .init(usesRegularExpression: true)) }
        #expect(count == 2)
        #expect(editor.lines.map(\.text) == ["one", "Two", "Three"])
        undoManager.undo()
        #expect(editor.lines == TestLines.three)
        // Without regular expressions, "$1" is literal text.
        undoManager.step { editor.replaceAll("one", with: "$1", options: .init()) }
        #expect(editor.lines[0].text == "$1")
    }

    @Test func replaceAllKeepsConfidenceOnUntouchedLines() {
        let editor = TestLines.editor(Self.mixed, undoManager: undoManager)
        undoManager.step { editor.replaceAll("Hello", with: "Hi", options: .init(matchesCase: true)) }
        #expect(editor.lines(matching: [.doubtful], requiresAll: true) == [0])
        #expect(editor.lines[2].confidence == nil)
        undoManager.undo()
        #expect(editor.lines == Self.mixed)
    }

    @Test func originalsFollowTheLinesThroughAJoin() {
        let originals = [TestLines.line(0, 1_000, "いち"), TestLines.line(2_000, 3_000, "に"), TestLines.line(4_000, 5_000, "さん")]
        let editor = TestLines.editor(originals: originals)
        #expect(editor.showsSourceColumn)
        #expect(editor.rows.map(\.source) == ["いち", "に", "さん"])
        editor.select([0, 1])
        editor.merge()
        #expect(editor.activeSource == "いち\nに")
        #expect(editor.rows[0].source == "いち ⏎ に")
        editor.insertAfter()
        #expect(editor.rows[1].source.isEmpty)
    }

    @Test func theOriginalColumnNeedsOriginalsAndThePreference() {
        let editor = TestLines.editor()
        #expect(!editor.showsSourceColumn)
        #expect(editor.activeSource == nil)
        editor.load(TestLines.three, originalLines: TestLines.three, isEditable: true)
        editor.select([1])
        #expect(editor.rows[1].source == "two")
        editor.setPrefersSourceColumn(false)
        #expect(editor.hasSources)
        #expect(!editor.showsSourceColumn)
        #expect(editor.activeSource == nil)
        #expect(editor.rows.allSatisfy { $0.source.isEmpty })
        editor.setPrefersSourceColumn(true)
        #expect(editor.activeSource == "two")
        #expect(editor.rows[1].source == "two")
    }

    @Test func gridTracksPlaybackSelectionOriginalCorrectionsAndTimingPreviews() {
        var originals = [TestLines.line(0, 1_000, "A"), TestLines.line(0, 1_000, "B")]
        let editor = TestLines.editor(originals, originals: originals)
        editor.select([1])
        #expect(editor.activeSource == "B")
        #expect(editor.rows.map(\.overlapsActiveLine) == [true, false])
        editor.playbackTimeChanged(to: .zero, isPlaying: true)
        #expect(editor.rows.map(\.isPlaying) == [true, false])
        #expect(editor.rows.map(\.overlapsActiveLine) == [false, true])
        editor.setText("new")
        #expect(editor.rows[0].text == "new")
        #expect(editor.activeSource == "A")
        originals[0].text = "corrected"
        editor.follow(editor.lines, originalLines: originals, isEditable: true)
        #expect(editor.rows[0].source == "corrected")
        #expect(editor.activeSource == "corrected")
        editor.previewShift(by: AudioTime(seconds: 2))
        #expect(editor.activeSource == nil)
        #expect(editor.rows[0].source.isEmpty)
        editor.cancelTimingPreview()
        #expect(editor.activeSource == "corrected")
    }

    @Test func aRunningJobsLinesAreFollowedUntilTheEditorOwnsThem() {
        let editor = SubtitleEditorViewModel(userDefaults: TestLines.isolatedDefaults())
        editor.load(Array(TestLines.three.prefix(1)), isEditable: false)
        editor.follow(TestLines.three, isEditable: false)
        #expect(editor.lines == TestLines.three)
        editor.follow(TestLines.three, isEditable: true)
        editor.select([0])
        editor.setText("edited")
        // A stale snapshot from the queue does not undo the edit.
        editor.follow(TestLines.three, isEditable: true)
        #expect(editor.lines[0].text == "edited")
    }

    @Test func restartingTheShownJobDiscardsUndoAndPendingDrags() {
        let editor = TestLines.editor(undoManager: undoManager)
        editor.select([0])
        undoManager.step { editor.setText("saved edit") }
        editor.previewShift(by: AudioTime(seconds: 1))
        editor.follow([], isEditable: false)
        #expect(editor.displayedLines.isEmpty)
        #expect(editor.selection.isEmpty)
        #expect(!undoManager.canUndo)
        editor.commitTimingPreview(actionName: "Shift Times")
        #expect(editor.lines.isEmpty)
        editor.follow(Self.mixed, isEditable: true)
        #expect(editor.lines == Self.mixed)
        #expect(!undoManager.canUndo)
    }

    @Test func lateLanguageModelRepliesKeepManualEditsAndApplyOtherAnswers() {
        let editor = TestLines.editor(undoManager: undoManager)
        editor.select([0])
        undoManager.step { editor.setText("manual") }
        var answered = TestLines.three
        answered[0].text = "uno"
        answered[1].text = "dos"
        undoManager.step { editor.applyRetranslation(answered, sentLines: TestLines.three) }
        #expect(editor.lines.map(\.text) == ["manual", "dos", "three"])
        undoManager.undo()
        #expect(editor.lines.map(\.text) == ["manual", "two", "three"])
        undoManager.step { editor.applyProofreading(answered, sentLines: TestLines.three) }
        #expect(editor.lines.map(\.text) == ["manual", "dos", "three"])
    }

    @Test func retranslationLeavesLinesRetimedMeanwhileAlone() {
        let editor = TestLines.editor()
        let sent = TestLines.three
        editor.select([1])
        editor.setStart("2.5")
        var answered = sent
        answered[0].text = "uno"
        answered[1].text = "dos"
        editor.applyRetranslation(answered, sentLines: sent)
        #expect(editor.lines.map(\.text) == ["uno", "two", "three"])
    }

    @Test func retranscriptionIsRefusedOnceTheLinesChanged() {
        let editor = TestLines.editor()
        let sent = TestLines.three
        let newLines = [TestLines.line(0, 1_000, "one"), TestLines.line(1_500, 2_500, "new"), TestLines.line(4_000, 5_000, "three")]
        editor.select([2])
        editor.setText("changed")
        #expect(!editor.applyRetranscription(newLines, sentLines: sent, newLineIndices: [1]))
        editor.setText("three")
        #expect(editor.applyRetranscription(newLines, sentLines: sent, newLineIndices: [1]))
        #expect(editor.lines == newLines)
        #expect(editor.selection == [1])
    }

    @Test(arguments: [false, true])
    func retranscriptionUndoAndRedoRestoreBothTracks(sourceOnly: Bool) {
        let lines = [TestLines.line(0, 1_000, "old")]
        let originals = [TestLines.line(0, 1_000, "原文")]
        let editor = TestLines.editor(lines, originals: originals, undoManager: undoManager)
        editor.select([0])
        let newLines = sourceOnly ? lines : [TestLines.line(0, 500, "first"), TestLines.line(500, 1_000, "second")]
        let newOriginals = sourceOnly
            ? [TestLines.line(0, 1_000, "訂正")]
            : [TestLines.line(0, 500, "前半"), TestLines.line(500, 1_000, "後半")]
        var reported: [([TimedText], [TimedText]?)] = []
        editor.onChange = { reported.append(($0, $1)) }
        undoManager.step {
            #expect(editor.applyRetranscription(newLines, sentLines: lines, newLineIndices: Array(newLines.indices), originals: newOriginals))
        }
        #expect(editor.originalLines == newOriginals)
        #expect(editor.rows.map(\.source) == newOriginals.map(\.text))
        undoManager.undo()
        #expect(editor.lines == lines)
        #expect(editor.selection == [0])
        #expect(editor.originalLines == originals)
        #expect(editor.activeSource == "原文")
        undoManager.redo()
        #expect(editor.lines == newLines)
        #expect(editor.originalLines == newOriginals)
        #expect(editor.selection == Array(newLines.indices))
        #expect(reported.map { $0.0 } == [newLines, lines, newLines])
        #expect(reported.compactMap { $0.1 } == [newOriginals, originals, newOriginals])
    }

    @Test func undoKeepsProofreadingOfTheSecondSimultaneousSpeakerAfterAnEarlierSplit() {
        let first = TestLines.line(0, 1_000, "first")
        let speaker = TestLines.line(2_000, 3_000, "same")
        let original = [first, speaker, speaker]
        let editor = TestLines.editor(original, originals: original, undoManager: undoManager)
        let split = [TestLines.line(0, 500, "part 1"), TestLines.line(500, 1_000, "part 2"), speaker, speaker]
        undoManager.step {
            editor.applyRetranscription(split, sentLines: original, newLineIndices: [0, 1], originals: split)
        }
        var corrected = split
        corrected[3].text = "corrected second"
        editor.follow(split, originalLines: corrected, isEditable: true)
        undoManager.undo()
        #expect(editor.lines == original)
        #expect(editor.originalLines.map(\.text) == ["first", "same", "corrected second"])
        var correctedAgain = editor.originalLines
        correctedAgain[1].text = "corrected first"
        editor.follow(original, originalLines: correctedAgain, isEditable: true)
        undoManager.redo()
        #expect(editor.lines == split)
        #expect(editor.originalLines.map(\.text) == ["part 1", "part 2", "corrected first", "corrected second"])
    }

    @Test func aCorrectionToTheReplacedSourceCannotBeRolledBackByAStaleUndo() {
        let editor = TestLines.editor(originals: TestLines.three, undoManager: undoManager)
        var updated = TestLines.three
        updated[0].text = "replacement"
        undoManager.step {
            editor.applyRetranscription(updated, sentLines: TestLines.three, newLineIndices: [0], originals: updated)
        }
        var corrected = updated
        corrected[0].text = "external correction"
        editor.follow(updated, originalLines: corrected, isEditable: true)
        undoManager.undo()
        #expect(editor.lines == updated)
        #expect(editor.originalLines == corrected)
        #expect(!undoManager.canRedo)
    }
}
