import AppKit

final class GeneralSettingsViewController: SettingsPaneViewController {
    private static let concurrencyLabelWidth: CGFloat = 24

    private let parallelFilesSwitch = NSSwitch()
    private let retryCollapsedChunksSwitch = NSSwitch()
    private let enhanceAudioSwitch = NSSwitch()
    private lazy var concurrencySlider: NSSlider = {
        let range = AppSettings.concurrentChunkRange
        let slider = NSSlider(
            value: Double(AppSettings.defaults.concurrentChunkCount),
            minValue: Double(range.lowerBound),
            maxValue: Double(range.upperBound),
            target: self, action: #selector(concurrencyChanged(_:))
        )
        slider.numberOfTickMarks = range.count
        slider.allowsTickMarkValuesOnly = true
        slider.isContinuous = true
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }()
    private let concurrencyLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: concurrencyLabelWidth).isActive = true
        return label
    }()

    override func makeForm() -> NSView {
        let concurrencyControl = NSStackView(views: [concurrencySlider, concurrencyLabel])
        concurrencyControl.orientation = .horizontal
        concurrencyControl.spacing = 8
        concurrencyControl.widthAnchor.constraint(equalToConstant: SettingsForm.fieldWidth).isActive = true

        parallelFilesSwitch.target = self
        parallelFilesSwitch.action = #selector(parallelFilesChanged(_:))
        retryCollapsedChunksSwitch.target = self
        retryCollapsedChunksSwitch.action = #selector(retryCollapsedChunksChanged(_:))
        enhanceAudioSwitch.target = self
        enhanceAudioSwitch.action = #selector(enhanceAudioChanged(_:))

        return SettingsForm.page([
            SettingsForm.section(String(localized: "Whisper"), rows: [
                SettingsForm.row(String(localized: "Chunks at once"), control: concurrencyControl),
                SettingsForm.row(
                    String(localized: "Transcribe two files at once"),
                    description: String(localized: "Files using the same Whisper model share the chunk limit. Requires at least two chunks and uses more memory."),
                    control: parallelFilesSwitch
                ),
                SettingsForm.row(
                    String(localized: "Retry missing or poorly timed subtitles"),
                    description: String(localized: "Whisper models with timestamps retry affected chunks once in shorter segments. The new subtitles are kept only if timing or coverage improves."),
                    control: retryCollapsedChunksSwitch
                ),
            ]),
            SettingsForm.section(String(localized: "Speech Detection"), rows: [
                SettingsForm.row(
                    String(localized: "Enhance audio for speech detection"),
                    description: String(localized: "Helps find quiet speech in noise. Recognition uses raw audio."),
                    control: enhanceAudioSwitch
                ),
            ]),
        ])
    }

    override func render() {
        let settings = viewModel.settings
        parallelFilesSwitch.isEnabled = settings.concurrentChunkCount > 1
        parallelFilesSwitch.state = settings.transcribesFilesInParallel && parallelFilesSwitch.isEnabled ? .on : .off
        retryCollapsedChunksSwitch.state = settings.retryCollapsedChunks ? .on : .off
        enhanceAudioSwitch.state = settings.enhanceAudioForVAD ? .on : .off
        concurrencySlider.integerValue = settings.concurrentChunkCount
        concurrencyLabel.integerValue = settings.concurrentChunkCount
    }

    @objc private func concurrencyChanged(_ sender: NSSlider) {
        let count = sender.integerValue
        concurrencyLabel.integerValue = count
        viewModel.setConcurrentChunkCount(count)
    }

    @objc private func parallelFilesChanged(_ sender: NSSwitch) {
        viewModel.setTranscribesFilesInParallel(sender.state == .on)
    }

    @objc private func retryCollapsedChunksChanged(_ sender: NSSwitch) {
        viewModel.setRetryCollapsedChunks(sender.state == .on)
    }

    @objc private func enhanceAudioChanged(_ sender: NSSwitch) {
        viewModel.setEnhanceAudioForVAD(sender.state == .on)
    }
}
