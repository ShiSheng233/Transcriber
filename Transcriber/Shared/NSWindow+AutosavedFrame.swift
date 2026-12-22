import AppKit

extension NSWindow {
    /// Puts the window where the user left it, or in the middle of the
    /// screen the first time, and remembers its frame from then on.
    func placeWithAutosavedFrame(named name: String) {
        if !setFrameUsingName(name) {
            center()
        }
        setFrameAutosaveName(name)
    }
}
