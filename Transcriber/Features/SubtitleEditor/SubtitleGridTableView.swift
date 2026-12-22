import AppKit

/// The editor's grid. While it has focus the waveform's playback keys
/// (Space, Q/E/D/W, S) run the same commands as the menu, so lines can be
/// checked by ear without leaving the grid; the edit box and the time
/// fields are their own responders and keep their keys for typing. The
/// arrow keys stay the table's: they move the selection, which seeks.
/// Return edits the line's text and Delete deletes the selected lines.
final class SubtitleGridTableView: NSTableView {
    var onReturn: () -> Void = {}

    /// The context menu's commands act on the selection, so a click outside
    /// it selects the clicked row first, as in Finder.
    override func menu(for event: NSEvent) -> NSMenu? {
        let clicked = row(at: convert(event.locationInWindow, from: nil))
        if clicked >= 0, !selectedRowIndexes.contains(clicked) {
            selectRowIndexes([clicked], byExtendingSelection: false)
        }
        return super.menu(for: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            switch event.specialKey {
            case .carriageReturn?, .enter?:
                onReturn()
                return
            case .delete?, .deleteForward?, .backspace?:
                NSApp.sendAction(#selector(SubtitleEditorCommands.deleteLines(_:)), to: nil, from: self)
                return
            default:
                break
            }
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              event.specialKey == nil,
              let action = event.charactersIgnoringModifiers.flatMap(SubtitleEditorMenu.playbackKeyAction(for:))
        else {
            super.keyDown(with: event)
            return
        }
        NSApp.sendAction(action, to: nil, from: self)
    }
}
