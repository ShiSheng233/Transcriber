import Testing
@testable import TranscriberCore

struct SubtitleQATests {
    @Test func groupsViolationsByCueAndCountsDisabledRules() {
        let lines = [
            cue(1_000, 1_200, String(repeating: "字", count: 41) + "\n\nend"),
            cue(0, 11_000, "Long duration"),
            cue(11_000, 11_500, "Fine"),
        ]
        var thresholds = SubtitleQA.Thresholds.default
        thresholds.enabledRules.remove(.overlapping)
        let report = SubtitleQA.review(lines, thresholds: thresholds)

        #expect(report.issues.map(\.lineIndex) == [0, 1])
        #expect(report.issues.map(\.rules) == [[.readingSpeed, .tooShort, .lineTooLong, .tooManyLines], [.tooLong]])
        #expect(report.countsByRule == [.readingSpeed: 1, .tooShort: 1, .tooLong: 1, .overlapping: 2, .lineTooLong: 1, .tooManyLines: 1])
        thresholds.enabledRules = []
        let disabled = SubtitleQA.review(lines, thresholds: thresholds)
        #expect(disabled.issues.isEmpty)
        #expect(disabled.countsByRule == report.countsByRule)
    }

    @Test func overlapToleranceUsesActualIntersectionAndExcludesTouchingAndZeroDuration() {
        let lines = [
            cue(1_500, 1_625), cue(950, 1_100), cue(0, 1_000), cue(1_500, 1_500),
            cue(1_500, 2_000), cue(2_000, 2_500), cue(1_550, 1_600),
        ]
        var thresholds = SubtitleQA.Thresholds(maxOverlap: AudioTime(milliseconds: 50), enabledRules: [.overlapping])
        #expect(SubtitleQA.review(lines, thresholds: thresholds).issues.map(\.lineIndex) == [0, 4])
        thresholds.maxOverlap = .zero
        #expect(SubtitleQA.review(lines, thresholds: thresholds).issues.map(\.lineIndex) == [0, 1, 2, 4, 6])
    }

    @Test func usesStrictLimitsAndDoesNotDivideByZero() {
        let thresholds = SubtitleQA.Thresholds(maxCharactersPerSecond: 4, minDuration: AudioTime(milliseconds: 1_000),
                                              maxDuration: AudioTime(milliseconds: 1_000), maxCharactersPerLine: 3)
        let report = SubtitleQA.review([cue(0, 1_000, "ab,\n cd"), cue(1_000, 1_000, "abc")], thresholds: thresholds)
        #expect(report.issues.map(\.rules) == [[.tooShort]])
        #expect(report.issues.map(\.lineIndex) == [1])
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func measuresLinesWithoutCountingLineEndings(_ separator: String) {
        let thresholds = SubtitleQA.Thresholds(maxCharactersPerLine: 4, maxLineCount: 2)
        let lines = [
            cue(0, 1_000, ["abcd", "abcd"].joined(separator: separator)),
            cue(1_000, 2_000, ["abcde", "abc"].joined(separator: separator)),
            cue(2_000, 3_000, ["abc", "", "abc"].joined(separator: separator)),
            cue(3_000, 4_000, ""),
        ]
        let report = SubtitleQA.review(lines, thresholds: thresholds)
        #expect(report.issues.map(\.lineIndex) == [1, 2])
        #expect(report.issues.map(\.rules) == [[.lineTooLong], [.tooManyLines]])
        #expect(report.countsByRule[.lineTooLong] == 1)
        #expect(report.countsByRule[.tooManyLines] == 1)
    }

    @Test func navigatesFromNonIssueCuesAndWrapsInBothDirections() {
        let issues = SubtitleQA.review([cue(0, 1), cue(10, 1_010), cue(1_010, 1_011)]).issues
        #expect(SubtitleQA.nextIssueIndex(after: nil, in: issues) == 0)
        #expect(SubtitleQA.previousIssueIndex(before: nil, in: issues) == 2)
        #expect(SubtitleQA.nextIssueIndex(after: 1, in: issues) == 2)
        #expect(SubtitleQA.previousIssueIndex(before: 1, in: issues) == 0)
        #expect(SubtitleQA.nextIssueIndex(after: 2, in: issues) == 0)
        #expect(SubtitleQA.previousIssueIndex(before: 0, in: issues) == 2)
    }

    @Test func emptyReviewHasZeroCountsAndNoNavigation() {
        let report = SubtitleQA.review([])
        #expect(report.issues.isEmpty)
        #expect(report.countsByRule.count == SubtitleQA.Rule.allCases.count)
        #expect(report.countsByRule.values.allSatisfy { $0 == 0 })
        #expect(SubtitleQA.nextIssueIndex(after: 0, in: report.issues) == nil)
        #expect(SubtitleQA.previousIssueIndex(before: nil, in: report.issues) == nil)
    }

    private func cue(_ startMilliseconds: Int, _ endMilliseconds: Int, _ text: String = "") -> TimedText {
        TimedText(start: AudioTime(milliseconds: startMilliseconds), end: AudioTime(milliseconds: endMilliseconds), text: text)
    }
}
