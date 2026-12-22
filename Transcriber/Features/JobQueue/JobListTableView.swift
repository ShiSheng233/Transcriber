import AppKit

/// The queue's table: Delete removes the selected file, as in other Mac lists.
final class JobListTableView: NSTableView {
    var onDelete: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        let isPlain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        switch event.specialKey {
        case .delete? where isPlain, .deleteForward? where isPlain, .backspace? where isPlain:
            onDelete()
        default:
            super.keyDown(with: event)
        }
    }
}
