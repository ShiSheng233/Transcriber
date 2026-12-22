import AppKit
import JobQueue
import UserNotifications

/// Shows the queue outside the window: a progress bar and a count of
/// remaining files on the Dock icon, and a notification when the queue
/// finishes while the app is in the background.
final class AppStatusPresenter {
    private let viewModel: ActivityViewModel
    private let progressBar = NSProgressIndicator()
    private let dockView: NSView
    private var binder: ObservationBinder?
    /// A run is going whose end has not been announced. Two runs in a row can
    /// have equal summaries, so the summary itself cannot tell them apart.
    private var awaitsRunEnd = false

    init(viewModel: ActivityViewModel) {
        self.viewModel = viewModel

        let iconView = NSImageView(image: NSApp.applicationIconImage)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        dockView = NSView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        dockView.addSubview(iconView)
        dockView.addSubview(progressBar)
        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: dockView.topAnchor),
            iconView.bottomAnchor.constraint(equalTo: dockView.bottomAnchor),
            iconView.leadingAnchor.constraint(equalTo: dockView.leadingAnchor),
            iconView.trailingAnchor.constraint(equalTo: dockView.trailingAnchor),
            progressBar.leadingAnchor.constraint(equalTo: dockView.leadingAnchor, constant: 10),
            progressBar.trailingAnchor.constraint(equalTo: dockView.trailingAnchor, constant: -10),
            progressBar.bottomAnchor.constraint(equalTo: dockView.bottomAnchor, constant: -8),
        ])
        binder = ObservationBinder { [weak self] in self?.render() }
    }

    private func render() {
        let dockTile = NSApp.dockTile
        if let fraction = viewModel.queueFraction {
            progressBar.doubleValue = fraction
            dockView.frame = NSRect(origin: .zero, size: dockTile.size)
            dockTile.contentView = dockView
            dockTile.badgeLabel = viewModel.remainingFileCount > 1 ? "\(viewModel.remainingFileCount)" : nil
        } else {
            dockTile.contentView = nil
            dockTile.badgeLabel = nil
        }
        dockTile.display()

        let finishedRun = viewModel.finishedRun
        if viewModel.isBusy {
            awaitsRunEnd = true
        } else if awaitsRunEnd, let finishedRun {
            awaitsRunEnd = false
            notify(finishedRun)
        }
    }

    private func notify(_ run: ActivityViewModel.RunSummary) {
        guard !NSApp.isActive, run.completed + run.failed > 0 else {
            return
        }
        let title = run.failed == 0 ? String(localized: "Subtitles Ready") : String(localized: "Transcription Finished")
        let body = run.failed == 0
            ? (run.completed == 1 ? String(localized: "1 file done.") : String(localized: "\(run.completed) files done."))
            : String(localized: "\(run.completed) done, \(run.failed) failed.")
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else {
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
