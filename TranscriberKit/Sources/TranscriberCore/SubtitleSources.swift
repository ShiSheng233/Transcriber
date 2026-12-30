/// Finds each line's text before the language model changed it, for showing
/// the original next to the translation.
public enum SubtitleSources {
    /// Simultaneous speakers can share both endpoints. Match those cues in
    /// file order instead of repeating the first speaker for every translation.
    public static func exactIndices(of lines: [TimedText], in originals: [TimedText]) -> [Int?] {
        var first: [TimeKey: Int] = [:]
        var next: [Int: Int] = [:]
        for index in originals.indices.reversed() {
            if let later = first.updateValue(index, forKey: TimeKey(originals[index])) { next[index] = later }
        }
        return lines.map { line in
            let key = TimeKey(line)
            guard let index = first[key] else { return nil }
            if let later = next[index] { first[key] = later }
            return index
        }
    }

    /// The original of each line: the original line with the same times, or
    /// else the original lines whose middle falls inside it, joined by a
    /// line break; `nil` when none does (a line added by hand).
    public static func originals(of lines: [TimedText], in originalLines: [TimedText]) -> [String?] {
        guard !originalLines.isEmpty else {
            return Array(repeating: nil, count: lines.count)
        }
        let indices = exactIndices(of: lines, in: originalLines)
        // Most files need only exact matches. Build the midpoint index once,
        // on the first retimed line, even when every cue was shifted.
        lazy var midpoints = MidpointIndex(originalLines)
        return lines.enumerated().map { index, line in
            if let exact = indices[index] { return originalLines[exact].text }
            guard line.start < line.end else { return nil }
            return midpoints.text(in: line.start..<line.end)
        }
    }

    private struct MidpointIndex {
        let originals: [TimedText]
        let entries: [(time: AudioTime, index: Int)]

        init(_ originals: [TimedText]) {
            self.originals = originals
            entries = originals.enumerated().map { index, line in
                let half = (line.end - line.start).samples / 2
                return (time: line.start + AudioTime(samples: half), index: index)
            }.sorted { $0.time < $1.time }
        }

        func text(in interval: Range<AudioTime>) -> String? {
            let first = lowerBound(interval.lowerBound)
            guard first < entries.count, entries[first].time < interval.upperBound else { return nil }
            let end = lowerBound(interval.upperBound)
            if end == first + 1 { return originals[entries[first].index].text }
            // Overlapping cues can have midpoints in a different order than
            // their starts. Equal starts keep the order in the source file.
            let matches = entries[first..<end].sorted {
                (originals[$0.index].start, $0.index) < (originals[$1.index].start, $1.index)
            }
            return matches.map { originals[$0.index].text }.joined(separator: "\n")
        }

        private func lowerBound(_ time: AudioTime) -> Int {
            var low = 0
            var high = entries.count
            while low < high {
                let middle = (low + high) / 2
                if entries[middle].time < time { low = middle + 1 } else { high = middle }
            }
            return low
        }
    }

    private struct TimeKey: Hashable {
        let start: AudioTime
        let end: AudioTime

        init(_ line: TimedText) {
            start = line.start
            end = line.end
        }
    }
}
