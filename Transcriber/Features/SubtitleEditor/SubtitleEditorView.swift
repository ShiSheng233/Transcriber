import AppKit
import TranscriberCore

/// The editor pane, top to bottom as in Aegisub: the action bar, the edit
/// box for the active line, and the grid of lines. When the language model
/// changed the file, each line's original sits above its text. Text is kept as it is typed; Return moves to the next line (or
/// makes one after the last), Shift-Return adds a line break.
final class SubtitleEditorView: NSView {
    private enum Column {
        static let number = NSUserInterfaceItemIdentifier("Number")
        static let start = NSUserInterfaceItemIdentifier("Start")
        static let end = NSUserInterfaceItemIdentifier("End")
        static let duration = NSUserInterfaceItemIdentifier("Duration")
        static let speed = NSUserInterfaceItemIdentifier("CPS")
        static let text = NSUserInterfaceItemIdentifier("Text")
    }

    private let viewModel: SubtitleEditorViewModel
    /// Called when the user selects a line, to seek the player to it.
    var onUserSelectedLine: (Int) -> Void = { _ in }

    /// One line of text, or the original above it.
    private static let rowHeight: CGFloat = 24
    private static let rowHeightWithSource: CGFloat = 40

    let actionBar = SubtitleEditorActionBar()
    let findBar: FindReplaceBar
    private let qaBar: SubtitleQABar
    var onShowQAThresholds: () -> Void = {}
    private var actionBarSeparator = NSBox()
    private let tableView = SubtitleGridTableView()
    private let sourceLabel = NSTextField(wrappingLabelWithString: "")
    private let startField = NSTextField()
    private let endField = NSTextField()
    private let characterCountLabel = NSTextField(labelWithString: "")
    private let textView = SubtitleTextView()
    private lazy var editBox = buildEditBox()
    private var usesSpatialPreview = false
    private var spatialCueIndex: Int?
    private var hasOpenedSpatialEditBox = false
    private var rowWithPreviewText: Int?
    private var rowWithEditBox: Int?
    var onSpatialEditBoxChanged: () -> Void = {}
    /// In the empty edit box while no line is selected.
    private let textHint = NSTextField(labelWithString: String(localized: "Select a line to edit it"))
    private var displayedRows: [SubtitleEditorViewModel.Row] = []
    private var displayedActiveIndex: Int?
    private var displayedFindMatch: SubtitleEditorViewModel.SearchMatch?
    /// The active line's times as shown, to tell a typed time from one that
    /// was only focused (the field shows centiseconds; the line has more).
    private var displayedTimes: [ObjectIdentifier: String] = [:]
    /// The time field being typed in; until then it follows the active line.
    private var editedTimeField: NSTextField?
    private var isApplyingSelection = false
    private var binder: ObservationBinder?
    /// Over the grid while it is empty: what will show there, or why nothing does.
    private let placeholderLabel = NSTextField(labelWithString: "")

    init(viewModel: SubtitleEditorViewModel) {
        self.viewModel = viewModel
        findBar = FindReplaceBar(editor: viewModel)
        qaBar = SubtitleQABar(editor: viewModel)
        super.init(frame: .zero)
        findBar.isHidden = true
        findBar.onClose = { [weak self] in self?.hideFindBar() }
        findBar.onFound = { [weak self] index in self?.onUserSelectedLine(index) }
        qaBar.isHidden = true
        qaBar.onClose = { [weak self] in self?.hideQAReview() }
        qaBar.onShowThresholds = { [weak self] in self?.onShowQAThresholds() }
        qaBar.onStep = { [weak self] forward in self?.stepQAIssue(forward: forward) }
        buildGrid()
        let gridScroll = NSScrollView()
        gridScroll.documentView = tableView
        gridScroll.hasVerticalScroller = true
        gridScroll.autohidesScrollers = true

        actionBarSeparator = Self.separator()
        let column = NSStackView(views: [actionBar, actionBarSeparator, editBox, findBar, qaBar, gridScroll])
        column.orientation = .vertical
        column.spacing = 0
        column.distribution = .fill
        column.detachesHiddenViews = true
        column.translatesAutoresizingMaskIntoConstraints = false
        for view in column.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        // The grid takes the height the rest leaves.
        gridScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        gridScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        addSubview(column)
        placeholderLabel.textColor = .secondaryLabelColor
        placeholderLabel.alignment = .center
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.centerXAnchor.constraint(equalTo: gridScroll.centerXAnchor),
            // Between the header row and the bottom, whatever shows above the grid.
            placeholderLabel.centerYAnchor.constraint(equalTo: gridScroll.centerYAnchor, constant: 14),
            placeholderLabel.widthAnchor.constraint(lessThanOrEqualTo: gridScroll.widthAnchor, constant: -40),
            column.topAnchor.constraint(equalTo: topAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor),
            gridScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SubtitleEditorView is created in code")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        viewModel.undoManager = window?.undoManager
    }

    /// `nil` once there are lines.
    func setPlaceholder(_ text: String?) {
        placeholderLabel.stringValue = text ?? ""
        placeholderLabel.isHidden = text == nil
        // Stripes behind the text would strike it through.
        tableView.usesAlternatingRowBackgroundColors = text == nil
    }

    /// The action bar is shown from the window toolbar, like the player.
    func setActionBarVisible(_ isVisible: Bool) {
        actionBar.isHidden = !isVisible
        actionBarSeparator.isHidden = !isVisible
    }

    func setSpatialPreview(enabled: Bool, cueIndex: Int?) -> Bool {
        usesSpatialPreview = enabled
        spatialCueIndex = cueIndex
        if !enabled { hasOpenedSpatialEditBox = false }
        updateSpatialRows()
        return cueIndex == nil || cueIndex != rowWithEditBox
    }

    private func updateSpatialRows() {
        let previous = [rowWithPreviewText, rowWithEditBox]
        editBox.isHidden = usesSpatialPreview && !hasOpenedSpatialEditBox && findBar.isHidden
        rowWithEditBox = usesSpatialPreview && !editBox.isHidden ? viewModel.activeIndex : nil
        rowWithPreviewText = usesSpatialPreview && spatialCueIndex != rowWithEditBox ? spatialCueIndex : nil
        let current = [rowWithPreviewText, rowWithEditBox]
        guard previous != current else { return }
        let changed = IndexSet((previous + current).compactMap { $0 }.filter(displayedRows.indices.contains))
        if !changed.isEmpty {
            tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<tableView.numberOfColumns))
        }
    }

    func showFindBar() {
        qaBar.isHidden = true
        findBar.isHidden = false
        updateSpatialRows()
        onSpatialEditBoxChanged()
        findBar.refresh()
        layoutSubtreeIfNeeded()
        findBar.focus()
    }

    private func hideFindBar() {
        findBar.isHidden = true
        viewModel.clearSearchMatch()
        window?.makeFirstResponder(tableView)
        updateSpatialRows()
        onSpatialEditBoxChanged()
    }

    func showQAReview() {
        if !findBar.isHidden {
            hideFindBar()
        }
        qaBar.isHidden = false
        qaBar.refresh()
        layoutSubtreeIfNeeded()
    }

    func stepQAIssue(forward: Bool) {
        if editedTimeField != nil, window?.makeFirstResponder(tableView) != true {
            return
        }
        commitPendingText()
        if qaBar.isHidden {
            showQAReview()
        }
        let moved = forward ? viewModel.selectNextQAIssue() : viewModel.selectPreviousQAIssue()
        if moved, let index = viewModel.activeIndex {
            scrollToShow(row: index)
            onUserSelectedLine(index)
            qaBar.refresh()
        } else {
            NSSound.beep()
        }
    }

    private func hideQAReview() {
        qaBar.isHidden = true
        window?.makeFirstResponder(tableView)
    }

    private static func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        return line
    }

    /// Whether the edit box's text view has the cursor, for Split at Playhead.
    var isEditingText: Bool {
        window?.firstResponder === textView
    }

    /// Puts the cursor in the text box (double-click in the grid).
    func focusText() {
        guard viewModel.canEditSelection else { return }
        if usesSpatialPreview && editBox.isHidden {
            hasOpenedSpatialEditBox = true
            updateSpatialRows()
            onSpatialEditBoxChanged()
            layoutSubtreeIfNeeded()
        }
        window?.makeFirstResponder(textView)
    }

    /// Where the edit box's cursor is, for Split.
    var textCursorOffset: Int {
        let location = textView.selectedRange().location
        return textView.string.prefix(location == NSNotFound ? 0 : location).count
    }

    /// Text is committed as it is typed; kept for callers that need to be sure.
    func commitPendingText() {
        // Until the box is redrawn for a newly selected line, its text is the old line's.
        guard viewModel.activeIndex == displayedActiveIndex else { return }
        if viewModel.activeIndex != nil, viewModel.isEditable, textView.string != viewModel.activeLine?.text {
            viewModel.setText(textView.string)
        }
    }

    // MARK: Building

    private func buildGrid() {
        let columns: [(NSUserInterfaceItemIdentifier, String, CGFloat?)] = [
            (Column.number, "#", 48),
            (Column.start, String(localized: "Start"), 92),
            (Column.end, String(localized: "End"), 92),
            (Column.duration, String(localized: "Duration"), 80),
            (Column.speed, String(localized: "CPS"), 44),
            (Column.text, String(localized: "Text"), nil),
        ]
        for (identifier, title, width) in columns {
            let column = NSTableColumn(identifier: identifier)
            column.title = title
            if identifier == Column.speed {
                column.headerToolTip = String(localized: "Characters per second")
            }
            if let width {
                column.width = width
                column.resizingMask = []
                column.headerCell.alignment = .right  // over right-aligned numbers
            } else {
                column.resizingMask = .autoresizingMask
            }
            tableView.addTableColumn(column)
        }
        tableView.style = .fullWidth
        tableView.rowHeight = 24
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        // Letters are playback keys in the grid, not a search for a line.
        tableView.allowsTypeSelect = false
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked(_:))
        tableView.menu = SubtitleEditorMenu.make()
        tableView.onReturn = { [weak self] in self?.focusText() }
        tableView.setAccessibilityLabel(String(localized: "Subtitles"))
    }

    private func buildEditBox() -> NSView {
        for field in [startField, endField] {
            field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            field.alignment = .center
            field.delegate = self
            field.target = self
            field.action = #selector(timeFieldCommitted(_:))
            field.widthAnchor.constraint(equalToConstant: 96).isActive = true
        }
        startField.placeholderString = String(localized: "Start")
        endField.placeholderString = String(localized: "End")
        startField.setAccessibilityLabel(String(localized: "Start"))
        endField.setAccessibilityLabel(String(localized: "End"))
        textView.setAccessibilityLabel(String(localized: "Subtitle text"))
        characterCountLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        characterCountLabel.toolTip = String(localized: "Characters in the longest line / limit")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let timeRow = NSStackView(views: [startField, NSTextField(labelWithString: "→"), endField, spacer, characterCountLabel])
        timeRow.spacing = 6

        textView.font = .systemFont(ofSize: NSFont.systemFontSize + 2)
        textView.isRichText = false
        // Undo is the editor's: typing in a line is one step, as in Aegisub.
        textView.allowsUndo = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.delegate = self
        textView.autoresizingMask = [.width]
        let textScroll = NSScrollView()
        textScroll.documentView = textView
        textScroll.hasVerticalScroller = true
        textScroll.autohidesScrollers = true
        textScroll.borderType = .noBorder
        textScroll.drawsBackground = false
        textView.drawsBackground = false
        textHint.textColor = .placeholderTextColor
        textHint.font = textView.font
        // Rounded like the time fields above it.
        let textBox = NSBox()
        textBox.boxType = .custom
        textBox.titlePosition = .noTitle
        textBox.cornerRadius = 6
        textBox.borderColor = .separatorColor
        textBox.fillColor = .textBackgroundColor
        textBox.contentViewMargins = NSSize(width: 1, height: 1)
        let textContent = NSView()
        for view in [textScroll, textHint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            textContent.addSubview(view)
        }
        NSLayoutConstraint.activate([
            textScroll.topAnchor.constraint(equalTo: textContent.topAnchor),
            textScroll.bottomAnchor.constraint(equalTo: textContent.bottomAnchor),
            textScroll.leadingAnchor.constraint(equalTo: textContent.leadingAnchor),
            textScroll.trailingAnchor.constraint(equalTo: textContent.trailingAnchor),
            textHint.centerXAnchor.constraint(equalTo: textContent.centerXAnchor),
            textHint.centerYAnchor.constraint(equalTo: textContent.centerYAnchor),
        ])
        textBox.contentView = textContent
        textBox.heightAnchor.constraint(equalToConstant: 64).isActive = true

        sourceLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        sourceLabel.textColor = .secondaryLabelColor
        sourceLabel.isSelectable = true
        sourceLabel.maximumNumberOfLines = 2
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.toolTip = String(localized: "The line before the language model changed it")
        sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let box = NSStackView(views: [timeRow, sourceLabel, textBox])
        box.detachesHiddenViews = true
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6
        box.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 10, right: 10)
        textBox.widthAnchor.constraint(equalTo: box.widthAnchor, constant: -20).isActive = true
        timeRow.widthAnchor.constraint(equalTo: box.widthAnchor, constant: -20).isActive = true
        sourceLabel.widthAnchor.constraint(equalTo: box.widthAnchor, constant: -20).isActive = true

        let separator = Self.separator()
        let container = NSStackView(views: [box, separator])
        container.orientation = .vertical
        container.spacing = 0
        separator.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        box.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        container.setContentHuggingPriority(.required, for: .vertical)
        return container
    }

    // MARK: Rendering

    private func render() {
        // Reloading can change AppKit's selection. Keep the model's selection authoritative during rendering.
        isApplyingSelection = true
        defer { isApplyingSelection = false }

        let rows = viewModel.rows
        let rowHeight = viewModel.showsSourceColumn ? Self.rowHeightWithSource : Self.rowHeight
        let rowHeightChanged = tableView.rowHeight != rowHeight
        if rowHeightChanged || rows.count != displayedRows.count {
            if rowHeightChanged {
                tableView.rowHeight = rowHeight
            }
            displayedRows = rows
            tableView.reloadData()
        } else if rows != displayedRows {
            // Reload only the rows that changed (typing, playhead): keeps editing smooth.
            let changed = IndexSet(rows.indices.filter { rows[$0] != displayedRows[$0] })
            displayedRows = rows
            tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<tableView.numberOfColumns))
        }
        let selection = IndexSet(viewModel.selection)
        if tableView.selectedRowIndexes != selection {
            tableView.selectRowIndexes(selection, byExtendingSelection: false)
            if let first = selection.first {
                scrollToShow(row: first)
            }
        }
        updateSpatialRows()
        actionBar.validate()
        findBar.refresh()
        qaBar.refresh()
        renderEditBox()
    }

    /// Keeps a few rows of context below the row, like Aegisub's margin, so
    /// a followed line is never pinned to the bottom edge.
    private func scrollToShow(row: Int) {
        tableView.scrollRowToVisible(min(row + 3, tableView.numberOfRows - 1))
        tableView.scrollRowToVisible(max(row - 1, 0))
    }

    private func renderEditBox() {
        let line = viewModel.activeLine
        let editable = viewModel.isEditable && line != nil
        for field in [startField, endField] {
            field.isEditable = editable
            field.isEnabled = line != nil
        }
        textView.isEditable = editable
        textHint.isHidden = line != nil || viewModel.lines.isEmpty || !viewModel.isEditable
        if textView.isContinuousSpellCheckingEnabled != viewModel.checksSpellingWhileTyping {
            textView.isContinuousSpellCheckingEnabled = viewModel.checksSpellingWhileTyping
        }
        show(line.map { SubtitleTimeFormat.string($0.start) } ?? "", in: startField)
        show(line.map { SubtitleTimeFormat.string($0.end) } ?? "", in: endField)
        let source = viewModel.showsSourceColumn ? viewModel.activeSource : nil
        sourceLabel.stringValue = source ?? ""
        sourceLabel.isHidden = source == nil
        if let count = viewModel.characterCount {
            characterCountLabel.stringValue = "\(count.count)/\(count.limit)"
            characterCountLabel.textColor = count.count > count.limit ? .systemRed : .secondaryLabelColor
        } else {
            characterCountLabel.stringValue = ""
        }
        // A different line, or the same line changed elsewhere (undo).
        // This also applies while the cursor is in the box: typing keeps the
        // two equal, so a difference is an undo or an answer from a model.
        // Text an input method is still composing is left alone.
        let text = line?.text ?? ""
        let textChanged = textView.string != text
        if viewModel.activeIndex != displayedActiveIndex {
            displayedActiveIndex = viewModel.activeIndex
            textView.string = text
        } else if textChanged, !textView.hasMarkedText() {
            let cursor = min(textView.selectedRange().location, (text as NSString).length)
            textView.string = text
            textView.setSelectedRange(NSRange(location: cursor, length: 0))
        }
        updateFindHighlight(textChanged: textChanged)
    }

    private func updateFindHighlight(textChanged: Bool) {
        let match = findBar.activeMatch
        guard match != displayedFindMatch || (textChanged && match != nil) else { return }
        let textRange = NSRange(location: 0, length: textView.string.utf16.count)
        if displayedFindMatch?.range.length ?? 0 > 0, textRange.length > 0 {
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: textRange)
            textView.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: textRange)
        }
        displayedFindMatch = match
        guard let range = match?.range, NSMaxRange(range) <= NSMaxRange(textRange) else { return }
        if range.length > 0 {
            textView.layoutManager?.addTemporaryAttributes(
                [.backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black], forCharacterRange: range
            )
        }
        textView.scrollRangeToVisible(range)
    }

    /// Shows a time, unless the user is typing another one.
    private func show(_ time: String, in field: NSTextField) {
        guard editedTimeField !== field else { return }
        displayedTimes[ObjectIdentifier(field)] = time
        if let editor = field.currentEditor() {
            if editor.string != time {
                editor.string = time
                editor.selectAll(nil)
            }
        } else if field.stringValue != time {
            field.stringValue = time
        }
    }

    // MARK: Actions

    @objc private func rowDoubleClicked(_ sender: Any?) {
        focusText()
    }

    @objc private func timeFieldCommitted(_ sender: NSTextField) {
        commit(timeField: sender)
    }

    private func commit(timeField field: NSTextField) {
        editedTimeField = nil
        // Only focused, not changed: setting the shown centiseconds would
        // round the line's time.
        guard field.stringValue != displayedTimes[ObjectIdentifier(field)] else { return }
        let accepted = field === startField ? viewModel.setStart(field.stringValue) : viewModel.setEnd(field.stringValue)
        if !accepted {
            NSSound.beep()
        }
        show(viewModel.activeLine.map { SubtitleTimeFormat.string(field === startField ? $0.start : $0.end) } ?? "", in: field)
    }
}

extension SubtitleEditorView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedRows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        // AppKit can request a row from a previous layout after the row count changes.
        guard displayedRows.indices.contains(row) else { return nil }
        let rowData = displayedRows[row]
        let identifier = tableColumn?.identifier ?? Column.text
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? SubtitleGridCellView)
            ?? SubtitleGridCellView(identifier: identifier)
        let overlapping = rowData.overlapsActiveLine
        let inEditBox = row == rowWithEditBox
        switch identifier {
        case Column.number:
            cell.configure(
                text: rowData.isPlaying ? "▶ \(rowData.number)" : "\(rowData.number)", role: .number, alignment: .right,
                isPlaying: rowData.isPlaying, isDoubtful: rowData.isDoubtful
            )
            cell.toolTip = rowData.confidenceSummary.isEmpty ? nil : rowData.confidenceSummary
        case Column.start:
            cell.configure(text: inEditBox ? "" : rowData.start, role: .time, alignment: .right, isOverlapping: overlapping)
        case Column.end:
            cell.configure(text: inEditBox ? "" : rowData.end, role: .time, alignment: .right, isOverlapping: overlapping)
        case Column.duration:
            cell.configure(text: rowData.duration, role: .time, alignment: .right)
        case Column.speed:
            cell.configure(text: rowData.charactersPerSecond, role: .time, alignment: .right, readingSpeedWarning: rowData.readingSpeedWarning)
        default:
            cell.configure(
                text: inEditBox || row == rowWithPreviewText ? "" : rowData.text,
                role: .text, alignment: .natural, isOverlapping: overlapping,
                original: !inEditBox && viewModel.showsSourceColumn ? (rowData.source.isEmpty ? "—" : rowData.source) : nil
            )
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingSelection else { return }
        if hasOpenedSpatialEditBox {
            hasOpenedSpatialEditBox = false
            updateSpatialRows()
        }
        let indices = Array(tableView.selectedRowIndexes)
        viewModel.select(indices)
        if indices.count == 1, let index = indices.first {
            onUserSelectedLine(index)
        }
    }
}

extension SubtitleEditorView: NSTextViewDelegate, NSTextFieldDelegate {
    func textDidChange(_ notification: Notification) {
        viewModel.setText(textView.string)
    }

    func textDidBeginEditing(_ notification: Notification) {
        viewModel.isEditingInEditBox = true
    }

    func textDidEndEditing(_ notification: Notification) {
        viewModel.isEditingInEditBox = false
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        viewModel.isEditingInEditBox = true
        editedTimeField = notification.object as? NSTextField
    }

    /// The marks as typed are the editor's checker's, in the subtitles'
    /// language, so they agree with Check Spelling. The system's own check
    /// skips Latin-script words in mostly Chinese or Japanese text; the
    /// editor's still marks them (see `SystemSpellChecker`).
    func textView(
        _ view: NSTextView, didCheckTextIn range: NSRange, types checkingTypes: NSTextCheckingTypes,
        options: [NSSpellChecker.OptionKey: Any] = [:], results: [NSTextCheckingResult], orthography: NSOrthography, wordCount: Int
    ) -> [NSTextCheckingResult] {
        guard checkingTypes & NSTextCheckingResult.CheckingType.spelling.rawValue != 0 else {
            return results
        }
        let text = view.string
        let misspellings = viewModel.misspelledWords(in: text)
            .map { NSRange($0, in: text) }
            .filter { $0.location >= range.location && NSMaxRange($0) <= NSMaxRange(range) }
            .map(NSTextCheckingResult.spellCheckingResult(range:))
        return results.filter { $0.resultType != .spelling } + misspellings
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            break
        // Tab moves between the fields: a tab character has no place in a subtitle.
        case #selector(NSResponder.insertTab(_:)):
            window?.selectNextKeyView(nil)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            window?.selectPreviousKeyView(nil)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            window?.makeFirstResponder(tableView)
            return true
        default:
            return false
        }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
            textView.insertText("\n", replacementRange: textView.selectedRange())
        } else {
            viewModel.advance()
        }
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        viewModel.isEditingInEditBox = false
        if let field = notification.object as? NSTextField, field === startField || field === endField {
            commit(timeField: field)
        }
    }
}
