import Foundation
import TranscriberCore

extension SubtitleEditorViewModel {
    static let qaThresholdsKey = "SubtitleQA.Thresholds"

    static func loadQAThresholds(from userDefaults: UserDefaults) -> SubtitleQA.Thresholds {
        guard let data = userDefaults.data(forKey: qaThresholdsKey),
              let thresholds = try? JSONDecoder().decode(SubtitleQA.Thresholds.self, from: data),
              thresholds.isValid else { return .default }
        return thresholds
    }

    var qaReport: SubtitleQA.Report {
        SubtitleQA.review(lines, thresholds: qaThresholds)
    }

    var activeQAIssue: SubtitleQA.Issue? {
        guard let activeIndex else { return nil }
        return qaReport.issues.first { $0.lineIndex == activeIndex }
    }

    var activeQAPosition: (current: Int, total: Int)? {
        guard let activeIndex else { return nil }
        let issues = qaReport.issues
        guard let position = issues.firstIndex(where: { $0.lineIndex == activeIndex }) else { return nil }
        return (position + 1, issues.count)
    }

    @discardableResult
    func selectNextQAIssue() -> Bool {
        guard let index = SubtitleQA.nextIssueIndex(after: activeIndex, in: qaReport.issues) else { return false }
        select([index])
        return true
    }

    @discardableResult
    func selectPreviousQAIssue() -> Bool {
        guard let index = SubtitleQA.previousIssueIndex(before: activeIndex, in: qaReport.issues) else { return false }
        select([index])
        return true
    }

    func toggleQARule(_ rule: SubtitleQA.Rule) {
        var thresholds = qaThresholds
        if thresholds.enabledRules.remove(rule) == nil {
            thresholds.enabledRules.insert(rule)
        }
        updateQAThresholds(thresholds)
    }

    func resetQAThresholds() {
        updateQAThresholds(.default)
    }
}
