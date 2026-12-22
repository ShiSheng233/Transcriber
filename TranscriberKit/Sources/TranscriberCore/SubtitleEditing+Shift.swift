extension SubtitleEditing {
    /// Which times a shift moves (Aegisub's Shift Times "Affect").
    public enum TimeEdges: Sendable, CaseIterable {
        case both
        case start
        case end
    }

    /// Moves the chosen lines' times by `offset` (negative is earlier). Times
    /// never go below zero, and a line whose start would pass its end keeps
    /// zero length. The list stays sorted; the moved lines stay selected.
    public static func shift(_ indices: [Int], by offset: AudioTime, changing edges: TimeEdges, in lines: [TimedText]) -> Outcome {
        let moved = shiftedTimes(indices, by: offset, changing: edges, in: lines)
        return sortedByStart(moved, keeping: indices)
    }

    /// Keeps the original row order for drag previews and for commands
    /// that need to track a different selection through the final sort.
    public static func shiftedTimes(_ indices: [Int], by offset: AudioTime, changing edges: TimeEdges, in lines: [TimedText]) -> [TimedText] {
        let chosen = Set(indices)
        return lines.enumerated().map { index, line -> TimedText in
            guard chosen.contains(index) else {
                return line
            }
            var line = line
            // Bound the displacement before adding it. A shift of both
            // edges must preserve the duration even at the upper limit.
            let room = max(AudioTime.maximumSubtitleTime - line.end, .zero)
            switch edges {
            case .both:
                let duration = line.end - line.start
                line.start = max(line.start + min(offset, room), .zero)
                line.end = line.start + duration
            case .start:
                line.start = max(line.start + min(offset, line.end - line.start), .zero)
            case .end:
                line.end = max(line.end + min(offset, room), line.start)
            }
            return line
        }
    }
}
