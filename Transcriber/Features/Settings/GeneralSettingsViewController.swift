import AppKit
import JobQueue

final class GeneralSettingsViewController: SettingsPaneViewController {
    /// Doubling stops: the slider moves by index, one tick per choice.
    private static let concurrencyChoices = [1, 2, 4, 8, 16, 32]
    /// Wide enough for "32" so the slider doesn't shift as the value changes.
    private static let concurrencyLabelWidth: CGFloat = 24

    private let parallelFilesSwitch = NSSwitch()
    private let enhanceAudioSwitch = NSSwitch()
    private lazy var backendPopUp = SettingsForm.popUp(
        EngineSettings.Backend.allCases.map(\.displayName),
        target: self, action: #selector(backendChanged(_:))
    )
    private lazy var concurrencySlider: NSSlider = {
        let slider = NSSlider(
            value: 0,
            minValue: 0,
            maxValue: Double(Self.concurrencyChoices.count - 1),
            target: self, action: #selector(concurrencyChanged(_:))
        )
        slider.numberOfTickMarks = Self.concurrencyChoices.count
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
        enhanceAudioSwitch.target = self
        enhanceAudioSwitch.action = #selector(enhanceAudioChanged(_:))

        return SettingsForm.page([
            SettingsForm.section(String(localized: "Performance"), rows: [
                SettingsForm.row(String(localized: "Engine"), control: backendPopUp),
                SettingsForm.row(String(localized: "Chunks at once"), control: concurrencyControl),
                SettingsForm.row(
                    String(localized: "Transcribe two files at once"),
                    description: String(localized: "Files using the same Whisper model share the chunk limit. Requires at least two chunks and uses more memory."),
                    control: parallelFilesSwitch
                ),
            ], footer: String(localized: "Qwen3-ASR and Cohere Transcribe 2 always use MLX.")),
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
        enhanceAudioSwitch.state = settings.enhanceAudioForVAD ? .on : .off
        backendPopUp.selectItem(at: EngineSettings.Backend.allCases.firstIndex(of: settings.backend) ?? 0)
        // A stored count between stops shows at the nearest stop below it.
        let index = Self.concurrencyChoices.lastIndex { $0 <= settings.concurrentChunkCount } ?? 0
        concurrencySlider.integerValue = index
        concurrencyLabel.integerValue = Self.concurrencyChoices[index]
    }

    @objc private func backendChanged(_ sender: NSPopUpButton) {
        let choices = EngineSettings.Backend.allCases
        guard choices.indices.contains(sender.indexOfSelectedItem) else {
            return
        }
        viewModel.setEngine(choices[sender.indexOfSelectedItem])
    }

    @objc private func concurrencyChanged(_ sender: NSSlider) {
        let count = Self.concurrencyChoices[sender.integerValue]
        concurrencyLabel.integerValue = count
        viewModel.setConcurrentChunkCount(count)
    }

    @objc private func parallelFilesChanged(_ sender: NSSwitch) {
        viewModel.setTranscribesFilesInParallel(sender.state == .on)
    }

    @objc private func enhanceAudioChanged(_ sender: NSSwitch) {
        viewModel.setEnhanceAudioForVAD(sender.state == .on)
    }
}
