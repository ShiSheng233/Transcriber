import AppKit
import TranscriberCore

/// Find and Replace above the grid, as in other Mac editors: the found line
/// stays in view and can be edited, which a sheet over the window prevents.
/// Return finds the next line, Escape closes the bar.
final class FindReplaceBar: NSView {
    private static let fieldMinimumWidth: CGFloat = 120
    private static let inset: CGFloat = 10

    private let editor: SubtitleEditorViewModel
    private let findField = NSSearchField()
    private let replaceField = NSTextField()
    private let matchCaseButton = NSButton(title: "Aa", target: nil, action: nil)
    private let regexButton = NSButton(title: ".*", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private lazy var findNextButton = NSButton(title: String(localized: "Find Next"), target: self, action: #selector(findNext(_:)))
    private lazy var replaceAllButton = NSButton(title: String(localized: "Replace All"), target: self, action: #selector(replaceAll(_:)))

    /// Asked to hide the bar.
    var onClose: () -> Void = {}
    /// The selection moved to a found line.
    var onFound: (Int) -> Void = { _ in }

    init(editor: SubtitleEditorViewModel) {
        self.editor = editor
        super.init(frame: .zero)
        build()
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("FindReplaceBar is created in code")
    }

    private func build() {
        findField.placeholderString = String(localized: "Find")
        findField.sendsWholeSearchString = true  // the action is Return, not every letter
        findField.delegate = self
        replaceField.placeholderString = String(localized: "Replace with")
        replaceField.delegate = self
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        for (button, name) in [(matchCaseButton, String(localized: "Match case")), (regexButton, String(localized: "Regular expression"))] {
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .accessoryBar
            button.controlSize = .small
            button.showsBorderOnlyWhileMouseInside = true  // plain while off, filled while on
            button.toolTip = name
            button.setAccessibilityLabel(name)
            button.target = self
            button.action = #selector(optionChanged(_:))
        }
        let done = NSButton(title: String(localized: "Done"), target: self, action: #selector(close(_:)))
        for button in [findNextButton, replaceAllButton, done] {
            button.controlSize = .small
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for field in [findField, replaceField] {
            field.controlSize = .small
            field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.fieldMinimumWidth).isActive = true
        }
        let findRow = NSStackView(views: [findField, matchCaseButton, regexButton, findNextButton, done])
        let replaceRow = NSStackView(views: [replaceField, statusLabel, replaceAllButton])
        for row in [findRow, replaceRow] {
            row.spacing = 6
            row.distribution = .fill
        }
        let separator = NSBox()
        separator.boxType = .separator
        let rows = NSStackView(views: [findRow, replaceRow])
        rows.orientation = .vertical
        rows.spacing = 6
        for view in [rows, separator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            findRow.widthAnchor.constraint(equalTo: rows.widthAnchor),
            replaceRow.widthAnchor.constraint(equalTo: rows.widthAnchor),
            separator.topAnchor.constraint(equalTo: rows.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private var query: String {
        findField.stringValue
    }

    private var options: SubtitleEditorViewModel.SearchOptions {
        .init(matchesCase: matchCaseButton.state == .on, usesRegularExpression: regexButton.state == .on)
    }

    func focus() {
        window?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    /// How many lines match, and which buttons can run. Also called when the
    /// lines changed.
    func refresh() {
        guard !isHidden else { return }
        let isValid = SubtitleEditorViewModel.pattern(for: query, options: options) != nil
        let count = isValid ? editor.lines(matching: [.text(query, options)], requiresAll: true).count : 0
        statusLabel.textColor = query.isEmpty || isValid ? .secondaryLabelColor : .systemRed
        statusLabel.stringValue = if query.isEmpty {
            ""
        } else if !isValid {
            String(localized: "Invalid regular expression")
        } else {
            count == 0 ? String(localized: "Not found") : String(localized: "\(count) lines match")
        }
        findNextButton.isEnabled = count > 0
        replaceAllButton.isEnabled = count > 0 && editor.isEditable
    }

    /// Selects the next matching line; false when there is none or nothing to look for.
    @discardableResult
    func findNext() -> Bool {
        guard editor.findNext(query, options: options), let index = editor.activeIndex else { return false }
        onFound(index)
        return true
    }

    var hasQuery: Bool {
        !query.isEmpty
    }

    @objc private func findNext(_ sender: Any?) {
        if !findNext() {
            NSSound.beep()
        }
    }

    @objc private func replaceAll(_ sender: Any?) {
        let count = editor.replaceAll(query, with: replaceField.stringValue, options: options)
        refresh()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = count == 1 ? String(localized: "1 line changed") : String(localized: "\(count) lines changed")
    }

    @objc private func optionChanged(_ sender: Any?) {
        refresh()
    }

    @objc private func close(_ sender: Any?) {
        onClose()
    }
}

extension FindReplaceBar: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === findField {
            refresh()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)) where control === findField:
            findNext(control)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose()
            return true
        default:
            return false
        }
    }
}
