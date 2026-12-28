import AppKit

/// The settings window, laid out as the HIG describes for macOS: a fixed
/// toolbar of panes, the pane's name as the window title, minimize and zoom
/// dimmed, and the last viewed pane restored.
final class SettingsWindowController: NSWindowController {
    enum Pane: String {
        case general, output, models, llm, shortcuts
    }

    init(viewModel: SettingsViewModel, shortcutsViewModel: ShortcutsViewModel) {
        let tabs = SettingsTabViewController()
        let panes: [(Pane, NSViewController, String)] = [
            (.general, GeneralSettingsViewController(viewModel: viewModel, title: String(localized: "General")), "gearshape"),
            (.output, OutputSettingsViewController(viewModel: viewModel, title: String(localized: "Output")), "doc.text"),
            (.models, ModelsSettingsViewController(viewModel: viewModel, title: String(localized: "Models")), "shippingbox"),
            (.llm, LLMSettingsViewController(viewModel: viewModel, title: String(localized: "LLM")), "sparkles"),
            (.shortcuts, ShortcutsSettingsViewController(viewModel: shortcutsViewModel, title: String(localized: "Shortcuts")), "keyboard"),
        ]
        for (id, pane, symbol) in panes {
            // Build the form now so its size is known before the first visit;
            // otherwise that size arrives while the pane loads, and the window
            // snaps to it instead of animating.
            pane.loadViewIfNeeded()
            let item = NSTabViewItem(viewController: pane)
            item.identifier = id.rawValue
            item.label = pane.title ?? ""
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: pane.title)
            tabs.addTabViewItem(item)
        }

        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]  // no minimize or zoom
        window.toolbarStyle = .preference
        super.init(window: window)
        tabs.restoreSelectedPane()
    }

    func selectPane(_ pane: Pane) {
        guard let tabs = window?.contentViewController as? SettingsTabViewController,
              let index = tabs.tabViewItems.firstIndex(where: { $0.identifier as? String == pane.rawValue }) else { return }
        tabs.selectedTabViewItemIndex = index
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SettingsWindowController is created in code")
    }
}

/// Switches panes instantly (no crossfade), then animates only the window's
/// height, keeping its top edge in place, as system apps do.
final class SettingsTabViewController: NSTabViewController {
    private static let selectedPaneKey = "SettingsSelectedPane"

    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        super.init(nibName: nibName, bundle: bundle)
        tabStyle = .toolbar
        transitionOptions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SettingsTabViewController is created in code")
    }

    func restoreSelectedPane() {
        let index = UserDefaults.standard.integer(forKey: Self.selectedPaneKey)
        if tabViewItems.indices.contains(index) {
            selectedTabViewItemIndex = index
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        UserDefaults.standard.set(selectedTabViewItemIndex, forKey: Self.selectedPaneKey)
        if let pane = tabViewItem?.viewController {
            fitWindow(to: pane.preferredContentSize, animated: view.window?.isVisible == true)
        }
    }

    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        if viewController == tabViewItems[selectedTabViewItemIndex].viewController {
            fitWindow(to: viewController.preferredContentSize, animated: false)
        }
    }

    private func fitWindow(to contentSize: NSSize, animated: Bool) {
        guard let window = view.window, contentSize.height > 0 else {
            return
        }
        var newFrame = window.frame
        newFrame.size = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
        newFrame.origin.y = window.frame.maxY - newFrame.height
        if let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame {
            newFrame.size.height = min(newFrame.height, visibleFrame.height)
            let top = min(window.frame.maxY, visibleFrame.maxY)
            newFrame.origin.y = max(visibleFrame.minY, top - newFrame.height)
        }
        if newFrame != window.frame {
            window.setFrame(newFrame, display: true, animate: animated)
        }
    }
}
