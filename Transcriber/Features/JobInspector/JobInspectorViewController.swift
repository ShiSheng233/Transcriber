import AppKit
import TranscriberCore

/// The panel on the right: the next step for the selected file as its
/// main button, its details, the files it wrote, and commands for the selected lines.
/// With no file selected, the queue as a whole. Line commands go up the
/// responder chain like the menus', so they are enabled by the same rules.
final class JobInspectorViewController: NSViewController {
    private static let inset: CGFloat = 16
    private static let minimumWidth: CGFloat = 220

    private let queue: JobQueueViewModel
    private let editor: SubtitleEditorViewModel
    /// Asked whether a menu command can run now.
    var isCommandEnabled: (Selector) -> Bool = { _ in false }
    private var binder: ObservationBinder?
    private var nextStep: (() -> Void)?
    private var outputURLs: [URL] = []

    private let iconView = NSImageView()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var header = NSStackView(views: [iconView, nameLabel])
    private lazy var nextButton = button("", #selector(nextStepPressed(_:)))
    private let modelPopUp = NSPopUpButton(frame: .zero, pullsDown: true)
    private let factsStack = NSStackView()
    private let filesStack = NSStackView()
    private lazy var factsSection = section(String(localized: "Details"), [factsStack])
    private lazy var filesSection = section(String(localized: "Files"), [filesStack])
    private let linesTitle = NSTextField(labelWithString: "")
    private lazy var lineButtons = [
        commandButton(String(localized: "Retranscribe"), symbol: "waveform", #selector(SubtitleEditorCommands.retranscribeLines(_:))),
        commandButton(String(localized: "Retranslate"), symbol: "character.bubble", #selector(SubtitleEditorCommands.retranslateLines(_:))),
        commandButton(String(localized: "Proofread"), symbol: "text.magnifyingglass", #selector(SubtitleEditorCommands.proofreadLines(_:))),
    ]
    private lazy var linesSection = section(nil, [linesTitle] + lineButtons)

    init(queue: JobQueueViewModel, editor: SubtitleEditorViewModel) {
        self.queue = queue
        self.editor = editor
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("JobInspectorViewController is created in code")
    }

    override func loadView() {
        nameLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        nameLabel.maximumNumberOfLines = 3
        nameLabel.lineBreakMode = .byCharWrapping  // long file names have no spaces to break at
        nameLabel.isSelectable = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        nextButton.controlSize = .large
        nextButton.bezelColor = .controlAccentColor
        modelPopUp.menu?.delegate = self
        modelPopUp.setAccessibilityLabel(String(localized: "Model"))
        linesTitle.font = Self.sectionFont
        linesTitle.textColor = .secondaryLabelColor
        for stack in [factsStack, filesStack] {
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
        }

        header.spacing = 10
        let actions = section(nil, [nextButton, modelPopUp])
        actions.detachesHiddenViews = true
        let views = [header, actions, factsSection, filesSection, linesSection]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.detachesHiddenViews = true
        for view in [actions, factsSection, filesSection] {
            stack.setCustomSpacing(20, after: view)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Scrolls when the window is lower than its content.
        let document = InspectorDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scrollView = NSScrollView()
        scrollView.documentView = document
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        let clipView = scrollView.contentView
        NSLayoutConstraint.activate(views.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) } + [
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),
            document.topAnchor.constraint(equalTo: clipView.topAnchor),
            document.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: clipView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: Self.inset),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: Self.inset),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -Self.inset),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -Self.inset),
            scrollView.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumWidth),
        ])
        view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    // MARK: Rendering

    private func render() {
        if let job = queue.selectedJob, let row = queue.rows.first(where: { $0.id == job.id }) {
            render(job, row: row)
        } else {
            renderQueue()
        }
    }

    private func render(_ job: Job, row: JobQueueViewModel.Row) {
        let isEdited = queue.unsavedJobIDs.contains(job.id)
        let content = JobInspectorContent(
            job: job, isEdited: isEdited, isQueueRunning: queue.isRunning, canRetry: queue.canRetry(jobID: job.id),
            selectedModelID: queue.selectedModelID
        )
        header.isHidden = true  // the sidebar names the selected file
        renderNextStep(content.nextStep, of: job)
        modelPopUp.isHidden = queue.modelChange(for: job.id) == nil || job.status == .cancelled || row.outcome == .failed
        if !modelPopUp.isHidden { fillModelMenu() }

        renderFacts(content.facts)
        renderFiles(job.outputURLs.filter { $0.lastPathComponent != job.sourceURL.lastPathComponent })
        linesSection.isHidden = !editor.isEditable
        let count = editor.selection.count
        linesTitle.stringValue = switch count {
        case 0: String(localized: "Select lines to redo them")
        case 1: String(localized: "1 Selected Line")
        default: String(localized: "\(count) Selected Lines")
        }
        for button in lineButtons {
            button.isEnabled = button.action.map(isCommandEnabled) ?? false
        }
    }

    /// No file selected: what the whole queue can do next.
    private func renderQueue() {
        let jobs = queue.jobs
        header.isHidden = false
        iconView.image = NSImage(systemSymbolName: "tray.full", accessibilityDescription: nil)
        nameLabel.stringValue = String(localized: "Queue")
        if queue.isRunning {
            showNextButton(String(localized: "Stop")) { [queue] in queue.stopQueue() }
        } else if queue.canStart {
            showNextButton(String(localized: "Start")) { [queue] in queue.startQueue() }
        } else {
            nextButton.isHidden = true
        }
        modelPopUp.isHidden = true
        renderFacts([])
        renderFiles([])
        linesSection.isHidden = true
    }

    private func renderNextStep(_ step: JobInspectorContent.NextStep?, of job: Job) {
        switch step {
        case .start: showNextButton(String(localized: "Start")) { [queue] in queue.startQueue() }
        case .cancel: showNextButton(String(localized: "Cancel"), isProminent: false) { [queue] in queue.cancel(jobID: job.id) }
        case .retry: showNextButton(String(localized: "Try Again")) { [queue] in queue.retry(jobID: job.id) }
        case .save: showNextButton(String(localized: "Save Subtitles")) { Self.send(#selector(SubtitleEditorCommands.saveSubtitles(_:))) }
        case .showSubtitles:
            showNextButton(String(localized: "Show in Finder"), isProminent: false) { NSWorkspace.shared.activateFileViewerSelecting(job.outputURLs) }
        case nil: nextButton.isHidden = true
        }
    }

    private func showNextButton(_ title: String, isProminent: Bool = true, action: @escaping () -> Void) {
        nextButton.isHidden = false
        nextButton.title = title
        nextButton.bezelColor = isProminent ? .controlAccentColor : nil
        nextStep = action
    }

    private func renderFacts(_ facts: [JobInspectorContent.Fact]) {
        factsSection.isHidden = facts.isEmpty
        replaceRows(in: factsStack, with: facts.map { fact in
            let name = NSTextField(labelWithString: fact.name)
            name.textColor = .secondaryLabelColor
            name.setContentCompressionResistancePriority(.required, for: .horizontal)
            let value = NSTextField(labelWithString: fact.value)
            value.alignment = .right
            value.lineBreakMode = .byTruncatingMiddle
            value.toolTip = fact.value
            value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            value.setContentHuggingPriority(.defaultLow, for: .horizontal)
            for label in [name, value] { label.font = .systemFont(ofSize: NSFont.smallSystemFontSize) }
            let row = NSStackView(views: [name, value])
            row.distribution = .fill  // values line up at the trailing edge
            return row
        })
    }

    private func renderFiles(_ urls: [URL]) {
        filesSection.isHidden = urls.isEmpty
        guard urls != outputURLs else { return }
        outputURLs = urls
        replaceRows(in: filesStack, with: urls.enumerated().map { index, url in
            let button = NSButton(title: url.lastPathComponent, target: self, action: #selector(filePressed(_:)))
            button.tag = index
            button.isBordered = false
            button.contentTintColor = .linkColor
            button.alignment = .left
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.lineBreakMode = .byTruncatingMiddle
            button.toolTip = String(localized: "Show \(url.path) in Finder")
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return button
        })
    }

    private func replaceRows(in stack: NSStackView, with rows: [NSView]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for row in rows {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    // MARK: Building

    private static let sectionFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)

    private func section(_ title: String?, _ rows: [NSView]) -> NSStackView {
        var views = rows
        if let title {
            let label = NSTextField(labelWithString: title)
            label.font = Self.sectionFont
            label.textColor = .secondaryLabelColor
            views.insert(label, at: 0)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for view in views {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    /// Sends a menu command, with its shortcut in the tooltip.
    private func commandButton(_ title: String, symbol: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: nil, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.toolTip = SubtitleEditorMenu.toolTip(title, for: action)
        return button
    }

    // MARK: Actions

    private static func send(_ action: Selector) {
        NSApp.sendAction(action, to: nil, from: nil)
    }

    @objc private func nextStepPressed(_ sender: Any?) {
        nextStep?()
    }

    @objc private func filePressed(_ sender: NSButton) {
        if outputURLs.indices.contains(sender.tag) {
            NSWorkspace.shared.activateFileViewerSelecting([outputURLs[sender.tag]])
        }
    }

    @objc private func modelChosen(_ sender: NSMenuItem) {
        if let jobID = queue.selectedJobID, let modelID = sender.representedObject as? String {
            queue.changeModel(of: jobID, toModelWithID: modelID)
        }
    }
}

extension JobInspectorViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        fillModelMenu()
    }

    /// A pull-down's first item is its face; the installed models follow.
    private func fillModelMenu() {
        guard let menu = modelPopUp.menu, let jobID = queue.selectedJobID, let change = queue.modelChange(for: jobID) else { return }
        menu.removeAllItems()
        menu.addItem(withTitle: change == .switchModel ? String(localized: "Change Model") : String(localized: "Transcribe Again With"), action: nil, keyEquivalent: "")
        for choice in queue.modelChoices(for: jobID) {
            let item = NSMenuItem(title: choice.title, action: #selector(modelChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.modelID
            item.state = choice.isCurrent ? .on : .off
            menu.addItem(item)
        }
    }
}

/// Lays the panel out from the top.
private final class InspectorDocumentView: NSView {
    override var isFlipped: Bool { true }
}
