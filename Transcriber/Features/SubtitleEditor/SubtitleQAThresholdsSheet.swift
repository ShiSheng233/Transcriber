import AppKit
import TranscriberCore

final class SubtitleQAThresholdsSheet: EditorSheet {
    private static let fieldWidth: CGFloat = 100
    private let editor: SubtitleEditorViewModel
    private lazy var speedField = numberField(width: Self.fieldWidth)
    private lazy var minDurationField = numberField(width: Self.fieldWidth)
    private lazy var maxDurationField = numberField(width: Self.fieldWidth)
    private lazy var maxOverlapField = numberField(width: Self.fieldWidth)
    private lazy var charactersField = numberField(width: Self.fieldWidth)
    private lazy var lineCountField = numberField(width: Self.fieldWidth)

    init(editor: SubtitleEditorViewModel) {
        self.editor = editor
        super.init(title: String(localized: "Subtitle QA Thresholds"), confirmTitle: String(localized: "Save"))
        let fields: [(String, NSTextField)] = [
            (String(localized: "Maximum reading speed (CPS)"), speedField),
            (String(localized: "Minimum duration (ms)"), minDurationField),
            (String(localized: "Maximum duration (ms)"), maxDurationField),
            (String(localized: "Allowed overlap (ms)"), maxOverlapField),
            (String(localized: "Maximum characters per line"), charactersField),
            (String(localized: "Maximum lines per cue"), lineCountField),
        ]
        for (label, field) in fields {
            field.setAccessibilityLabel(label)
            form.addArrangedSubview(row(label, [field]))
        }
        let reset = NSButton(title: String(localized: "Reset to Defaults"), target: self, action: #selector(resetPressed(_:)))
        form.addArrangedSubview(reset)
    }

    override func begin(on window: NSWindow) {
        guard window.attachedSheet == nil else { return }
        fill(editor.qaThresholds)
        super.begin(on: window)
    }

    override func update() {
        confirmButton.isEnabled = draft != nil
        summaryLabel.stringValue = confirmButton.isEnabled ? "" : String(localized: "Check numeric limits and duration order.")
    }

    override func confirm() -> Bool {
        guard let draft else { return false }
        editor.updateQAThresholds(draft)
        return true
    }

    @objc private func resetPressed(_ sender: NSButton) {
        window?.makeFirstResponder(nil)
        fill(.default)
        update()
    }

    private func fill(_ thresholds: SubtitleQA.Thresholds) {
        speedField.stringValue = String(thresholds.maxCharactersPerSecond)
            .replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? ".")
        minDurationField.stringValue = String(thresholds.minDuration.milliseconds)
        maxDurationField.stringValue = String(thresholds.maxDuration.milliseconds)
        maxOverlapField.stringValue = String(thresholds.maxOverlap.milliseconds)
        charactersField.stringValue = String(thresholds.maxCharactersPerLine)
        lineCountField.stringValue = String(thresholds.maxLineCount)
    }

    private var draft: SubtitleQA.Thresholds? {
        let speedText = speedField.stringValue.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
        guard let speed = Double(speedText),
              let minimum = time(minDurationField),
              let maximum = time(maxDurationField),
              let overlap = time(maxOverlapField),
              let characters = Int(charactersField.stringValue),
              let lines = Int(lineCountField.stringValue) else { return nil }
        let thresholds = SubtitleQA.Thresholds(
            maxCharactersPerSecond: speed,
            minDuration: minimum,
            maxDuration: maximum,
            maxOverlap: overlap,
            maxCharactersPerLine: characters,
            maxLineCount: lines,
            enabledRules: editor.qaThresholds.enabledRules
        )
        return thresholds.isValid ? thresholds : nil
    }

    private func time(_ field: NSTextField) -> AudioTime? {
        guard let milliseconds = Int(field.stringValue),
              (0...AudioTime.maximumSubtitleTime.milliseconds).contains(milliseconds) else { return nil }
        return AudioTime(milliseconds: milliseconds)
    }
}
