import Foundation
import Testing
import TranscriberCore

struct SubtitleEditorQATests {
    @Test func navigatesAndUpdatesAfterFixingAnIssue() {
        let editor = TestLines.editor([
            TestLines.line(0, 1_000, "A clean cue"),
            TestLines.line(1_000, 2_000, "This cue is too fast"),
            TestLines.line(2_000, 2_200, "Short"),
        ])
        #expect(editor.activeQAIssue == nil)
        #expect(editor.selectNextQAIssue())
        #expect(editor.activeIndex == 1)
        #expect(editor.activeQAIssue?.rules == [.readingSpeed])
        #expect(editor.activeQAPosition?.current == 1)
        #expect(editor.activeQAPosition?.total == 2)
        #expect(editor.selectPreviousQAIssue())
        #expect(editor.activeIndex == 2)
        #expect(editor.selectNextQAIssue())
        #expect(editor.activeIndex == 1)

        editor.setText("Fixed")
        #expect(editor.activeQAPosition == nil)
        #expect(editor.qaReport.issues.map(\.lineIndex) == [2])
        #expect(editor.selectNextQAIssue())
        #expect(editor.activeQAPosition?.total == 1)
    }

    @Test func savesThresholdsAndRuleTogglesAndResetsThemTogether() {
        let defaults = TestLines.isolatedDefaults()
        let editor = SubtitleEditorViewModel(userDefaults: defaults)
        editor.load([TestLines.line(0, 1_000, "abcdef")], isEditable: true)
        editor.select([0])
        let thresholds = SubtitleQA.Thresholds(maxCharactersPerSecond: 5, maxOverlap: AudioTime(milliseconds: 100), maxCharactersPerLine: 5)
        editor.updateQAThresholds(thresholds)
        #expect(editor.characterCount?.limit == 5)
        #expect(editor.rows[0].readingSpeedWarning > 0)
        editor.toggleQARule(.readingSpeed)
        #expect(editor.qaReport.countsByRule[.readingSpeed] == 1)
        #expect(editor.activeQAIssue?.rules == [.lineTooLong])
        let reopened = SubtitleEditorViewModel(userDefaults: defaults)
        #expect(reopened.qaThresholds == editor.qaThresholds)
        reopened.resetQAThresholds()
        #expect(SubtitleEditorViewModel(userDefaults: defaults).qaThresholds == .default)
    }

    @Test func missingOrInvalidPreferencesAndEmptyDocumentsAreSafe() throws {
        let defaults = TestLines.isolatedDefaults()
        #expect(SubtitleEditorViewModel(userDefaults: defaults).qaThresholds == .default)
        defaults.set(Data([0]), forKey: SubtitleEditorViewModel.qaThresholdsKey)
        let editor = SubtitleEditorViewModel(userDefaults: defaults)
        #expect(editor.qaThresholds == .default)
        #expect(!editor.selectNextQAIssue())
        #expect(!editor.selectPreviousQAIssue())
        let invalid = SubtitleQA.Thresholds(maxLineCount: 0)
        editor.updateQAThresholds(invalid)
        #expect(editor.qaThresholds == .default)
        defaults.set(try JSONEncoder().encode(invalid), forKey: SubtitleEditorViewModel.qaThresholdsKey)
        #expect(SubtitleEditorViewModel(userDefaults: defaults).qaThresholds == .default)
    }
}
