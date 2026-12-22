import AppKit

/// Why the shown file failed, or which optional step did not work, above its
/// subtitles: the reason belongs where the user looks, not in a tooltip.
final class JobIssueBanner: NSView {
    enum Severity {
        case warning
        case failure
    }

    private static let cornerRadius: CGFloat = 8
    private static let margin: CGFloat = 10

    private let plate = NSBox()
    private let icon = NSImageView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private var action: () -> Void = {}

    override init(frame: NSRect) {
        super.init(frame: frame)
        plate.boxType = .custom
        plate.borderWidth = 0
        plate.cornerRadius = Self.cornerRadius
        plate.titlePosition = .noTitle
        plate.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        messageLabel.isSelectable = true  // an error to look up or report
        messageLabel.maximumNumberOfLines = 3
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actionButton.target = self
        actionButton.action = #selector(actionPressed(_:))
        actionButton.controlSize = .small
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [icon, messageLabel, actionButton])
        row.spacing = 8
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(plate)
        addSubview(row)
        NSLayoutConstraint.activate([
            plate.topAnchor.constraint(equalTo: topAnchor, constant: Self.margin / 2),
            plate.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.margin / 2),
            plate.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            plate.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.margin),
            row.topAnchor.constraint(equalTo: plate.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: plate.bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -10),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("JobIssueBanner is created in code")
    }

    /// - Parameter actionTitle: the button that does something about it; nil for none.
    func show(_ message: String, severity: Severity, actionTitle: String? = nil, action: @escaping () -> Void = {}) {
        self.action = action
        let color: NSColor = severity == .failure ? .systemRed : .systemOrange
        icon.image = NSImage(
            systemSymbolName: severity == .failure ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
            accessibilityDescription: severity == .failure ? String(localized: "Failed") : String(localized: "Warning")
        )
        icon.contentTintColor = color
        plate.fillColor = color.withAlphaComponent(0.12)
        messageLabel.stringValue = message
        messageLabel.toolTip = message
        actionButton.title = actionTitle ?? ""
        actionButton.isHidden = actionTitle == nil
    }

    @objc private func actionPressed(_ sender: Any?) {
        action()
    }
}
