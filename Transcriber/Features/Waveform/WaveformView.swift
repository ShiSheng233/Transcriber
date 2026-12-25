import AppKit
import AudioOverview
import TranscriberCore

/// The audio under the player with the subtitle lines over it, after
/// Aegisub's audio display: drag the active line's edges to time it (⇧ moves
/// a touching neighbour too, ⌥ turns snapping off), drag inside it to move
/// the selected lines, click to move the playhead or, on a line's label
/// strip, to select that line; scroll to pan, ⌥/⌘-scroll or pinch to zoom.
///
/// While a handle is dragged the editor shows the new times (grid and edit
/// box follow); releasing applies them as one undo step.
final class WaveformView: NSView {
    private enum Metrics {
        static let rulerHeight: CGFloat = 16
        static let soundBarHeight: CGFloat = 4
        static let handleHitWidth: CGFloat = 5
        static let handleWidth: CGFloat = 2
        static let snappedHandleWidth: CGFloat = 3
        static let keyframeLineWidth: CGFloat = 1
        static let grabTabSize = NSSize(width: 8, height: 6)
        static let snapDistance: CGFloat = 6
        /// The strip under the ruler where a click selects a line.
        static let labelStripHeight: CGFloat = 14
        /// A press that moves less than this is a click, not a drag.
        static let dragThreshold: CGFloat = 3
        static let autoscrollMargin: CGFloat = 24
        static let autoscrollStep: CGFloat = 4
        /// Lines narrower than this show only their number.
        static let minimumWidthForText: CGFloat = 80
        static let labelInset: CGFloat = 3
        /// The ruler aims for at least this much room between labels.
        static let minimumTickSpacing: CGFloat = 60
        static let scrollZoomSensitivity: CGFloat = 0.01
        /// Between the status message and the line through the middle.
        static let statusSpacing: CGFloat = 4
        static let timingBadgeInset: CGFloat = 6
    }

    /// Ruler intervals to choose from, in seconds.
    private static let tickIntervals: [Double] = [0.1, 0.5, 1, 2, 5, 10, 30, 60, 300]
    /// How far ←/→ move the playhead (⇧ for the larger step).
    private static let nudge = AudioTime(milliseconds: 100)
    private static let largeNudge = AudioTime(seconds: 1)

    private let editor: SubtitleEditorViewModel
    private let waveform: WaveformViewModel
    /// The video's keyframes, drawn as lines and snapped to.
    private let videoFrames: VideoFramesViewModel
    /// Asked to move the playhead.
    var onSeek: (AudioTime) -> Void = { _ in }
    /// The user picked a line on the waveform (double-click).
    var onSelectLine: (Int) -> Void = { _ in }

    /// Updated by the player every frame while playing.
    var playheadTime = AudioTime.zero {
        didSet {
            if playheadTime != oldValue {
                needsDisplay = true
            }
        }
    }

    private enum Drag {
        case seeking
        case draftStart(index: Int, downX: CGFloat)
        case handle(index: Int, isStart: Bool, fixed: AudioTime, draftClickX: CGFloat?)
        /// Inside the active line: a click seeks, a drag moves the selection.
        case shift(grabbedAt: AudioTime, downX: CGFloat, isMoving: Bool)
    }

    private var drag: Drag?
    private var snappedTime: AudioTime?
    private var dragLabel: String?
    private var displayedActiveIndex: Int?
    private var binder: ObservationBinder?
    private let spectrogramRenderer = SpectrogramRenderer()
    /// Under the failure message.
    private let retryButton = NSButton(title: String(localized: "Try Again"), target: nil, action: nil)

    init(editor: SubtitleEditorViewModel, waveform: WaveformViewModel, videoFrames: VideoFramesViewModel) {
        self.editor = editor
        self.waveform = waveform
        self.videoFrames = videoFrames
        super.init(frame: .zero)
        retryButton.target = self
        retryButton.action = #selector(retryClicked(_:))
        retryButton.controlSize = .small
        retryButton.isHidden = true
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(retryButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Waveform"))
        // Just below the middle of the area under the ruler, where the message sits above.
        NSLayoutConstraint.activate([
            retryButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            retryButton.topAnchor.constraint(equalTo: centerYAnchor, constant: Metrics.rulerHeight / 2 + Metrics.statusSpacing),
        ])
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("WaveformView is created in code")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private var width: Double { Double(bounds.width) }

    /// Reads what the drawing uses, so any change redraws.
    private func render() {
        _ = (editor.displayedLines, editor.selection, editor.isEditable, editor.playbackTime, editor.hasTimingPreview)
        _ = (waveform.waveform, waveform.snapSpans, waveform.isLoading, waveform.pointsPerSecond, waveform.visibleStart)
        _ = (waveform.showsSpectrogram, waveform.spectrogram, waveform.isLoadingSpectrogram, waveform.isCommitAndAdvanceOn)
        _ = videoFrames.keyframeBoundaries
        if editor.activeIndex != displayedActiveIndex {
            displayedActiveIndex = editor.activeIndex
            if let line = editor.activeLine {
                waveform.reveal(line, width: width)
            }
        }
        if drag == nil {
            playheadTime = editor.playbackTime
        }
        retryButton.isHidden = waveform.loadFailureMessage == nil
        needsDisplay = true
    }

    @objc private func retryClicked(_ sender: Any?) {
        waveform.retry()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        let body = NSRect(x: 0, y: Metrics.rulerHeight, width: bounds.width, height: bounds.height - Metrics.rulerHeight)
        // The spectrogram fills the body, so the lines tint it from above;
        // the thin keyframes and peaks go over the lines.
        if waveform.showsSpectrogram, let spectrogram = waveform.spectrogram {
            drawSpectrogram(spectrogram, in: body)
            drawLines(in: body)
            drawKeyframes(in: body)
        } else {
            drawLines(in: body)
            drawKeyframes(in: body)
            drawPeaks(in: body)
        }
        drawSoundBar(in: body)
        drawRuler()
        drawPlayhead()
        drawStatus(in: body)
        if waveform.isCommitAndAdvanceOn { drawTimingBadge(in: body) }
    }

    private func drawRuler() {
        let ruler = NSRect(x: 0, y: 0, width: bounds.width, height: Metrics.rulerHeight)
        NSColor.windowBackgroundColor.setFill()
        ruler.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: ruler.maxY - 1, width: ruler.width, height: 1).fill()

        let pointsPerSecond = waveform.pointsPerSecond
        let interval = Self.tickIntervals.first { $0 * pointsPerSecond >= Metrics.minimumTickSpacing } ?? Self.tickIntervals[Self.tickIntervals.count - 1]
        let firstTick = (waveform.visibleStart.seconds / interval).rounded(.down) * interval
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        var seconds = firstTick
        while true {
            let x = CGFloat(waveform.x(of: AudioTime(seconds: seconds)))
            if x > bounds.width { break }
            NSColor.tertiaryLabelColor.setFill()
            NSRect(x: x, y: ruler.maxY - 5, width: 1, height: 4).fill()
            (Self.rulerLabel(seconds, interval: interval) as NSString).draw(at: NSPoint(x: x + 2, y: 1), withAttributes: attributes)
            seconds += interval
        }
    }

    private static func rulerLabel(_ seconds: Double, interval: Double) -> String {
        let minutes = Int(seconds) / 60
        let wholeSeconds = Int(seconds) % 60
        if interval < 1 {
            let tenths = Int((seconds * 10).rounded()) % 10
            return String(format: "%d:%02d.%d", minutes, wholeSeconds, tenths)
        }
        return String(format: "%d:%02d", minutes, wholeSeconds)
    }

    private func drawLines(in body: NSRect) {
        let lines = editor.displayedLines
        let selected = Set(editor.selection)
        let active = editor.activeIndex
        let visibleEnd = waveform.time(atX: width)
        let accent = NSColor.controlAccentColor
        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]

        for (index, line) in lines.enumerated() where line.end >= waveform.visibleStart && line.start <= visibleEnd && index != active {
            let rect = self.rect(of: line, in: body)
            (selected.contains(index) ? accent.withAlphaComponent(0.12) : NSColor.quaternarySystemFill).setFill()
            rect.fill()
            NSColor.separatorColor.setFill()
            NSRect(x: rect.minX, y: rect.minY, width: 1, height: rect.height).fill()
            NSRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
            drawLabel(index: index, line: line, in: rect, attributes: labelAttributes)
        }

        guard let active, lines.indices.contains(active) else { return }
        let line = lines[active]
        let rect = self.rect(of: line, in: body)
        let timingColor = waveform.isCommitAndAdvanceOn && editor.hasTimingPreview ? NSColor.systemOrange : accent
        timingColor.withAlphaComponent(0.18).setFill()
        rect.fill()
        // Overlaps with other lines in red.
        NSColor.systemRed.withAlphaComponent(0.25).setFill()
        for other in SubtitleEditing.overlapping(active, in: lines) {
            let overlap = rect.intersection(self.rect(of: lines[other], in: body))
            if !overlap.isEmpty {
                overlap.fill()
            }
        }
        drawLabel(index: active, line: line, in: rect, attributes: labelAttributes)
        if editor.isEditable {
            for (x, isStart) in [(rect.minX, true), (rect.maxX, false)] {
                let isSnapped = snappedTime.map { CGFloat(waveform.x(of: $0)) == x } ?? false
                let handleWidth = isSnapped ? Metrics.snappedHandleWidth : Metrics.handleWidth
                timingColor.setFill()
                NSRect(x: x - handleWidth / 2, y: rect.minY, width: handleWidth, height: rect.height).fill()
                let tab = Metrics.grabTabSize
                NSRect(x: isStart ? x : x - tab.width, y: rect.minY, width: tab.width, height: tab.height).fill()
            }
        }
        if let dragLabel, !waveform.isCommitAndAdvanceOn {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .backgroundColor: NSColor.controlBackgroundColor.withAlphaComponent(0.85),
            ]
            (dragLabel as NSString).draw(at: NSPoint(x: rect.minX + Metrics.labelInset, y: rect.maxY - 16), withAttributes: attributes)
        }
    }

    private func drawLabel(index: Int, line: TimedText, in rect: NSRect, attributes: [NSAttributedString.Key: Any]) {
        let text = rect.width >= Metrics.minimumWidthForText
            ? "#\(index + 1) \(line.text.replacingOccurrences(of: "\n", with: " "))"
            : "#\(index + 1)"
        let labelRect = NSRect(x: rect.minX + Metrics.labelInset, y: rect.minY + Metrics.labelInset,
                               width: max(rect.width - 2 * Metrics.labelInset, 0), height: 14)
        (text as NSString).draw(with: labelRect, options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin], attributes: attributes)
    }

    private func drawPeaks(in body: NSRect) {
        guard let summary = waveform.waveform else { return }
        let middle = body.midY
        let halfHeight = body.height / 2 - 2
        let path = NSBezierPath()
        var x: CGFloat = 0
        while x < bounds.width {
            let start = waveform.time(atX: Double(x))
            guard start < summary.duration else { break }
            let peak = CGFloat(summary.peak(from: start, to: waveform.time(atX: Double(x + 1))))
            let height = max(peak * halfHeight, 0.5)
            path.move(to: NSPoint(x: x + 0.5, y: middle - height))
            path.line(to: NSPoint(x: x + 0.5, y: middle + height))
            x += 1
        }
        NSColor.secondaryLabelColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func drawSpectrogram(_ spectrogram: Spectrogram, in body: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let viewport = SpectrogramRenderer.Viewport(
            visibleStart: waveform.visibleStart,
            pointsPerSecond: waveform.pointsPerSecond,
            size: body.size,
            scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1,
            isDark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        )
        guard let image = spectrogramRenderer.image(of: spectrogram, in: viewport) else { return }
        // Images draw upside down in a flipped view: flip about the body's middle.
        context.saveGState()
        context.translateBy(x: 0, y: body.minY + body.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: body)
        context.restoreGState()
    }

    /// A thin line where each keyframe's lines would start, as Aegisub's
    /// audio display marks keyframes.
    private func drawKeyframes(in body: NSRect) {
        NSColor.systemPurple.withAlphaComponent(0.7).setFill()
        for time in visibleKeyframeBoundaries() {
            let x = CGFloat(waveform.x(of: time)).rounded(.down)
            NSRect(x: x, y: body.minY, width: Metrics.keyframeLineWidth, height: body.height).fill()
        }
    }

    private func visibleKeyframeBoundaries() -> ArraySlice<AudioTime> {
        videoFrames.keyframeBoundaries(from: waveform.visibleStart, through: waveform.time(atX: width))
    }

    private func drawSoundBar(in body: NSRect) {
        NSColor.systemGreen.withAlphaComponent(0.5).setFill()
        let visibleEnd = waveform.time(atX: width)
        for span in waveform.snapSpans ?? [] where span.end >= waveform.visibleStart && span.start <= visibleEnd {
            let minX = CGFloat(waveform.x(of: span.start))
            let maxX = CGFloat(waveform.x(of: span.end))
            NSRect(x: minX, y: body.maxY - Metrics.soundBarHeight, width: maxX - minX, height: Metrics.soundBarHeight).fill()
        }
    }

    private func drawPlayhead() {
        let x = CGFloat(waveform.x(of: playheadTime))
        guard x >= 0, x <= bounds.width else { return }
        NSColor.systemRed.setFill()
        NSRect(x: x.rounded(.down), y: 0, width: 1, height: bounds.height).fill()
    }

    private func drawStatus(in body: NSRect) {
        if waveform.isLoadingSpectrogram, waveform.showsSpectrogram {
            // In a corner: the peaks show meanwhile.
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
            let text = String(localized: "Making spectrogram…") as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: body.maxX - size.width - Metrics.labelInset, y: body.maxY - size.height - Metrics.soundBarHeight - Metrics.labelInset), withAttributes: attributes)
        }
        let message: String? = if waveform.isLoading {
            String(localized: "Loading waveform…")
        } else {
            waveform.loadFailureMessage
        }
        guard let message else { return }
        if waveform.isLoading {
            NSColor.tertiaryLabelColor.setFill()
            NSRect(x: 0, y: body.midY, width: bounds.width, height: 1).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = (message as NSString).size(withAttributes: attributes)
        (message as NSString).draw(at: NSPoint(x: body.midX - size.width / 2, y: body.midY - size.height - Metrics.statusSpacing), withAttributes: attributes)
    }

    private func drawTimingBadge(in body: NSRect) {
        let isDraft = editor.hasTimingPreview
        let label: String
        if isDraft, let line = editor.activeLine {
            let start = SubtitleTimeFormat.string(line.start)
            let end = SubtitleTimeFormat.string(line.end)
            let duration = SubtitleTimeFormat.string(line.end - line.start)
            label = String(localized: "Draft \(start)–\(end) (\(duration)), G Commit & Next, ⎋ Discard")
        } else {
            label = String(localized: "Click-to-Time: Left Start, Right End, G Commit & Next")
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: isDraft ? .medium : .regular),
            .foregroundColor: isDraft ? NSColor.labelColor : NSColor.secondaryLabelColor,
        ]
        let text = label as NSString
        let size = text.size(withAttributes: attributes)
        let inset = Metrics.timingBadgeInset
        let badge = NSRect(x: body.minX + inset, y: body.maxY - size.height - 2 * inset - Metrics.soundBarHeight,
                           width: min(ceil(size.width) + 2 * inset, body.width - 2 * inset), height: ceil(size.height) + inset)
        guard badge.width > 2 * inset, badge.minY >= body.minY else { return }
        let path = NSBezierPath(roundedRect: badge, xRadius: inset, yRadius: inset)
        NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
        path.fill()
        (isDraft ? NSColor.systemOrange : NSColor.separatorColor).setStroke()
        path.stroke()
        text.draw(with: badge.insetBy(dx: inset, dy: inset / 2), options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin], attributes: attributes)
    }

    private func rect(of line: TimedText, in body: NSRect) -> NSRect {
        let minX = CGFloat(waveform.x(of: line.start))
        let maxX = CGFloat(waveform.x(of: line.end))
        return NSRect(x: minX, y: body.minY, width: max(maxX - minX, 1), height: body.height)
    }

    // MARK: Mouse

    /// What is under the pointer: an edge of the active line, or its body.
    private func hit(at point: NSPoint) -> (index: Int, edge: Bool?)? {
        guard editor.isEditable, point.y > Metrics.rulerHeight, let index = editor.activeIndex, let line = editor.activeLine else {
            return nil
        }
        let startX = CGFloat(waveform.x(of: line.start))
        let endX = CGFloat(waveform.x(of: line.end))
        if abs(point.x - startX) <= Metrics.handleHitWidth {
            return (index, true)
        }
        if abs(point.x - endX) <= Metrics.handleHitWidth {
            return (index, false)
        }
        return point.x > startX && point.x < endX ? (index, nil) : nil
    }

    /// The topmost line at `point`, below the ruler.
    private func lineIndex(at point: NSPoint) -> Int? {
        guard point.y > Metrics.rulerHeight else { return nil }
        let time = waveform.time(atX: Double(point.x))
        return editor.displayedLines.lastIndex { time >= $0.start && time < $0.end }
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch hit(at: point) {
        case .some((_, .some)):
            NSCursor.resizeLeftRight.set()
        case .some((_, nil)) where !waveform.isCommitAndAdvanceOn:
            NSCursor.openHand.set()
        default:
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if waveform.isCommitAndAdvanceOn, event.modifierFlags.contains(.control) {
            showContextMenu(with: event, at: point)
            return
        }
        let time = waveform.time(atX: Double(point.x))
        let lineUnderPointer = lineIndex(at: point)
        let isOnLabelStrip = point.y > Metrics.rulerHeight && point.y <= Metrics.rulerHeight + Metrics.labelStripHeight
        if let index = lineUnderPointer, index != editor.activeIndex, isOnLabelStrip || event.clickCount == 2 {
            onSelectLine(index)
            return
        }
        let target = hit(at: point)
        let draftIndex = event.clickCount == 1 ? draftIndex(at: point) : nil
        if case .some((let index, .some(let isStart))) = target {
            guard let line = editor.activeLine else { return }
            drag = .handle(index: index, isStart: isStart, fixed: isStart ? line.end : line.start,
                           draftClickX: draftIndex == nil ? nil : point.x)
        } else if let draftIndex {
            drag = .draftStart(index: draftIndex, downX: point.x)
        } else if target != nil, !waveform.isCommitAndAdvanceOn {
            drag = .shift(grabbedAt: time, downX: point.x, isMoving: false)
        } else {
            drag = .seeking
            seek(toX: point.x)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let drag else { return }
        if case .draftStart = drag { return }
        if case .handle(_, _, _, let downX?) = drag, abs(point.x - downX) < Metrics.dragThreshold { return }
        autoscroll(for: point.x)
        let snaps = !event.modifierFlags.contains(.option)
        switch drag {
        case .seeking:
            seek(toX: point.x)
        case .draftStart:
            break
        case .handle(let index, let isStart, let fixed, _):
            self.drag = .handle(index: index, isStart: isStart, fixed: fixed, draftClickX: nil)
            var time = waveform.time(atX: Double(point.x))
            snappedTime = snaps ? snapTarget(near: time, excluding: index) : nil
            time = snappedTime ?? time
            // Never past the other edge: at least 1 ms long.
            let minimumLength = AudioTime(milliseconds: 1)
            time = isStart ? min(time, fixed - minimumLength) : max(time, fixed + minimumLength)
            time = max(time, .zero)
            let start = isStart ? time : fixed
            let end = isStart ? fixed : time
            editor.previewTimes(of: index, start: start, end: end, movesNeighbours: event.modifierFlags.contains(.shift),
                                preservesUnchangedNeighbours: waveform.isCommitAndAdvanceOn)
            dragLabel = "\(SubtitleTimeFormat.string(isStart ? start : end))  (\(SubtitleTimeFormat.string(end - start)))"
        case .shift(let grabbedAt, let downX, let isMoving):
            guard isMoving || abs(point.x - downX) >= Metrics.dragThreshold else { return }
            if !isMoving {
                self.drag = .shift(grabbedAt: grabbedAt, downX: downX, isMoving: true)
                NSCursor.closedHand.set()
            }
            let offset = waveform.time(atX: Double(point.x)) - grabbedAt
            editor.previewShift(by: offset)
            dragLabel = (offset.samples >= 0 ? "+" : "−") + SubtitleTimeFormat.string(AudioTime(samples: abs(offset.samples)))
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch drag {
        case .draftStart(let index, let downX), .handle(let index, _, _, let downX?):
            if draftIndex(at: point) == index, abs(point.x - downX) < Metrics.dragThreshold {
                editor.previewStart(of: index, to: draftTime(at: point, excluding: index, event: event),
                                    movesNeighbours: event.modifierFlags.contains(.shift))
            }
        case .handle where !waveform.isCommitAndAdvanceOn:
            editor.commitTimingPreview(actionName: String(localized: "Change Times"))
        case .shift(_, _, isMoving: true) where !waveform.isCommitAndAdvanceOn:
            editor.commitTimingPreview(actionName: String(localized: "Shift Times"))
        case .shift(_, _, isMoving: false):
            seek(toX: point.x)
        default:
            break
        }
        drag = nil
        snappedTime = nil
        dragLabel = nil
        mouseMoved(with: event)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !event.modifierFlags.contains(.control), let index = draftIndex(at: point) {
            window?.makeFirstResponder(self)
            editor.previewEnd(of: index, to: draftTime(at: point, excluding: index, event: event),
                              movesNeighbours: event.modifierFlags.contains(.shift))
            return
        }
        showContextMenu(with: event, at: point)
    }

    private func draftIndex(at point: NSPoint) -> Int? {
        guard waveform.isCommitAndAdvanceOn, editor.isEditable, point.y > Metrics.rulerHeight else { return nil }
        return editor.activeIndex
    }

    private func draftTime(at point: NSPoint, excluding index: Int, event: NSEvent) -> AudioTime {
        let time = waveform.time(atX: Double(point.x))
        let target = event.modifierFlags.contains(.option) ? time : snapTarget(near: time, excluding: index) ?? time
        return waveform.clampedDraftTime(target)
    }

    private func showContextMenu(with event: NSEvent, at point: NSPoint) {
        // The menu acts on the selection: a click on another line selects it first.
        if let index = lineIndex(at: point), !editor.selection.contains(index) {
            onSelectLine(index)
        }
        NSMenu.popUpContextMenu(SubtitleEditorMenu.make(), with: event, for: self)
    }

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !event.modifierFlags.intersection([.command, .option]).isEmpty {
            let delta = event.scrollingDeltaY == 0 ? event.scrollingDeltaX : event.scrollingDeltaY
            waveform.zoom(by: exp(Double(delta * Metrics.scrollZoomSensitivity)), anchorX: Double(point.x), width: width)
            return
        }
        // Either axis pans; vertical wheels are the common case.
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        waveform.scroll(byPoints: -Double(delta), width: width)
    }

    override func magnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        waveform.zoom(by: 1 + Double(event.magnification), anchorX: Double(point.x), width: width)
    }

    private func seek(toX x: CGFloat) {
        let time = min(max(waveform.time(atX: Double(x)), .zero), max(waveform.duration, .zero))
        playheadTime = time
        onSeek(time)
    }

    /// Pans while dragging near either edge.
    private func autoscroll(for x: CGFloat) {
        if x < Metrics.autoscrollMargin {
            waveform.scroll(byPoints: -Double(Metrics.autoscrollStep), width: width)
        } else if x > bounds.width - Metrics.autoscrollMargin {
            waveform.scroll(byPoints: Double(Metrics.autoscrollStep), width: width)
        }
    }

    /// The nearest line edge, playhead, speech boundary or keyframe within 6 points.
    private func snapTarget(near time: AudioTime, excluding index: Int) -> AudioTime? {
        let threshold = AudioTime(seconds: Double(Metrics.snapDistance) / waveform.pointsPerSecond)
        let visibleEnd = waveform.time(atX: width)
        var candidates = [playheadTime]
        for (other, line) in editor.lines.enumerated() where other != index && line.end >= waveform.visibleStart && line.start <= visibleEnd {
            candidates += [line.start, line.end]
        }
        for span in waveform.snapSpans ?? [] where span.end >= waveform.visibleStart && span.start <= visibleEnd {
            candidates += [span.start, span.end]
        }
        candidates += visibleKeyframeBoundaries()
        let nearest = candidates.min { abs(($0 - time).samples) < abs(($1 - time).samples) }
        return nearest.flatMap { abs(($0 - time).samples) <= threshold.samples ? $0 : nil }
    }

    // MARK: Keyboard (Aegisub's audio display keys)

    /// The keys below and the modifiers of the drags and scrolls above, for
    /// the Shortcuts settings page; keep it in step with them.
    static var keyboardShortcuts: [KeyboardShortcut] {
        let drag = String(localized: "Drag")
        let scroll = String(localized: "Scroll")
        return SubtitleEditorMenu.playbackKeyShortcuts + [
            KeyboardShortcut(name: String(localized: "Select Previous Line"), keyEquivalent: String(NSEvent.SpecialKey.upArrow.unicodeScalar)),
            KeyboardShortcut(name: String(localized: "Select Next Line"), keyEquivalent: String(NSEvent.SpecialKey.downArrow.unicodeScalar)),
            KeyboardShortcut(name: String(localized: "Move Playhead Back 0.1 s"), keyEquivalent: String(NSEvent.SpecialKey.leftArrow.unicodeScalar)),
            KeyboardShortcut(name: String(localized: "Move Playhead Forward 0.1 s"), keyEquivalent: String(NSEvent.SpecialKey.rightArrow.unicodeScalar)),
            KeyboardShortcut(name: String(localized: "Move Playhead Back 1 s"), keyEquivalent: String(NSEvent.SpecialKey.leftArrow.unicodeScalar), modifiers: .shift),
            KeyboardShortcut(name: String(localized: "Move Playhead Forward 1 s"), keyEquivalent: String(NSEvent.SpecialKey.rightArrow.unicodeScalar), modifiers: .shift),
            KeyboardShortcut(name: String(localized: "Move an Edge with the Touching Line"), keyEquivalent: "", modifiers: .shift, gesture: drag),
            KeyboardShortcut(name: String(localized: "Move an Edge Without Snapping"), keyEquivalent: "", modifiers: .option, gesture: drag),
            KeyboardShortcut(name: String(localized: "Set Draft Start"), keyEquivalent: "", gesture: String(localized: "Click")),
            KeyboardShortcut(name: String(localized: "Set Draft End"), keyEquivalent: "", gesture: String(localized: "Right-Click")),
            KeyboardShortcut(name: String(localized: "Commit Timing and Next Line"), keyEquivalent: "g"),
            KeyboardShortcut(name: String(localized: "Commit Timing and Next Line"), keyEquivalent: "\r"),
            KeyboardShortcut(name: String(localized: "Discard Timing Draft"), keyEquivalent: "\u{1b}"),
            KeyboardShortcut(name: String(localized: "Zoom"), keyEquivalent: "", modifiers: .option, gesture: scroll),
            KeyboardShortcut(name: String(localized: "Zoom"), keyEquivalent: "", modifiers: .command, gesture: scroll),
        ]
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        if waveform.isCommitAndAdvanceOn {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "g", "\r":
                NSApp.sendAction(#selector(SubtitleEditorCommands.commitTimingAndAdvance(_:)), to: nil, from: self)
                return
            case "\u{1b}" where editor.hasTimingPreview:
                NSApp.sendAction(#selector(SubtitleEditorCommands.discardTimingDraft(_:)), to: nil, from: self)
                return
            default:
                break
            }
        }
        let step = event.modifierFlags.contains(.shift) ? Self.largeNudge : Self.nudge
        switch event.specialKey {
        case .upArrow?:
            NSApp.sendAction(#selector(SubtitleEditorCommands.selectPreviousLine(_:)), to: nil, from: self)
        case .downArrow?:
            NSApp.sendAction(#selector(SubtitleEditorCommands.selectNextLine(_:)), to: nil, from: self)
        case .leftArrow?:
            onSeek(max(playheadTime - step, .zero))
        case .rightArrow?:
            onSeek(playheadTime + step)
        case nil:
            if let action = event.charactersIgnoringModifiers.flatMap(SubtitleEditorMenu.playbackKeyAction(for:)) {
                NSApp.sendAction(action, to: nil, from: self)
            } else {
                super.keyDown(with: event)
            }
        default:
            super.keyDown(with: event)
        }
    }
}
