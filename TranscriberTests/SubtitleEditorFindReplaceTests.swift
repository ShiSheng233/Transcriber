import Foundation
import Testing
import TranscriberCore

struct SubtitleEditorFindReplaceTests {
    private let options = SubtitleEditorViewModel.SearchOptions()
    private let regex = SubtitleEditorViewModel.SearchOptions(usesRegularExpression: true)
    private let undoManager = UndoManager()

    @Test func findNextVisitsOccurrencesWithinCuesAndWraps() {
        let editor = TestLines.editor([
            TestLines.line(0, 1_000, "🎵 go GO"),
            TestLines.line(1_000, 2_000, "skip"),
            TestLines.line(2_000, 3_000, "go"),
        ])
        let first = SubtitleEditorViewModel.SearchMatch(lineIndex: 0, range: NSRange(location: 3, length: 2))
        let second = SubtitleEditorViewModel.SearchMatch(lineIndex: 0, range: NSRange(location: 6, length: 2))
        let third = SubtitleEditorViewModel.SearchMatch(lineIndex: 2, range: NSRange(location: 0, length: 2))
        #expect(editor.searchMatches("go", options: options) == [first, second, third])
        for match in [first, second, third, first] {
            #expect(editor.findNext("go", options: options))
            #expect(editor.selection == [match.lineIndex])
            #expect(editor.activeMatch(for: "go", options: options) == match)
        }
    }

    @Test func replaceChangesOnlyTheReviewedOccurrenceAndIsOneUndoStep() {
        let original = [TestLines.line(0, 1_000, "🎵 go go", isDoubtful: true), TestLines.line(1_000, 2_000, "go", isDoubtful: true)]
        let editor = TestLines.editor(original, undoManager: undoManager)
        editor.findNext("go", options: options)
        editor.findNext("go", options: options)
        undoManager.step {
            #expect(editor.replaceMatch("go", with: "$1", options: options))
        }
        #expect(editor.lines.map(\.text) == ["🎵 go $1", "go"])
        #expect(editor.lines[0].confidence == nil)
        #expect(editor.lines[1] == original[1])
        #expect(editor.selection == [1])
        #expect(editor.activeMatch(for: "go", options: options)?.lineIndex == 1)
        #expect(editor.searchMatches("go", options: options)?.count == 2)
        undoManager.undo()
        #expect(editor.lines == original)
        #expect(editor.selection == [0])
        #expect(editor.activeMatch(for: "go", options: options) == nil)
        #expect(!undoManager.canUndo)
        undoManager.redo()
        #expect(editor.lines.map(\.text) == ["🎵 go $1", "go"])
        #expect(editor.selection == [1])
    }

    @Test func replaceExpandsCapturesAndSkipsTheInsertedMatch() {
        let editor = TestLines.editor([TestLines.line(0, 1_000, "go1 go2")])
        let query = #"go(\d)"#
        editor.findNext(query, options: regex)
        #expect(editor.replaceMatch(query, with: "go$1!", options: regex))
        #expect(editor.lines[0].text == "go1! go2")
        #expect(editor.activeMatch(for: query, options: regex)?.range == NSRange(location: 5, length: 3))

        editor.load([TestLines.line(0, 1_000, "go1")], isEditable: true)
        editor.findNext(query, options: regex)
        #expect(editor.replaceMatch(query, with: "go$1!", options: regex))
        #expect(editor.lines[0].text == "go1!")
        #expect(editor.activeMatch(for: query, options: regex) == nil)
        #expect(editor.searchMatches(query, options: regex)?.count == 1)
    }

    @Test func replaceCanDeleteAdjacentHitsAndAdvancePastZeroWidthHits() {
        let editor = TestLines.editor([TestLines.line(0, 1_000, "xx")])
        editor.findNext("x", options: options)
        #expect(editor.replaceMatch("x", with: "", options: options))
        #expect(editor.activeMatch(for: "x", options: options)?.range == NSRange(location: 0, length: 1))
        #expect(editor.replaceMatch("x", with: "", options: options))
        #expect(editor.lines[0].text.isEmpty)
        #expect(editor.activeMatch(for: "x", options: options) == nil)

        editor.load([TestLines.line(0, 1_000, "xx")], isEditable: true)
        let query = "(?=x)"
        editor.findNext(query, options: regex)
        #expect(editor.replaceMatch(query, with: "!", options: regex))
        #expect(editor.lines[0].text == "!xx")
        #expect(editor.activeMatch(for: query, options: regex)?.range == NSRange(location: 2, length: 0))
    }

    @Test func replaceRejectsStaleOrMissingHitsAndAdvancesOnANoOp() {
        let editor = TestLines.editor([TestLines.line(0, 1_000, "go go"), TestLines.line(1_000, 2_000, "go")], undoManager: undoManager)
        #expect(!editor.replaceMatch("go", with: "stop", options: options))
        editor.findNext("go", options: options)
        #expect(!editor.replaceMatch("other", with: "stop", options: options))
        #expect(!editor.replaceMatch("go", with: "stop", options: .init(matchesCase: true)))
        undoManager.step {
            #expect(editor.replaceMatch("go", with: "go", options: options))
        }
        #expect(!undoManager.canUndo)
        #expect(editor.activeMatch(for: "go", options: options)?.range.location == 3)
        editor.select([1])
        #expect(!editor.replaceMatch("go", with: "stop", options: options))
        editor.findNext("go", options: options)
        editor.setText("go still matches")
        #expect(!editor.replaceMatch("go", with: "stop", options: options))
    }

    @Test func replaceAllOnlyChangesSelectedCuesAndUndoesTogether() {
        let original = [
            TestLines.line(0, 1_000, "go GO", isDoubtful: true),
            TestLines.line(1_000, 2_000, "go", isDoubtful: true),
            TestLines.line(2_000, 3_000, "go go", isDoubtful: true),
        ]
        let editor = TestLines.editor(original, undoManager: undoManager)
        editor.select([0, 2])
        undoManager.step {
            #expect(editor.replaceAll("go", with: "go!", options: options, scope: .selectedCues) == 2)
        }
        #expect(editor.lines.map(\.text) == ["go! go!", "go", "go! go!"])
        #expect(editor.lines[1] == original[1])
        #expect(editor.selection == [0, 2])
        undoManager.undo()
        #expect(editor.lines == original)
        #expect(editor.selection == [0, 2])
        #expect(!undoManager.canUndo)
        undoManager.redo()
        #expect(editor.lines.map(\.text) == ["go! go!", "go", "go! go!"])
        #expect(editor.selection == [0, 2])
        #expect(editor.replaceAll("go", with: "stop", options: options) == 3)
    }

    @Test func selectedCueScopeDoesNotFallBackToMatchingUnselectedCues() {
        let original = [TestLines.line(0, 1_000, "go"), TestLines.line(1_000, 2_000, "stay")]
        let editor = TestLines.editor(original, undoManager: undoManager)
        #expect(editor.replaceAll("go", with: "stop", options: options, scope: .selectedCues) == 0)
        editor.select([1])
        #expect(editor.replaceAll("go", with: "stop", options: options, scope: .selectedCues) == 0)
        #expect(editor.lines == original)
        #expect(!undoManager.canUndo)
    }

    @Test func invalidOrEmptyPatternsAndReadOnlyCuesCannotBeReplaced() {
        let original = [TestLines.line(0, 1_000, "go")]
        let editor = TestLines.editor(original, undoManager: undoManager)
        editor.select([0])
        for query in ["", "["] {
            #expect(editor.searchMatches(query, options: regex) == nil)
            #expect(!editor.findNext(query, options: regex))
            #expect(!editor.replaceMatch(query, with: "stop", options: regex))
            #expect(editor.replaceAll(query, with: "stop", options: regex, scope: .selectedCues) == 0)
        }
        editor.load(original, isEditable: false)
        #expect(editor.findNext("go", options: options))
        #expect(!editor.replaceMatch("go", with: "stop", options: options))
        #expect(editor.replaceAll("go", with: "stop", options: options, scope: .selectedCues) == 0)
        #expect(editor.lines == original)
        #expect(!undoManager.canUndo)
    }
}
