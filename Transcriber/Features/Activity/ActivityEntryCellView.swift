import AppKit
import TranscriberCore

/// One log row: the level's symbol, the message, and the time at the
/// trailing edge. Details are smaller and quieter than the main steps.
final class ActivityEntryCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ActivityEntry")
    private static let symbolWidth: CGFloat = 16

    private let symbolView = NSImageView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private var level = LogEntry.Level.info

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        messageLabel.isSelectable = false  // rows are selected and copied, not text
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        for view in [symbolView, messageLabel, timeLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        textField = messageLabel
        NSLayoutConstraint.activate([
            symbolView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            symbolView.widthAnchor.constraint(equalToConstant: Self.symbolWidth),
            symbolView.centerYAnchor.constraint(equalTo: timeLabel.centerYAnchor),
            messageLabel.leadingAnchor.constraint(equalTo: symbolView.trailingAnchor, constant: 6),
            messageLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            messageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            messageLabel.trailingAnchor.constraint(equalTo: timeLabel.leadingAnchor, constant: -12),
            timeLabel.firstBaselineAnchor.constraint(equalTo: messageLabel.firstBaselineAnchor),
            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ActivityEntryCellView is created in code")
    }

    func configure(with entry: LogEntry, message: String, time: String) {
        level = entry.level
        messageLabel.stringValue = message
        messageLabel.font = entry.level == .detail
            ? .systemFont(ofSize: NSFont.smallSystemFontSize)
            : .systemFont(ofSize: NSFont.systemFontSize)
        timeLabel.stringValue = time
        timeLabel.toolTip = entry.date.formatted(date: .complete, time: .standard)
        let symbol: (name: String, size: CGFloat, description: String)? = switch entry.level {
        case .info: ("circle.fill", 5, String(localized: "Step"))
        case .detail: nil
        case .warning: ("exclamationmark.triangle.fill", 12, String(localized: "Warning"))
        case .error: ("xmark.octagon.fill", 12, String(localized: "Error"))
        }
        symbolView.image = symbol.flatMap { NSImage(systemSymbolName: $0.name, accessibilityDescription: $0.description) }
        symbolView.symbolConfiguration = symbol.map { .init(pointSize: $0.size, weight: .regular) }
        applyColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let isSelected = backgroundStyle == .emphasized
        let onSelection = NSColor.alternateSelectedControlTextColor
        messageLabel.textColor = isSelected ? onSelection : (level == .detail ? .secondaryLabelColor : .labelColor)
        timeLabel.textColor = isSelected ? onSelection.withAlphaComponent(0.75) : .tertiaryLabelColor
        symbolView.contentTintColor = if isSelected {
            onSelection
        } else {
            switch level {
            case .info, .detail: .tertiaryLabelColor
            case .warning: .systemOrange
            case .error: .systemRed
            }
        }
    }
}
