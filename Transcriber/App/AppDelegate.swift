import AppKit
import JobQueue

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let environment = AppEnvironment()
    private var mainWindowController: MainWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var activityWindowController: ActivityWindowController?
    private var statusPresenter: AppStatusPresenter?
    private var queueViewModel: JobQueueViewModel?
    /// Files opened before the window existed (e.g. dropped on the Dock icon at launch).
    private var pendingOpenedURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenuBuilder.makeMainMenu()

        let queueViewModel = JobQueueViewModel(
            queue: environment.jobQueue, settingsStore: environment.settingsStore, apiKeyStore: environment.apiKeyStore,
            library: environment.modelLibrary
        )
        self.queueViewModel = queueViewModel
        let windowController = MainWindowController(
            queueViewModel: queueViewModel,
            activityViewModel: environment.activityViewModel,
            waveformLoader: environment.waveformLoader,
            spellChecker: environment.spellChecker,
            videoFramesLoader: environment.videoFramesLoader,
            openSettings: { [weak self] pane in self?.showSettings(pane: pane) },
            showActivity: { [weak self] in self?.showActivity(nil) }
        )
        windowController.showWindow(nil)
        mainWindowController = windowController
        queueViewModel.addFiles(pendingOpenedURLs)
        pendingOpenedURLs = []
        statusPresenter = AppStatusPresenter(viewModel: environment.activityViewModel)

        #if DEBUG
        if let directory = DebugSnapshotRenderer.requestedDirectory, DebugSnapshotRenderer.holdsForCapture {
            NSApp.activate()
            DebugSnapshotRenderer.hold(windowController.window, as: "main-empty", in: directory)
            if let media = DebugSnapshotRenderer.requestedMedia {
                DebugSnapshotRenderer.transcribe(media, with: queueViewModel, main: windowController, to: directory) {
                    showActivity(nil)
                    DebugSnapshotRenderer.hold(activityWindowController?.window, as: "activity-running", in: directory)
                }
            }
            showActivity(nil)
            showSettings(nil)
            DebugSnapshotRenderer.holdAll(main: windowController, activity: activityWindowController, settings: settingsWindowController, in: directory)
            NSApp.terminate(nil)
            return
        }
        if let directory = DebugSnapshotRenderer.requestedDirectory {
            if let media = DebugSnapshotRenderer.requestedMedia {
                DebugSnapshotRenderer.transcribe(media, with: queueViewModel, main: windowController, to: directory)
                showActivity(nil)
                if let activityWindowController {
                    DebugSnapshotRenderer.renderActivity(activityWindowController, to: directory)
                }
            }
            showSettings(nil)
            if let settingsWindowController {
                DebugSnapshotRenderer.render(settings: settingsWindowController, main: windowController, to: directory)
            }
            NSApp.terminate(nil)
            return
        }
        #endif

        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Settings and Activity can still be visible after the main window closes.
        showMainWindow(sender)
        return false
    }

    @objc func showMainWindow(_ sender: Any?) {
        guard let mainWindowController else { return }
        NSApp.activate()
        if let window = mainWindowController.window, window.isMiniaturized {
            window.deminiaturize(sender)
        }
        mainWindowController.showWindow(sender)
    }

    @objc func showAddFiles(_ sender: Any?) {
        showMainWindow(sender)
        mainWindowController?.addFiles(sender)
    }

    /// "Open With", files dropped on the Dock icon, `open -a Transcriber file`.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let queueViewModel {
            showMainWindow(application)
            queueViewModel.addFiles(urls)
        } else {
            pendingOpenedURLs += urls
        }
    }

    /// Asks about unsaved subtitle edits, then stops work and frees the
    /// model: ggml aborts at exit if Metal buffers are still allocated.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        mainWindowController?.finishEditingTimeField()
        var savesFirst = false
        if let queueViewModel, !queueViewModel.unsavedJobIDs.isEmpty {
            switch askToSaveBeforeQuitting(count: queueViewModel.unsavedJobIDs.count) {
            case .alertFirstButtonReturn: savesFirst = true
            case .alertSecondButtonReturn: break
            default: return .terminateCancel
            }
        }
        if let queueViewModel, queueViewModel.isRunning, !confirmsQuittingWhileRunning() {
            return .terminateCancel
        }
        let queue = environment.jobQueue
        let queueViewModel = queueViewModel
        Task {
            if savesFirst, let queueViewModel {
                do {
                    try await queueViewModel.saveAllSubtitles()
                } catch {
                    NSAlert(error: error).runModal()
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            await queue.shutDown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Hours of recognition should not end with a slip on ⌘Q.
    private func confirmsQuittingWhileRunning() -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Quit while files are being processed?")
        alert.informativeText = String(localized: "Progress on unfinished files is lost.")
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func askToSaveBeforeQuitting(count: Int) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = count == 1
            ? String(localized: "Save the edited subtitles before quitting?")
            : String(localized: "Save edited subtitles of \(count) files before quitting?")
        alert.informativeText = String(localized: "Your edits are lost if you don't save them.")
        alert.addButton(withTitle: String(localized: "Save All"))
        alert.addButton(withTitle: String(localized: "Don't Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    @objc func showActivity(_ sender: Any?) {
        if activityWindowController == nil {
            activityWindowController = ActivityWindowController(viewModel: environment.activityViewModel)
        }
        activityWindowController?.showWindow(nil)
    }

    @objc func showSettings(_ sender: Any?) {
        showSettings(pane: nil)
    }

    private func showSettings(pane: SettingsWindowController.Pane?) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                viewModel: SettingsViewModel(
                    store: environment.settingsStore, apiKeyStore: environment.apiKeyStore,
                    library: environment.modelLibrary, downloader: environment.modelDownloader
                ),
                shortcutsViewModel: ShortcutsViewModel()
            )
            settingsWindowController?.window?.center()  // later it stays where it was put
        }
        environment.modelLibrary.reload()  // pick up models installed since the last look
        if let pane {
            settingsWindowController?.selectPane(pane)
        }
        settingsWindowController?.showWindow(nil)
    }
}
