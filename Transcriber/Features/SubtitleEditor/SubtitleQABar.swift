import AppKit
import TranscriberCore

final class SubtitleQABar: NSView {
    private static let inset: CGFloat = 10
    private static let spacing: CGFloat = 6

    private let editor: SubtitleEditorViewModel
    private let positionLabel = NSTextField(labelWithString: "")
    private let issueLabel = NSTextField(labelWithString: "")
    private var ruleButtons: [SubtitleQA.Rule: NSButton] = [:]
    private lazy var previousButton = button(String(localized: "Previous"), action: #selector(previousPressed(_:)))
    private lazy var nextButton = button(String(localized: "Next"), action: #selector(nextPressed(_:)))

    var onClose: () -> Void = {}
    var onSelectedLine: (Int) -> Void = { _ in }
    var onShowThresholds: () -> Void = {}

    init(editor: SubtitleEditorViewModel) {
        self.editor = editor
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SubtitleQABar is created in code")
    }

    private func build() {
        positionLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        positionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        issueLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        issueLabel.textColor = .secondaryLabelColor
        issueLabel.lineBreakMode = .byTruncatingTail
        issueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        issueLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let thresholds = button(String(localized: "Thresholds…"), action: #selector(thresholdsPressed(_:)))
        let done = button(String(localized: "Done"), action: #selector(donePressed(_:)))
        let navigation = NSStackView(views: [positionLabel, issueLabel, previousButton, nextButton, thresholds, done])
        navigation.spacing = Self.spacing

        let rules = NSStackView(views: SubtitleQA.Rule.allCases.map { rule in
            let pill = button(Self.shortName(rule), action: #selector(rulePressed(_:)))
            pill.setButtonType(.pushOnPushOff)
            pill.bezelStyle = .accessoryBar
            pill.showsBorderOnlyWhileMouseInside = true
            pill.toolTip = Self.ruleName(rule)
            ruleButtons[rule] = pill
            return pill
        })
        rules.spacing = Self.spacing
        let rows = NSStackView(views: [navigation, rules])
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = Self.spacing
        let separator = NSBox()
        separator.boxType = .separator
        for view in [rows, separator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        setContentHuggingPriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: topAnchor, constant: Self.inset),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            navigation.widthAnchor.constraint(equalTo: rows.widthAnchor),
            separator.topAnchor.constraint(equalTo: rows.bottomAnchor, constant: Self.inset),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.controlSize = .small
        return button
    }

    func refresh() {
        guard !isHidden else { return }
        let report = editor.qaReport
        let total = report.issues.count
        let enabledRules = editor.qaThresholds.enabledRules
        let position = editor.activeIndex.flatMap { index in report.issues.firstIndex { $0.lineIndex == index } }
        if let position {
            positionLabel.stringValue = String(localized: "Issue \(position + 1) of \(total)")
            issueLabel.stringValue = report.issues[position].rules.map(Self.ruleName).joined(separator: ", ")
        } else {
            positionLabel.stringValue = switch total {
            case 0: String(localized: "No issues")
            case 1: String(localized: "1 issue")
            default: String(localized: "\(total) issues")
            }
            issueLabel.stringValue = enabledRules.isEmpty ? String(localized: "All rules are off") : ""
        }
        issueLabel.toolTip = issueLabel.stringValue.isEmpty ? nil : issueLabel.stringValue
        nextButton.isEnabled = total > 0
        previousButton.isEnabled = total > 0
        for (rule, pill) in ruleButtons {
            let count = report.countsByRule[rule, default: 0]
            pill.title = String(localized: "\(Self.shortName(rule)) \(count)")
            pill.setAccessibilityLabel(String(localized: "\(Self.ruleName(rule)): \(count)"))
            pill.state = enabledRules.contains(rule) ? .on : .off
        }
    }

    func step(forward: Bool) {
        let moved = forward ? editor.selectNextQAIssue() : editor.selectPreviousQAIssue()
        if moved, let index = editor.activeIndex {
            onSelectedLine(index)
            refresh()
        } else {
            NSSound.beep()
        }
    }

    @objc private func previousPressed(_ sender: NSButton) { step(forward: false) }
    @objc private func nextPressed(_ sender: NSButton) { step(forward: true) }
    @objc private func thresholdsPressed(_ sender: NSButton) { onShowThresholds() }
    @objc private func donePressed(_ sender: NSButton) { onClose() }

    @objc private func rulePressed(_ sender: NSButton) {
        guard let rule = ruleButtons.first(where: { $0.value === sender })?.key else { return }
        editor.toggleQARule(rule)
        refresh()
    }

    private static func shortName(_ rule: SubtitleQA.Rule) -> String {
        switch rule {
        case .readingSpeed: String(localized: "CPS")
        case .tooShort: String(localized: "Short")
        case .tooLong: String(localized: "Long")
        case .overlapping: String(localized: "Overlap")
        case .lineTooLong: String(localized: "Chars/Line")
        case .tooManyLines: String(localized: "Lines")
        }
    }

    private static func ruleName(_ rule: SubtitleQA.Rule) -> String {
        switch rule {
        case .readingSpeed: String(localized: "Too fast")
        case .tooShort: String(localized: "Too short")
        case .tooLong: String(localized: "Too long")
        case .overlapping: String(localized: "Overlapping cues")
        case .lineTooLong: String(localized: "Line too long")
        case .tooManyLines: String(localized: "Too many lines")
        }
    }
}
