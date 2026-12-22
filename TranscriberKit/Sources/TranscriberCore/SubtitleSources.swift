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
        lazy var byMiddle = originalLines.sorted { $0.start < $1.start }
        return lines.enumerated().map { index, line in
            if let exact = indices[index] { return originalLines[exact].text }
            let inside = byMiddle.filter { original in
                let middle = original.start + AudioTime(samples: (original.end - original.start).samples / 2)
                return line.start <= middle && middle < line.end
            }
            return inside.isEmpty ? nil : inside.map(\.text).joined(separator: "\n")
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
