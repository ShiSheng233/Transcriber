import AppKit

/// A centered symbol with a title and a hint, for empty lists and panes,
/// and optionally the button that does something about it.
final class EmptyStateView: NSView {
    private let imageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private var action: () -> Void = {}

    init(symbolName: String, title: String, message: String) {
        super.init(frame: .zero)
        imageView.symbolConfiguration = .init(pointSize: 34, weight: .light)
        imageView.contentTintColor = .tertiaryLabelColor
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.alignment = .center
        messageLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        // Secondary, not tertiary: this is the instruction to read.
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.alignment = .center
        messageLabel.isSelectable = false
        button.target = self
        button.action = #selector(buttonPressed(_:))
        button.controlSize = .large
        button.isHidden = true

        let stack = NSStackView(views: [imageView, titleLabel, messageLabel, button])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.setCustomSpacing(12, after: imageView)
        stack.setCustomSpacing(16, after: messageLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            messageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
        ])
        update(symbolName: symbolName, title: title, message: message)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("EmptyStateView is created in code")
    }

    func update(symbolName: String? = nil, title: String, message: String) {
        if let symbolName {
            imageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }
        titleLabel.stringValue = title
        messageLabel.stringValue = message
        messageLabel.isHidden = message.isEmpty
    }

    /// Shows a button under the message; a nil title hides it.
    func setAction(title: String?, _ action: @escaping () -> Void = {}) {
        button.title = title ?? ""
        button.isHidden = title == nil
        self.action = action
    }

    @objc private func buttonPressed(_ sender: Any?) {
        action()
    }

    /// Only the button takes clicks; the rest lets them through to the pane.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === button ? hit : nil
    }
}
