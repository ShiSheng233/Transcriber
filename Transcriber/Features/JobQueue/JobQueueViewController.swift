import AppKit

/// The list of queued files. Accepts dropped files and folders.
final class JobQueueViewController: NSViewController {
    private let viewModel: JobQueueViewModel
    private let statusBar: ActivityStatusBar
    private let tableView = JobListTableView()
    private let emptyState = EmptyStateView(
        symbolName: "waveform.badge.plus",
        title: String(localized: "No Files"),
        message: ""  // the pane beside it says what to add
    )
    private var binder: ObservationBinder?
    private var displayedRows: [JobQueueViewModel.Row] = []
    private var displayedAnnotations: [UUID: JobCellView.Annotation] = [:]
    /// The selection is being set from the view model, not by the user.
    private var isApplyingSelection = false
    /// "Recognition Model" or "Transcribe Again With", filled when the menu opens.
    private let modelMenuItem = NSMenuItem(title: String(localized: "Recognition Model"), action: nil, keyEquivalent: "")

    init(viewModel: JobQueueViewModel, activityViewModel: ActivityViewModel, showActivity: @escaping () -> Void) {
        self.viewModel = viewModel
        statusBar = ActivityStatusBar(viewModel: activityViewModel, showLog: showActivity)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("JobQueueViewController is created in code")
    }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Job"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 46
        tableView.style = .sourceList
        tableView.dataSource = self
        tableView.delegate = self
        tableView.menu = makeContextMenu()
        tableView.setAccessibilityLabel(String(localized: "Files"))
        tableView.onDelete = { [weak self] in
            guard let self, displayedRows.indices.contains(tableView.selectedRow) else { return }
            remove(displayedRows[tableView.selectedRow])
        }

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyState.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        let container = FileDropView()
        container.onDrop = { [viewModel] urls in viewModel.addFiles(urls) }
        container.addSubview(scrollView)
        container.addSubview(emptyState)
        container.addSubview(statusBar)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: container.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            emptyState.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    private func render() {
        let rows = viewModel.rows
        let selectedID = viewModel.selectedJobID
        emptyState.isHidden = !rows.isEmpty
        let annotations = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, annotation(for: $0.id)) })
        let isUnchanged = rows == displayedRows && annotations == displayedAnnotations
        let sameJobs = rows.map(\.id) == displayedRows.map(\.id)
        displayedRows = rows
        displayedAnnotations = annotations
        // The view model's selection wins: it also changes on its own, when a
        // file is opened or removed, or its other mode is shown.
        isApplyingSelection = true
        defer {
            let selection = IndexSet(rows.indices.filter { rows[$0].id == selectedID })
            if tableView.selectedRowIndexes != selection {
                tableView.selectRowIndexes(selection, byExtendingSelection: false)
                if let index = selection.first {
                    tableView.scrollRowToVisible(index)
                }
            }
            isApplyingSelection = false
        }
        if isUnchanged {
            return
        }
        if sameJobs {
            // Only statuses changed: refresh cells in place to keep selection and scrolling.
            for (index, row) in rows.enumerated() {
                (tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? JobCellView)?.configure(with: row, annotation: annotations[row.id] ?? .init())
            }
        } else {
            tableView.reloadData()
        }
    }

    private func annotation(for jobID: UUID) -> JobCellView.Annotation {
        let activity: String? = if viewModel.retranscribingJobIDs.contains(jobID) {
            String(localized: "Transcribing lines again…")
        } else if viewModel.retranslatingJobIDs.contains(jobID) {
            String(localized: "Asking the language model…")
        } else {
            nil
        }
        return JobCellView.Annotation(isEdited: viewModel.unsavedJobIDs.contains(jobID), activity: activity)
    }

    /// Asks first when edits would be lost; anything else can be added again.
    private func remove(_ row: JobQueueViewModel.Row) {
        guard viewModel.unsavedJobIDs.contains(row.id), let window = view.window else {
            viewModel.remove(jobID: row.id)
            return
        }
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Save the changes to “\(row.fileName)” before removing it?")
        alert.informativeText = String(localized: "Your edits are lost if you don't save them.")
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Don't Save")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self, viewModel] response in
            switch response {
            case .alertFirstButtonReturn:
                Task {
                    do {
                        try await viewModel.saveSubtitles(of: row.id)
                        viewModel.remove(jobID: row.id)
                    } catch {
                        if let window = self?.view.window {
                            NSAlert(error: error).beginSheetModal(for: window) { _ in }
                        }
                    }
                }
            case .alertThirdButtonReturn:
                viewModel.remove(jobID: row.id)
            default:
                break
            }
        }
    }

    // MARK: Context menu

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Show Subtitles in Finder"), action: #selector(showOutputsInFinder(_:)), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "Show Source in Finder"), action: #selector(showSourceInFinder(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        modelMenuItem.submenu = NSMenu()
        menu.addItem(modelMenuItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Try Again"), action: #selector(retryJob(_:)), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "Cancel"), action: #selector(cancelJob(_:)), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "Remove from List"), action: #selector(removeJob(_:)), keyEquivalent: "")
        menu.delegate = self
        return menu
    }

    /// One item per installed model, the job's own checked.
    private func updateModelMenu() {
        guard let submenu = modelMenuItem.submenu else { return }
        submenu.removeAllItems()
        guard let row = clickedJob?.row, let change = viewModel.modelChange(for: row.id) else {
            modelMenuItem.title = String(localized: "Recognition Model")
            modelMenuItem.isEnabled = false
            return
        }
        modelMenuItem.title = change == .switchModel
            ? String(localized: "Recognition Model")
            : String(localized: "Transcribe Again With")
        modelMenuItem.isEnabled = true
        for choice in viewModel.modelChoices(for: row.id) {
            let item = NSMenuItem(title: choice.title, action: #selector(modelChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.modelID
            item.state = choice.isCurrent ? .on : .off
            submenu.addItem(item)
        }
    }

    @objc private func modelChosen(_ sender: NSMenuItem) {
        if let row = clickedJob?.row, let modelID = sender.representedObject as? String {
            viewModel.changeModel(of: row.id, toModelWithID: modelID)
        }
    }

    private var clickedJob: (row: JobQueueViewModel.Row, index: Int)? {
        let index = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard displayedRows.indices.contains(index) else {
            return nil
        }
        return (displayedRows[index], index)
    }

    @objc private func showOutputsInFinder(_ sender: Any?) {
        if let row = clickedJob?.row {
            NSWorkspace.shared.activateFileViewerSelecting(row.outputURLs)
        }
    }

    @objc private func showSourceInFinder(_ sender: Any?) {
        if let row = clickedJob?.row {
            NSWorkspace.shared.activateFileViewerSelecting([row.sourceURL])
        }
    }

    @objc private func cancelJob(_ sender: Any?) {
        if let row = clickedJob?.row {
            viewModel.cancel(jobID: row.id)
        }
    }

    @objc private func retryJob(_ sender: Any?) {
        if let row = clickedJob?.row {
            viewModel.retry(jobID: row.id)
        }
    }

    @objc private func removeJob(_ sender: Any?) {
        if let row = clickedJob?.row {
            remove(row)
        }
    }
}

extension JobQueueViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        updateModelMenu()
    }
}

extension JobQueueViewController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let row = clickedJob?.row else {
            return false
        }
        switch menuItem.action {
        case #selector(showOutputsInFinder(_:)): return !row.outputURLs.isEmpty
        case #selector(cancelJob(_:)): return row.canCancel
        case #selector(retryJob(_:)): return viewModel.canRetry(jobID: row.id)
        case #selector(modelChosen(_:)): return viewModel.modelChange(for: row.id) != nil
        default: return true
        }
    }
}

extension JobQueueViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedRows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: JobCellView.identifier, owner: self) as? JobCellView ?? JobCellView()
        cell.configure(with: displayedRows[row], annotation: displayedAnnotations[displayedRows[row].id] ?? .init())
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingSelection else { return }
        let index = tableView.selectedRow
        viewModel.select(jobID: displayedRows.indices.contains(index) ? displayedRows[index].id : nil)
    }

}
