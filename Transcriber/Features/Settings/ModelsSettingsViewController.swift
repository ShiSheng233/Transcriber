import AppKit

final class ModelsSettingsViewController: SettingsPaneViewController {
    private let folderPath = SettingsForm.pathView()
    private let downloadSection = NSStackView()
    private let statusStack = NSStackView()
    private lazy var chooseButton = NSButton(title: String(localized: "Change…"), target: self, action: #selector(chooseFolder(_:)))
    private var downloadRows: [DownloadRow] = []
    private lazy var cohereLanguage = SettingsForm.popUp(
        SettingsViewModel.cohereLanguages.map(\.title), target: self, action: #selector(cohereLanguageChanged(_:))
    )
    private let cohereVAD = NSSwitch()

    override func makeForm() -> NSView {
        let revealButton = NSButton(title: String(localized: "Show in Finder"), target: self, action: #selector(revealFolder(_:)))
        let folderControls = NSStackView(views: [folderPath, revealButton, chooseButton])

        cohereVAD.target = self
        cohereVAD.action = #selector(cohereVADChanged(_:))

        downloadSection.orientation = .vertical
        downloadSection.alignment = .leading
        statusStack.orientation = .vertical
        statusStack.alignment = .leading
        statusStack.spacing = 0

        return SettingsForm.page([
            downloadSection,
            SettingsForm.section(String(localized: "Models Folder"), rows: [
                SettingsForm.row(control: folderControls),
            ], footer: String(localized: "One folder per model, each with a model.json. Models that use speech detection also need vad/.")),
            SettingsForm.section(String(localized: "Recognition Options"), rows: [
                SettingsForm.row(String(localized: "Spoken language"), control: cohereLanguage),
                SettingsForm.row(String(localized: "Detect speech first"), description: String(localized: "With the ASMR voice activity model"), control: cohereVAD),
            ], footer: String(localized: "Model Default uses the language in model.json. Without speech detection all audio is processed; words are aligned either way. Changes apply when you add files or switch a job to Cohere.")),
            SettingsForm.section(String(localized: "Installed Models"), rows: [statusStack]),
        ])
    }

    override func render() {
        let activeDownload = viewModel.activeModelDownloadID
        chooseButton.isEnabled = activeDownload == nil
        renderDownloads(canStart: activeDownload == nil)
        folderPath.url = viewModel.settings.modelsDirectory
        let selected = viewModel.settings.cohereLanguage
        cohereLanguage.selectItem(at: SettingsViewModel.cohereLanguages.firstIndex { $0.choice == selected } ?? 0)
        cohereVAD.state = viewModel.settings.cohereVADEnabled ? .on : .off
        statusStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let statuses = viewModel.hasNoModels
            ? [SettingsViewModel.ModelStatus(title: String(localized: "No models"), detail: String(localized: "This folder has no model.json files"), isReady: false)] + viewModel.modelStatuses
            : viewModel.modelStatuses
        for (index, status) in statuses.enumerated() {
            let detail = status.diskSizeBytes.map { "\(Self.fileSize($0)), \(status.detail)" } ?? status.detail
            let row = SettingsForm.row(status.title, description: detail, control: Self.statusIcon(isPresent: status.isReady))
            statusStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: statusStack.widthAnchor).isActive = true
            if index > 0 {
                SettingsForm.addDivider(above: row)
            }
        }
    }

    private func renderDownloads(canStart: Bool) {
        let downloads = viewModel.downloadableModels.compactMap { model -> (model: DownloadableModel, state: SettingsViewModel.DownloadState)? in
            let state = viewModel.downloadState(for: model)
            if case .installed = state { return nil }
            return (model, state)
        }
        downloadSection.isHidden = downloads.isEmpty
        if downloadRows.map(\.model.id) != downloads.map(\.model.id) {
            downloadSection.arrangedSubviews.forEach { $0.removeFromSuperview() }
            downloadRows = downloads.map {
                DownloadRow(model: $0.model, target: self, action: #selector(modelDownloadClicked(_:)))
            }
            if !downloadRows.isEmpty {
                let section = SettingsForm.section(String(localized: "Download Models"), rows: downloadRows.map(\.view))
                downloadSection.addArrangedSubview(section)
                section.widthAnchor.constraint(equalTo: downloadSection.widthAnchor).isActive = true
            }
        }
        for (row, download) in zip(downloadRows, downloads) {
            row.render(download.state, canStart: canStart)
        }
    }

    private static func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private final class DownloadRow {
        let model: DownloadableModel
        let view: NSView
        private let details = NSTextField(wrappingLabelWithString: "")
        private let button: NSButton
        private let progress = NSProgressIndicator()

        init(model: DownloadableModel, target: AnyObject, action: Selector) {
            self.model = model
            button = NSButton(title: String(localized: "Download"), target: target, action: action)
            button.identifier = NSUserInterfaceItemIdentifier(model.id)
            details.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            details.textColor = .secondaryLabelColor
            details.preferredMaxLayoutWidth = 338
            progress.style = .bar
            progress.controlSize = .small
            progress.isIndeterminate = false
            progress.maxValue = 1
            progress.widthAnchor.constraint(equalToConstant: 88).isActive = true
            let controls = NSStackView(views: [progress, button])
            controls.orientation = .vertical
            controls.alignment = .trailing
            controls.spacing = 4
            view = SettingsForm.row(model.title, descriptionLabel: details, control: controls)
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        }

        func render(_ state: SettingsViewModel.DownloadState, canStart: Bool) {
            let size = fileSize(model.downloadBytes)
            let status: String
            progress.isHidden = true
            button.isEnabled = canStart
            details.textColor = .secondaryLabelColor
            switch state {
            case .available:
                status = String(localized: "\(model.summary), \(size)")
                button.title = String(localized: "Download")
            case .downloading(let update):
                progress.isHidden = false
                progress.doubleValue = Double(update.downloadedBytes) / Double(update.totalBytes)
                let received = fileSize(update.downloadedBytes)
                status = update.downloadedBytes == 0
                    ? String(localized: "Starting \(size) download…")
                    : String(localized: "Downloading \(received) of \(size)…")
                button.title = String(localized: "Cancel")
                button.isEnabled = true
            case .installed:
                return
            case .failed(let message):
                status = message
                details.textColor = .systemRed
                button.title = String(localized: "Retry")
            }
            details.stringValue = status
        }
    }

    @objc private func modelDownloadClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if viewModel.activeModelDownloadID == id {
            viewModel.cancelModelDownload(id: id)
        } else {
            viewModel.downloadModel(id: id)
        }
    }

    private static func statusIcon(isPresent: Bool) -> NSView {
        let symbol = isPresent ? "checkmark.circle.fill" : "xmark.circle.fill"
        let description = isPresent ? String(localized: "Found") : String(localized: "Missing")
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        let imageView = NSImageView(image: image ?? NSImage())
        imageView.contentTintColor = isPresent ? .systemGreen : .systemRed
        imageView.toolTip = description
        return imageView
    }

    @objc private func cohereLanguageChanged(_ sender: NSPopUpButton) {
        let languages = SettingsViewModel.cohereLanguages
        guard languages.indices.contains(sender.indexOfSelectedItem) else { return }
        viewModel.setCohereLanguage(languages[sender.indexOfSelectedItem].choice)
    }

    @objc private func cohereVADChanged(_ sender: NSSwitch) {
        viewModel.setCohereVADEnabled(sender.state == .on)
    }

    @objc private func chooseFolder(_ sender: Any?) {
        guard let window = view.window else {
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the folder that holds the model folders.")
        panel.directoryURL = viewModel.settings.modelsDirectory
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.viewModel.setModelsDirectory(url)
            }
        }
    }

    @objc private func revealFolder(_ sender: Any?) {
        let folder = viewModel.settings.modelsDirectory
        // The default folder does not exist until someone needs it: this is
        // where the user goes to put the first model in.
        if folder == AppSettings.defaults.modelsDirectory {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if !NSWorkspace.shared.open(folder) {
            NSSound.beep()
        }
    }
}
