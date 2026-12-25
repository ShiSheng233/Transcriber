import Foundation
import TranscriberCore

struct WebVTTDocument: Sendable {
    struct Cue: Sendable {
        let segment: TimedText
        let identifier: String?
        let settings: String?
    }

    struct Block: Sendable {
        let beforeCue: Int
        let text: String
    }

    let header: String
    private(set) var cues: [Cue] = []
    private(set) var blocks: [Block] = []

    init?(lines: [String], timing: (String) throws -> (AudioTime, AudioTime)?) rethrows {
        guard let first = lines.first, Self.startsBlock(first, with: "WEBVTT") else { return nil }
        var groups = lines.split { $0.trimmingCharacters(in: .whitespaces).isEmpty }.makeIterator()
        header = groups.next()?.joined(separator: "\n") ?? first
        while let group = groups.next(), let firstLine = group.first {
            if !Self.startsBlock(firstLine, with: "NOTE"), let cue = try Self.cue(in: group, timing: timing) {
                cues.append(cue)
            } else {
                blocks.append(Block(beforeCue: cues.count, text: group.joined(separator: "\n")))
            }
        }
    }

    private static func startsBlock(_ line: String, with signature: String) -> Bool {
        line == signature || line.hasPrefix(signature + " ") || line.hasPrefix(signature + "\t")
    }

    private static func cue(
        in lines: ArraySlice<String>, timing: (String) throws -> (AudioTime, AudioTime)?
    ) rethrows -> Cue? {
        var timingIndex = lines.startIndex
        if !lines[timingIndex].contains("-->") { timingIndex += 1 }
        guard lines.indices.contains(timingIndex), timingIndex + 1 < lines.endIndex,
              let (start, end) = try timing(lines[timingIndex]), end > start else { return nil }
        let line = lines[timingIndex]
        let settings = line.range(of: "-->").map {
            line[$0.upperBound...].drop(while: \.isWhitespace).drop(while: { !$0.isWhitespace })
        }
        return Cue(segment: TimedText(start: start, end: end, text: lines[(timingIndex + 1)...].joined(separator: "\n")),
                   identifier: timingIndex == lines.startIndex ? nil : lines.first,
                   settings: settings.flatMap { $0.isEmpty ? nil : String($0) })
    }

    func cueMatches(for segments: [TimedText], payloads: [String]) -> [Int: Int] {
        let cueIndices = cues.indices.sorted { cues[$0].segment.start < cues[$1].segment.start }
        if segments.count == cues.count {
            return Dictionary(uniqueKeysWithValues: zip(segments.indices, cueIndices))
        }

        let timeMatches = Self.orderedMatches(
            from: cueIndices.indices, to: segments.indices,
            sourceKey: { TimeRange(cues[cueIndices[$0]].segment) }, destinationKey: { TimeRange(segments[$0]) }
        )
        var matches = timeMatches
        var nextCue = 0
        var nextSegment = 0
        // Text can recover retimed cues, but must not cross an exact timing match.
        for (segmentIndex, cueIndex) in timeMatches.sorted(by: { $0.key < $1.key }) + [(segments.count, cues.count)] {
            let textMatches = Self.orderedMatches(
                from: nextCue..<cueIndex, to: nextSegment..<segmentIndex,
                sourceKey: { cues[cueIndices[$0]].segment.text }, destinationKey: { payloads[$0] }
            )
            matches.merge(textMatches) { existing, _ in existing }
            nextCue = cueIndex + 1
            nextSegment = segmentIndex + 1
        }
        return matches.mapValues { cueIndices[$0] }
    }

    func blocksByDestination(matching cuesByDestination: [Int: Int], end: Int) -> [Int: [String]] {
        var nextDestinations = Array(repeating: end, count: cues.count)
        let destinationsByCue = Dictionary(uniqueKeysWithValues: cuesByDestination.map { ($0.value, $0.key) })
        var destination = end
        for index in cues.indices.reversed() {
            destination = destinationsByCue[index] ?? destination
            nextDestinations[index] = destination
        }
        var result: [Int: [String]] = [:]
        for block in blocks {
            let index = block.beforeCue
            let destination = index == 0 ? 0 : index == cues.count ? end : nextDestinations[index]
            result[destination, default: []].append(block.text)
        }
        return result
    }

    private static func orderedMatches<Key: Hashable>(
        from source: Range<Int>, to destination: Range<Int>, sourceKey: (Int) -> Key, destinationKey: (Int) -> Key
    ) -> [Int: Int] {
        var candidates = Dictionary(grouping: source, by: sourceKey).mapValues { $0[...] }
        var matches: [Int: Int] = [:]
        var nextSource = source.lowerBound
        for index in destination {
            let key = destinationKey(index)
            guard var remaining = candidates[key] else { continue }
            remaining = remaining.drop(while: { $0 < nextSource })
            if let match = remaining.popFirst() {
                matches[index] = match
                nextSource = match + 1
            }
            candidates[key] = remaining
        }
        return matches
    }

    private struct TimeRange: Hashable {
        let startMilliseconds: Int
        let endMilliseconds: Int

        init(_ segment: TimedText) {
            startMilliseconds = segment.start.milliseconds
            endMilliseconds = segment.end.milliseconds
        }
    }
}
