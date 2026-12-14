import AppKit
import TranscriberCore

/// Window > Activity: the full log, newest at the bottom. It follows new
/// entries while scrolled to the end; scrolling up to read stops that until
/// the end is reached again.
final class ActivityWindowController: NSWindowController {
    private let viewModel: ActivityViewModel
    private let textView: NSTextView
    private let emptyState = EmptyStateView(symbolName: "list.bullet.rectangle", title: "", message: "")
    private lazy var copyButton = NSButton(title: String(localized: "Copy All"), target: self, action: #selector(copyAll(_:)))
    private lazy var clearButton = NSButton(title: String(localized: "Clear"), target: self, action: #selector(clear(_:)))
    private let detailsCheckbox = NSButton(checkboxWithTitle: String(localized: "Show Details"), target: nil, action: nil)
    private var binder: ObservationBinder?
    private var displayedEntryIDs: [UUID] = []
    /// How close to the end still counts as at the end, in points.
    private static let endTolerance: CGFloat = 24

    init(viewModel: ActivityViewModel) {
        self.viewModel = viewModel
        // Let AppKit size the document to the clip view and grow it as lines wrap.
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else {
            preconditionFailure("Expected a scrollable text view")
        }
        self.textView = textView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Activity")
        window.setFrameAutosaveName("ActivityWindow")
        window.minSize = NSSize(width: 420, height: 240)
        super.init(window: window)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isHorizontallyResizable = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.textContainer?.widthTracksTextView = true

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        emptyState.translatesAutoresizingMaskIntoConstraints = false

        detailsCheckbox.target = self
        detailsCheckbox.action = #selector(toggleDetails(_:))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottomBar = NSStackView(views: [detailsCheckbox, spacer, clearButton, copyButton])
        bottomBar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)
        bottomBar.setHuggingPriority(.required, for: .vertical)
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(scrollView)
        content.addSubview(emptyState)
        content.addSubview(bottomBar)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: content.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: scrollView.topAnchor),
            emptyState.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            bottomBar.topAnchor.constraint(equalTo: scrollView.bottomAnchor),
            bottomBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        // Lay out the viewport before the first render replays any history.
        content.layoutSubtreeIfNeeded()
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ActivityWindowController is created in code")
    }

    private func render() {
        detailsCheckbox.state = viewModel.showsDetails ? .on : .off
        let entries = viewModel.visibleEntries
        clearButton.isEnabled = !viewModel.entries.isEmpty
        copyButton.isEnabled = !entries.isEmpty
        emptyState.isHidden = !entries.isEmpty
        if entries.isEmpty {
            if viewModel.entries.isEmpty {
                emptyState.update(
                    title: String(localized: "No Activity"),
                    message: String(localized: "Add files to the queue to see activity here.")
                )
            } else {
                emptyState.update(
                    title: String(localized: "Details Hidden"),
                    message: String(localized: "Turn on Show Details to see these entries.")
                )
            }
        }

        let isAppend = entries.lazy.map(\.id).starts(with: displayedEntryIDs)
        guard !isAppend || entries.count > displayedEntryIDs.count, let storage = textView.textStorage else {
            return
        }
        let selection = textView.selectedRange()
        let followsEnd = isScrolledToEnd
        storage.beginEditing()
        if !isAppend {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
            displayedEntryIDs.removeAll(keepingCapacity: true)
        }
        for entry in entries.dropFirst(displayedEntryIDs.count) {
            let separator = storage.length == 0 ? "" : "\n"
            storage.append(NSAttributedString(string: separator + viewModel.line(for: entry), attributes: attributes(for: entry.level)))
            displayedEntryIDs.append(entry.id)
        }
        storage.endEditing()
        if isAppend, selection.length > 0, textView.selectedRange() != selection {
            textView.setSelectedRange(selection)
        }
        if followsEnd {
            scrollToEnd()
        }
    }

    /// Measured from what is visible, before new text is added; a closed
    /// window or a log that fits counts as at the end.
    private var isScrolledToEnd: Bool {
        guard let window, window.isVisible else { return true }
        return textView.visibleRect.maxY >= textView.bounds.maxY - Self.endTolerance
    }

    private func scrollToEnd() {
        guard let length = textView.textStorage?.length, length > 0 else { return }
        textView.scrollRangeToVisible(NSRange(location: length, length: 0))
    }

    /// Opens at the newest entries.
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.contentView?.layoutSubtreeIfNeeded()
        scrollToEnd()
    }

    private func attributes(for level: LogEntry.Level) -> [NSAttributedString.Key: Any] {
        let color: NSColor = switch level {
        case .info: .labelColor
        case .detail: .secondaryLabelColor
        case .warning: .systemOrange
        case .error: .systemRed
        }
        return [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: color]
    }

    @objc private func toggleDetails(_ sender: NSButton) {
        viewModel.setShowsDetails(sender.state == .on)
    }

    @objc private func copyAll(_ sender: Any?) {
        let text = textView.string
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func clear(_ sender: Any?) {
        viewModel.clear()
    }
}
