import AVKit
import TranscriberCore
import AppKit

/// Player above, the subtitle editor below. Selecting a line seeks to it;
/// the line under the playhead is marked in the grid and shown over the video.
/// In timing mode the waveform takes the video's place: the player keeps
/// playing the sound, so lines can be timed by ear and eye without the picture.
final class JobDetailViewController: NSViewController {
    private let viewModel: JobDetailViewModel
    private let playerView = AVPlayerView()
    /// Over the player when AVFoundation cannot play the file (MKV, WebM…),
    /// which the app can still transcribe.
    private let playerNote = NSTextField(wrappingLabelWithString: "")
    private var itemStatusObservation: NSKeyValueObservation?
    /// Covers AVKit's audio artwork, which the low player of an audio file
    /// would cut in half, leaving the controls on the window's background.
    private let audioBackdrop = NSBox()
    /// Files dropped anywhere on the pane.
    var onDropFiles: ([URL]) -> Void = { _ in }
    /// The empty pane's Add Files button.
    var onAddFiles: () -> Void = {}
    private var isQueueEmpty = true
    private let subtitleOverlay = SubtitleOverlayView()
    private let player = AVPlayer()
    let editorView: SubtitleEditorView
    private let waveformView: WaveformView
    /// Moves the waveform's playhead and the frame number every screen
    /// refresh while the video or the waveform is shown.
    private var displayLink: CADisplayLink?
    private let modeControl = NSSegmentedControl(
        labels: [String(localized: "Edit"), String(localized: "Translate")], trackingMode: .selectOne, target: nil, action: nil
    )
    private let modeBar = NSStackView()
    /// The number of the video frame at the playhead.
    private let frameLabel = NSTextField(labelWithString: "")
    let issueBanner = JobIssueBanner()
    /// Pauses at the end of the line being played by Play Line.
    private var lineEndObserver: Any?
    private let emptyState = EmptyStateView(
        symbolName: "captions.bubble",
        title: String(localized: "No File Selected"),
        message: String(localized: "Select a file in the list to play it with its subtitles.")
    )
    private let splitView = NSSplitView()
    private var binder: ObservationBinder?
    private var timeObserver: Any?
    /// Watches the player's volume and mute, which its own controls change.
    private var volumeObservations: [NSKeyValueObservation] = []
    private var displayedPlayerURL: URL?
    /// Video needs room for the picture; audio only the control bar.
    private static let audioPlayerHeight: CGFloat = 64
    private static let audioSpatialPlayerHeight: CGFloat = 144
    private lazy var playerMinimumHeight = playerView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160)
    /// What the top of the split view shows.
    private enum TopArea: Equatable {
        case video
        case audioControls
        case audioSpatial
        case waveform
    }

    private var displayedTopArea: TopArea?
    /// Set when the top area changed; applied once the split view has a size.
    private var needsPlayerResize = false
    private static let waveformHeight: CGFloat = 180
    private static let waveformMinimumHeight: CGFloat = 100

    init(viewModel: JobDetailViewModel) {
        self.viewModel = viewModel
        editorView = SubtitleEditorView(viewModel: viewModel.editor)
        waveformView = WaveformView(editor: viewModel.editor, waveform: viewModel.waveform, videoFrames: viewModel.videoFrames)
        super.init(nibName: nil, bundle: nil)
        editorView.onUserSelectedLine = { [weak self] index in
            self?.seekToLine(index)
        }
        editorView.onSpatialEditBoxChanged = { [weak self] in
            self?.render()
        }
        waveformView.onSeek = { [weak self] time in
            self?.seek(to: time.seconds)
        }
        waveformView.onSelectLine = { [weak self] index in
            self?.viewModel.editor.select([index])
            self?.seekToLine(index)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("JobDetailViewController is created in code")
    }

    override func loadView() {
        playerView.player = player
        playerView.controlsStyle = .inline
        player.volume = viewModel.playerVolume
        player.isMuted = viewModel.isPlayerMuted
        volumeObservations = [
            player.observe(\.volume) { [weak self] _, _ in self?.rememberVolume() },
            player.observe(\.isMuted) { [weak self] _, _ in self?.rememberVolume() },
        ]
        // No Live Text over video: not needed here, and it runs a background
        // analysis service whose overlay logs Auto Layout conflicts.
        playerView.allowsVideoFrameAnalysis = false
        if let overlay = playerView.contentOverlayView {
            audioBackdrop.boxType = .custom
            audioBackdrop.borderWidth = 0
            audioBackdrop.fillColor = .windowBackgroundColor
            audioBackdrop.frame = overlay.bounds
            audioBackdrop.autoresizingMask = [.width, .height]
            overlay.addSubview(audioBackdrop)
            subtitleOverlay.frame = overlay.bounds
            subtitleOverlay.autoresizingMask = [.width, .height]
            overlay.addSubview(subtitleOverlay)
            playerNote.stringValue = String(localized: "macOS cannot play this file, so there is no preview.")
            playerNote.alignment = .center
            playerNote.isSelectable = false
            playerNote.isHidden = true
            playerNote.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(playerNote)
            NSLayoutConstraint.activate([
                playerNote.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                playerNote.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 12),
                playerNote.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, constant: -40),
            ])
        }

        splitView.delegate = self
        splitView.isVertical = false
        splitView.dividerStyle = .thin
        splitView.addArrangedSubview(playerView)
        splitView.addArrangedSubview(editorView)
        splitView.setHoldingPriority(.defaultLow - 1, forSubviewAt: 0)
        splitView.translatesAutoresizingMaskIntoConstraints = false
        emptyState.translatesAutoresizingMaskIntoConstraints = false

        modeControl.target = self
        modeControl.action = #selector(modeChanged(_:))
        modeControl.segmentStyle = .automatic
        modeControl.setToolTip(String(localized: "Translate writes a new file next to this one; the original stays."), forSegment: 1)
        modeBar.setViews([modeControl], in: .leading)
        frameLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        frameLabel.textColor = .secondaryLabelColor
        frameLabel.isHidden = true
        modeBar.setViews([frameLabel], in: .trailing)
        modeBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        let content = NSStackView(views: [modeBar, issueBanner, splitView])
        content.orientation = .vertical
        content.spacing = 0
        content.detachesHiddenViews = true
        // The editor area takes all the height the mode bar leaves.
        content.distribution = .fill
        modeBar.setHuggingPriority(.required, for: .vertical)  // a stack view's own hugging
        splitView.setContentHuggingPriority(.defaultLow, for: .vertical)
        content.translatesAutoresizingMaskIntoConstraints = false
        issueBanner.isHidden = true
        modeBar.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        issueBanner.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        splitView.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true

        let container = FileDropView()
        container.onDrop = { [weak self] urls in self?.onDropFiles(urls) }
        container.addSubview(content)
        container.addSubview(emptyState)
        NSLayoutConstraint.activate([
            // Below the toolbar: the window has a full-size content view.
            content.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            playerMinimumHeight,
            waveformView.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.waveformMinimumHeight),
            editorView.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 420),
        ])
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // A hidden player gets no space; sizing it would leave a blank band.
        guard needsPlayerResize, splitView.bounds.height > 0, let topArea = displayedTopArea else {
            return
        }
        needsPlayerResize = false
        let height = switch topArea {
        case .video: (splitView.bounds.height * 0.55).rounded()
        case .audioControls: Self.audioPlayerHeight
        case .audioSpatial: Self.audioSpatialPlayerHeight
        case .waveform: Self.waveformHeight
        }
        if splitView.arrangedSubviews.count == 2 {
            splitView.setPosition(height, ofDividerAt: 0)
        }
    }

    private nonisolated func rememberVolume() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            viewModel.setPlayerVolume(player.volume, isMuted: player.isMuted)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        renderDisplayLink()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.viewModel.playbackTimeChanged(to: time.seconds, isPlaying: self.player.rate > 0)
            }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        displayLink?.invalidate()
        displayLink = nil
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
    }

    private func render() {
        if viewModel.playerURL != displayedPlayerURL {
            displayedPlayerURL = viewModel.playerURL
            load(viewModel.playerURL)
        }
        audioBackdrop.isHidden = !viewModel.isAudioOnly
        playerNote.textColor = viewModel.isAudioOnly ? .secondaryLabelColor : .white
        renderTopArea()
        renderFrameLabel()
        emptyState.isHidden = viewModel.hasSelection
        renderEmptyState()
        splitView.isHidden = !viewModel.hasSelection
        modeControl.isHidden = viewModel.subtitleMode == nil
        modeBar.isHidden = !viewModel.hasSelection || (modeControl.isHidden && frameLabel.isHidden)
        modeControl.selectedSegment = viewModel.subtitleMode == .translate ? 1 : 0
        editorView.setPlaceholder(viewModel.subtitlesPlaceholder)
        let spatial = viewModel.isSpatialStageEnabled
        let previewIndex = spatial && viewModel.showsVideo ? viewModel.editor.playingIndex : nil
        let showsPreviewText = editorView.setSpatialPreview(
            enabled: spatial && viewModel.showsVideo, cueIndex: previewIndex
        )
        subtitleOverlay.setSubtitle(
            showsPreviewText && (!viewModel.isAudioOnly || spatial) ? viewModel.currentSubtitle : nil,
            spatialPlacement: viewModel.currentSpatialPlacement,
            panPosition: viewModel.currentSpatialPan,
            isSpatialEnabled: spatial
        )
        editorView.setActionBarVisible(viewModel.showsEditingTools)
        renderDisplayLink()
    }

    /// Where the picture is: the player's own time while it plays, since the
    /// editor hears of it only ten times a second.
    private var playheadTime: AudioTime {
        let paused = viewModel.editor.playbackTime  // read while playing too, so `render()` follows it
        let seconds = player.currentTime().seconds
        guard player.rate > 0, seconds.isFinite else { return paused }
        return viewModel.playheadTime(playingAt: seconds)
    }

    private func renderFrameLabel() {
        let text = viewModel.frameDescription(at: playheadTime)
        frameLabel.stringValue = text ?? ""
        frameLabel.isHidden = text == nil
    }

    /// The waveform in timing mode, else the video (or just the playback
    /// controls for audio), else nothing: without a player the editor has the
    /// split view to itself (a hidden arranged view would keep its share).
    private func renderTopArea() {
        let topArea: TopArea? = if !viewModel.hasSelection || !viewModel.showsPlayerArea {
            nil
        } else if viewModel.showsWaveform {
            .waveform
        } else if viewModel.isAudioOnly {
            viewModel.isSpatialStageEnabled ? .audioSpatial : .audioControls
        } else {
            .video
        }
        guard topArea != displayedTopArea || (topArea != nil) != (splitView.arrangedSubviews.count == 2) else { return }
        displayedTopArea = topArea
        let topView: NSView? = switch topArea {
        case .waveform: waveformView
        case .video, .audioControls, .audioSpatial: playerView
        case nil: nil
        }
        let currentTop = splitView.arrangedSubviews.count == 2 ? splitView.arrangedSubviews[0] : nil
        if currentTop !== topView {
            if let currentTop {
                splitView.removeArrangedSubview(currentTop)
                currentTop.removeFromSuperview()
            }
            if let topView {
                splitView.insertArrangedSubview(topView, at: 0)
                topView.isHidden = false
            }
        }
        guard let topArea else { return }
        playerMinimumHeight.constant = switch topArea {
        case .audioControls: Self.audioPlayerHeight
        case .audioSpatial: Self.audioSpatialPlayerHeight
        case .video, .waveform: 160
        }
        // When the window resizes, the lower holding priority grows: the
        // picture for video, the subtitle list for audio and the waveform.
        let topHolds = topArea != .video
        splitView.setHoldingPriority(topHolds ? .defaultHigh : .defaultLow - 1, forSubviewAt: 0)
        splitView.setHoldingPriority(topHolds ? .defaultLow - 1 : .defaultLow, forSubviewAt: 1)
        needsPlayerResize = true  // a newly shown top area has no height yet
        view.needsLayout = true
    }

    /// An empty queue asks for files; with files in it, for a selection.
    func setQueueIsEmpty(_ isEmpty: Bool) {
        guard isEmpty != isQueueEmpty else { return }
        isQueueEmpty = isEmpty
        renderEmptyState()
    }

    private func renderEmptyState() {
        if isQueueEmpty {
            emptyState.update(
                symbolName: "waveform.badge.plus",
                title: String(localized: "Add Files to Subtitle"),
                message: String(localized: "Drop audio or video to transcribe, or SRT and VTT subtitles to edit or translate.")
            )
            emptyState.setAction(title: String(localized: "Add Files…")) { [weak self] in self?.onAddFiles() }
        } else {
            emptyState.update(
                symbolName: "captions.bubble",
                title: String(localized: "No File Selected"),
                message: String(localized: "Select a file in the list to play it with its subtitles.")
            )
            emptyState.setAction(title: nil)
        }
    }

    private func load(_ url: URL?) {
        clearPlaybackEnd()
        playerNote.isHidden = true
        let item = url.map { AVPlayerItem(url: $0) }
        itemStatusObservation = item?.observe(\.status) { [weak self] item, _ in
            let failed = item.status == .failed
            Task { @MainActor in
                guard let self, self.displayedPlayerURL == url else { return }
                self.playerNote.isHidden = !failed
            }
        }
        player.replaceCurrentItem(with: item)
    }

    /// Runs while something follows the playhead every frame: the waveform,
    /// or the frame number.
    private func renderDisplayLink() {
        let shows = viewModel.showsPlayerArea && viewModel.hasSelection
        if shows, displayLink == nil, view.window != nil {
            let link = view.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else if !shows {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        let time = AudioTime(seconds: max(seconds, 0))
        if player.rate > 0 {
            renderFrameLabel()
        }
        guard viewModel.showsWaveform else { return }
        waveformView.playheadTime = time
        if player.rate > 0 {
            viewModel.waveform.follow(playhead: time, width: Double(waveformView.bounds.width))
        }
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        editorView.commitPendingText()
        viewModel.switchMode(to: sender.selectedSegment == 1 ? .translate : .edit)
        // The shown job decides the mode; it may not change (no language model yet).
        sender.selectedSegment = viewModel.subtitleMode == .translate ? 1 : 0
    }

    // MARK: Playback commands

    func seekToLine(_ index: Int) {
        guard viewModel.editor.lines.indices.contains(index) else { return }
        seek(to: viewModel.editor.lines[index].start.seconds)
    }

    /// Plays the active line from its start and pauses at its end.
    func playActiveLine() {
        play(.activeLine)
    }

    /// Plays one of the editor's ranges and pauses at its end.
    func play(_ range: SubtitleEditorViewModel.PlaybackRange) {
        guard let (start, end) = viewModel.editor.playbackRange(range), player.currentItem != nil else { return }
        clearPlaybackEnd()
        let endTime = CMTime(seconds: end.seconds, preferredTimescale: 1_000)
        lineEndObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: endTime)], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                self?.player.pause()
                self?.clearPlaybackEnd()
            }
        }
        player.seek(to: CMTime(seconds: start.seconds, preferredTimescale: 1_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }  // another seek took over
            Task { @MainActor in self?.player.play() }
        }
    }

    /// Forgets where Play Line stops. Left in place, it would pause later
    /// playback at that time, even in another file.
    private func clearPlaybackEnd() {
        if let lineEndObserver {
            player.removeTimeObserver(lineEndObserver)
        }
        lineEndObserver = nil
    }

    func pausePlayback() {
        player.pause()
    }

    /// Space: pause, or play on from the playhead.
    func togglePlayback() {
        guard player.currentItem != nil else { return }
        if player.rate > 0 {
            player.pause()
        } else {
            clearPlaybackEnd()
            player.play()
        }
    }

    var canPlay: Bool {
        player.currentItem != nil
    }

    func zoomWaveform(by factor: Double) {
        let width = Double(waveformView.bounds.width)
        viewModel.waveform.zoom(by: factor, anchorX: viewModel.waveform.x(of: waveformView.playheadTime).clamped(0, width), width: width)
    }

    func fitWaveformToActiveLine() {
        guard let line = viewModel.editor.activeLine else { return }
        viewModel.waveform.fit(line, width: Double(waveformView.bounds.width))
    }

    func jumpToActiveLine(end: Bool) {
        guard let line = viewModel.editor.activeLine else { return }
        player.pause()
        seek(to: (end ? line.end : line.start).seconds)
    }

    func canStep(_ step: JobDetailViewModel.FrameStep) -> Bool {
        canPlay && viewModel.frameTime(step, from: playheadTime) != nil
    }

    /// Pauses on the previous or next frame or keyframe.
    func step(_ step: JobDetailViewModel.FrameStep) {
        guard let time = viewModel.frameTime(step, from: playheadTime) else { return }
        player.pause()
        clearPlaybackEnd()
        player.seek(to: viewModel.seekTarget(for: time), toleranceBefore: .zero, toleranceAfter: .zero)
        viewModel.playbackTimeChanged(to: time.seconds)
        if viewModel.showsWaveform {
            viewModel.waveform.follow(playhead: time, width: Double(waveformView.bounds.width))
        }
    }

    func seek(to seconds: Double) {
        clearPlaybackEnd()
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 1_000), toleranceBefore: .zero, toleranceAfter: .zero)
        viewModel.playbackTimeChanged(to: seconds)
    }
}

extension JobDetailViewController: NSSplitViewDelegate {
    /// The player is shown or hidden only by Hide Player, never collapsed
    /// by the split view (which would hide it behind our back).
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        false
    }
}

private extension Double {
    func clamped(_ low: Double, _ high: Double) -> Double {
        Swift.min(Swift.max(self, low), high)
    }
}
