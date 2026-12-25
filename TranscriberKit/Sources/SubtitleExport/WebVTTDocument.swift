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
        var matches: [Int: Int] = [:]
        var usedCues: Set<Int> = []

        func match<Key: Hashable>(sourceKey: (Int) -> Key, destinationKey: (Int) -> Key) {
            let remaining = cueIndices.reversed().filter { !usedCues.contains($0) }
            var candidates = Dictionary(grouping: remaining, by: sourceKey)
            for index in segments.indices where matches[index] == nil {
                if let cueIndex = candidates[destinationKey(index)]?.popLast() {
                    matches[index] = cueIndex
                    usedCues.insert(cueIndex)
                }
            }
        }

        match(sourceKey: { CueContent(cues[$0].segment, text: cues[$0].segment.text) },
              destinationKey: { CueContent(segments[$0], text: payloads[$0]) })
        match(sourceKey: { cues[$0].segment.text }, destinationKey: { payloads[$0] })
        match(sourceKey: { TimeRange(cues[$0].segment) }, destinationKey: { TimeRange(segments[$0]) })

        if segments.count == cues.count {
            for (index, cueIndex) in cueIndices.enumerated() where matches[index] == nil && !usedCues.contains(cueIndex) {
                matches[index] = cueIndex
            }
        }
        return matches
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

    private struct CueContent: Hashable {
        let times: TimeRange
        let text: String

        init(_ segment: TimedText, text: String) {
            self.times = TimeRange(segment)
            self.text = text
        }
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
