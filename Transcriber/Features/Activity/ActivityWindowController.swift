import AppKit
import TranscriberCore

/// Window > Activity: what is running now, and under it the log, grouped by
/// file with the newest at the bottom. The toolbar narrows it to the main
/// steps or to problems, and searches it. The log follows new entries while
/// it is scrolled to the end; scrolling up to read stops that, and a button
/// leads back to the latest.
final class ActivityWindowController: NSWindowController {
    private enum ItemID {
        static let scope = NSToolbarItem.Identifier("scope")
        static let copy = NSToolbarItem.Identifier("copy")
        static let clear = NSToolbarItem.Identifier("clear")
        static let search = NSToolbarItem.Identifier("search")
    }

    /// How close to the end still counts as at the end, in points.
    private static let endTolerance: CGFloat = 24
    private static let headerHeight: CGFloat = 26
    private static let contentSize = NSSize(width: 720, height: 480)
    private static let headerIdentifier = NSUserInterfaceItemIdentifier("ActivityHeader")

    private let viewModel: ActivityViewModel
    private let progressView = ActivityProgressView()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyState = EmptyStateView(symbolName: "list.bullet.rectangle", title: "", message: "")
    private lazy var latestButton: NSButton = {
        let button = NSButton(
            title: String(localized: "Latest"),
            image: NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil) ?? NSImage(),
            target: self, action: #selector(showLatest(_:))
        )
        button.imagePosition = .imageLeading
        button.toolTip = String(localized: "Scroll to the newest entry")
        if #available(macOS 26.0, *) {
            button.bezelStyle = .glass  // floats over the log
            button.borderShape = .capsule
        }
        button.isHidden = true
        return button
    }()
    private lazy var scopeControl = NSSegmentedControl(
        labels: ActivityViewModel.Scope.allCases.map(\.title), trackingMode: .selectOne, target: self, action: #selector(scopeChanged(_:))
    )
    private lazy var searchItem: NSSearchToolbarItem = {
        let item = NSSearchToolbarItem(itemIdentifier: ItemID.search)
        item.searchField.placeholderString = String(localized: "Search Activity")
        item.searchField.target = self
        item.searchField.action = #selector(searchChanged(_:))
        return item
    }()
    private var binder: ObservationBinder?
    private var displayedItems: [ActivityViewModel.LogItem] = []

    init(viewModel: ActivityViewModel) {
        self.viewModel = viewModel
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Activity")
        window.toolbarStyle = .unified
        super.init(window: window)

        let content = buildContent()
        window.contentView = content
        window.minSize = NSSize(width: 520, height: 300)
        window.placeWithAutosavedFrame(named: "ActivityWindow")
        let toolbar = NSToolbar(identifier: "ActivityToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        // Lay out the viewport before the first render replays any history.
        content.layoutSubtreeIfNeeded()
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ActivityWindowController is created in code")
    }

    private func buildContent() -> NSView {
        let column = NSTableColumn(identifier: ActivityEntryCellView.identifier)
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .inset
        tableView.usesAutomaticRowHeights = true
        tableView.intercellSpacing = .zero
        tableView.allowsMultipleSelection = true
        tableView.allowsTypeSelect = false
        tableView.floatsGroupRows = true  // the file stays named while its entries scroll
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(String(localized: "Activity log"))
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Copy"), action: #selector(copy(_:)), keyEquivalent: "")
        tableView.menu = menu

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let stack = NSStackView(views: [progressView, scrollView])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.distribution = .fill
        stack.detachesHiddenViews = true
        progressView.isHidden = true
        progressView.setContentHuggingPriority(.required, for: .vertical)
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)

        let content = NSView()
        for view in [stack, emptyState, latestButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            progressView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            emptyState.topAnchor.constraint(equalTo: scrollView.topAnchor),
            emptyState.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            latestButton.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            latestButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        return content
    }

    // MARK: Rendering

    private func render() {
        renderProgress()
        scopeControl.selectedSegment = ActivityViewModel.Scope.allCases.firstIndex(of: viewModel.scope) ?? 0
        window?.subtitle = viewModel.logSummary
        let items = viewModel.logItems
        renderEmptyState(isEmpty: items.isEmpty)
        renderItems(items)
        window?.toolbar?.validateVisibleItems()
    }

    private func renderProgress() {
        progressView.isHidden = !viewModel.isBusy
        guard viewModel.isBusy else {
            progressView.stop()
            return
        }
        let detail = [viewModel.queuePositionText, viewModel.progressDetailText].compactMap { $0 }.joined(separator: " · ")
        progressView.show(
            step: viewModel.stepText ?? "", file: viewModel.runningFileName ?? "", detail: detail, fraction: viewModel.fractionCompleted
        )
    }

    private func renderEmptyState(isEmpty: Bool) {
        emptyState.isHidden = !isEmpty
        guard isEmpty else { return }
        if viewModel.entries.isEmpty {
            emptyState.update(
                symbolName: "list.bullet.rectangle",
                title: String(localized: "No Activity"),
                message: String(localized: "Each step of transcribing and translating is listed here.")
            )
        } else if !viewModel.searchText.isEmpty {
            emptyState.update(
                symbolName: "magnifyingglass",
                title: String(localized: "No Results"),
                message: String(localized: "Nothing here matches “\(viewModel.searchText)”.")
            )
        } else {
            emptyState.update(
                symbolName: "checkmark.circle",
                title: viewModel.scope == .issues ? String(localized: "No Issues") : String(localized: "No Main Steps"),
                message: String(localized: "Choose All to see every entry.")
            )
        }
    }

    /// New entries are added at the end, keeping the selection and the
    /// position; only another filter or a cleared log reloads the table.
    private func renderItems(_ items: [ActivityViewModel.LogItem]) {
        guard items != displayedItems else { return }
        let followsEnd = isScrolledToEnd
        let oldCount = displayedItems.count
        let isAppend = items.count > oldCount && items.starts(with: displayedItems)
        displayedItems = items
        if isAppend {
            tableView.insertRows(at: IndexSet(oldCount..<items.count), withAnimation: [])
        } else {
            tableView.reloadData()
        }
        if followsEnd || !isAppend {
            scrollToEnd()
        }
        updateLatestButton()
    }

    /// Measured from what is visible, before new rows are added; a closed
    /// window or a log that fits counts as at the end.
    private var isScrolledToEnd: Bool {
        guard let window, window.isVisible else { return true }
        return tableView.visibleRect.maxY >= tableView.bounds.maxY - Self.endTolerance
    }

    private func scrollToEnd() {
        guard !displayedItems.isEmpty else { return }
        // Twice: showing the last rows replaces their estimated heights.
        tableView.scrollRowToVisible(displayedItems.count - 1)
        tableView.layoutSubtreeIfNeeded()
        tableView.scrollRowToVisible(displayedItems.count - 1)
    }

    private func updateLatestButton() {
        latestButton.isHidden = displayedItems.isEmpty || isScrolledToEnd
    }

    /// Opens at the newest entries.
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.contentView?.layoutSubtreeIfNeeded()
        scrollToEnd()
        updateLatestButton()
    }

    // MARK: Actions

    @objc private func scrolled(_ notification: Notification) {
        updateLatestButton()
    }

    @objc private func showLatest(_ sender: Any?) {
        scrollToEnd()
        updateLatestButton()
    }

    @objc private func scopeChanged(_ sender: NSSegmentedControl) {
        viewModel.setScope(ActivityViewModel.Scope.allCases[sender.selectedSegment])
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        viewModel.search(sender.stringValue)
    }

    /// ⌘F, the editor's Find, searches the log while this window is in front.
    @objc func showFindReplace(_ sender: Any?) {
        searchItem.beginSearchInteraction()
    }

    /// The selected entries, or the clicked one when it is not selected.
    @objc func copy(_ sender: Any?) {
        copyToPasteboard(rowsToCopy.compactMap { displayedItems[$0].entry })
    }

    @objc private func copyAll(_ sender: Any?) {
        copyToPasteboard(displayedItems.compactMap(\.entry))
    }

    private var rowsToCopy: IndexSet {
        let clicked = tableView.clickedRow
        let isClickOutside = clicked >= 0 && !tableView.selectedRowIndexes.contains(clicked)
        return (isClickOutside ? [clicked] : tableView.selectedRowIndexes).filteredIndexSet(includeInteger: displayedItems.indices.contains)
    }

    private func copyToPasteboard(_ entries: [LogEntry]) {
        guard !entries.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entries.map(viewModel.line(for:)).joined(separator: "\n"), forType: .string)
    }

    @objc private func clear(_ sender: Any?) {
        viewModel.clear()
    }
}

extension ActivityWindowController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(copy(_:)) ? !rowsToCopy.isEmpty : true
    }
}

extension ActivityWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedItems.count
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        displayedItems.indices.contains(row) && displayedItems[row].entry == nil
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        displayedItems[row].entry != nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayedItems.indices.contains(row) else { return nil }
        switch displayedItems[row] {
        case .file(_, let name):
            let cell = tableView.makeView(withIdentifier: Self.headerIdentifier, owner: nil) as? NSTableCellView ?? makeHeaderCell()
            cell.textField?.stringValue = name
            cell.textField?.toolTip = name
            return cell
        case .entry(let entry):
            let cell = tableView.makeView(withIdentifier: ActivityEntryCellView.identifier, owner: nil) as? ActivityEntryCellView
                ?? ActivityEntryCellView()
            cell.configure(with: entry, message: viewModel.message(of: entry), time: viewModel.time(of: entry))
            return cell
        }
    }

    private func makeHeaderCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.headerIdentifier
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            cell.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

extension ActivityWindowController: NSToolbarDelegate, NSToolbarItemValidation {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, ItemID.scope, .space, ItemID.copy, ItemID.clear, .space, ItemID.search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case ItemID.search:
            return searchItem
        case ItemID.scope:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = String(localized: "Show")
            item.view = scopeControl
            return item
        case ItemID.copy:
            return button(itemIdentifier, String(localized: "Copy All"), symbol: "doc.on.doc", action: #selector(copyAll(_:)))
        case ItemID.clear:
            return button(itemIdentifier, String(localized: "Clear"), symbol: "trash", action: #selector(clear(_:)))
        default:
            return nil
        }
    }

    private func button(_ identifier: NSToolbarItem.Identifier, _ label: String, symbol: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.isBordered = true
        item.target = self
        item.action = action
        return item
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case ItemID.copy: !displayedItems.isEmpty
        case ItemID.clear: !viewModel.entries.isEmpty
        default: true
        }
    }
}
