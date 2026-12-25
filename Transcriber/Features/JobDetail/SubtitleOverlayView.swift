import AppKit
import TranscriberCore

/// The current subtitle drawn over the video, like a player's subtitles:
/// white text on a translucent dark plate near the bottom of the picture.
final class SubtitleOverlayView: NSView {
    private static let panWidthFraction = 0.28
    private static let edgeInset: CGFloat = 10
    private let plate = NSView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private var horizontalPan: Double = 0
    private lazy var plateCenter = plate.centerXAnchor.constraint(equalTo: centerXAnchor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        plate.wantsLayer = true
        plate.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        plate.layer?.cornerRadius = 6
        plate.layer?.cornerCurve = .continuous
        plate.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 20, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.isSelectable = false
        badge.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        badge.textColor = .white.withAlphaComponent(0.75)
        badge.isHidden = true

        let content = NSStackView(views: [label, badge])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = Self.edgeInset
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(plate)
        plate.addSubview(content)
        plateCenter.priority = .defaultHigh - 1
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: plate.topAnchor, constant: 4),
            content.bottomAnchor.constraint(equalTo: plate.bottomAnchor, constant: -4),
            content.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: Self.edgeInset),
            content.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -Self.edgeInset),
            plateCenter,
            plate.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Self.edgeInset),
            plate.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.edgeInset),
            // Above the inline playback controls.
            plate.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -64),
            plate.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.85),
        ])
        plate.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SubtitleOverlayView is created in code")
    }

    /// Clicks go through to the player.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        updatePlateCenter()
        super.layout()
    }

    func setSubtitle(_ text: String?, spatialPlacement: SpatialPlacement?, panPosition: Double?, isSpatialEnabled: Bool) {
        let placement = isSpatialEnabled ? spatialPlacement : nil
        horizontalPan = isSpatialEnabled ? (panPosition ?? 0) : 0
        if label.stringValue != text ?? "" { label.stringValue = text ?? "" }
        plate.isHidden = (text ?? "").isEmpty
        label.alignment = switch placement?.earChannel {
        case .left: .left
        case .right: .right
        default: .center
        }
        let badgeText = Self.badgeText(for: placement)
        badge.stringValue = badgeText
        badge.isHidden = badgeText.isEmpty
        updatePlateCenter()
    }

    private func updatePlateCenter() {
        let offset = horizontalPan * bounds.width * Self.panWidthFraction
        if plateCenter.constant != offset { plateCenter.constant = offset }
    }

    private static func badgeText(for placement: SpatialPlacement?) -> String {
        guard let placement else { return "" }
        if placement.isMoving {
            return placement.startPan < placement.endPan ? "L→R" : "R→L"
        }
        return switch placement.earChannel {
        case .left: "L"
        case .right: "R"
        case .dual: "L+R"
        case .center: ""
        }
    }
}
