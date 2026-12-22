import AppKit

/// What is running now, above the log: the step and file, how far it is and
/// about how long it still takes. The window hides it when nothing runs.
final class ActivityProgressView: NSView {
    private let stepLabel = NSTextField(labelWithString: "")
    private let fileLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()

    override init(frame: NSRect) {
        super.init(frame: frame)
        stepLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        stepLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        fileLabel.textColor = .secondaryLabelColor
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fileLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detailLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        progressBar.style = .bar
        progressBar.controlSize = .small
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.setAccessibilityLabel(String(localized: "Progress"))

        let labels = NSStackView(views: [stepLabel, fileLabel, detailLabel])
        labels.spacing = 8
        labels.distribution = .fill
        labels.alignment = .firstBaseline
        let separator = NSBox()
        separator.boxType = .separator
        for view in [labels, progressBar, separator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            labels.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            labels.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            progressBar.topAnchor.constraint(equalTo: labels.bottomAnchor, constant: 6),
            progressBar.leadingAnchor.constraint(equalTo: labels.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: labels.trailingAnchor),
            separator.topAnchor.constraint(equalTo: progressBar.bottomAnchor, constant: 10),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ActivityProgressView is created in code")
    }

    func show(step: String, file: String, detail: String, fraction: Double?) {
        stepLabel.stringValue = step
        fileLabel.stringValue = file
        fileLabel.toolTip = file
        detailLabel.stringValue = detail
        if let fraction {
            progressBar.stopAnimation(nil)
            progressBar.isIndeterminate = false
            progressBar.doubleValue = fraction
        } else {
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
        }
    }

    func stop() {
        progressBar.stopAnimation(nil)
    }
}
