import TranscriberCore

/// Renders segments as subtitle file text. SRT, VTT, LRC and TXT reproduce the
/// original `SubWriter` byte for byte, except that VTT starts with the standard
/// `WEBVTT` header instead of the original's `WebVTT`. Lines end with "\n".
///
/// Bilingual files (not in the original) put each line's original under it:
/// on the next line of the cue in SRT, VTT and TXT, as a second lyric with
/// the same time in LRC, and in a smaller grey style in ASS.
public enum SubtitleRenderer {
    /// - Parameter originals: one per segment, written under it; `nil`
    ///   entries, and originals equal to their line, add nothing.
    /// - Parameter existingVTT: the WebVTT document whose metadata should be retained on save.
    public static func render(
        _ segments: [TimedText], as format: SubtitleFormat, originals: [String?] = [],
        preserving existingVTT: String? = nil, spatialASS: Bool = false
    ) -> String {
        let originals = segments.indices.map { index -> String? in
            guard originals.indices.contains(index), let original = originals[index],
                  !original.isEmpty, original != segments[index].text else {
                return nil
            }
            return original
        }
        return switch format {
        case .srt: srt(segments, originals)
        case .vtt: vtt(segments, originals, preserving: existingVTT)
        case .lrc: lrc(segments, originals)
        case .ass: ASSDocument(segments: segments, originals: originals, spatial: spatialASS).text
        case .txt: segments.indices.map { "\(stacked(segments[$0].text, under: originals[$0]))\n" }.joined()
        }
    }

    /// The line, then its original on the next line.
    private static func stacked(_ text: String, under original: String?) -> String {
        original.map { "\(text)\n\($0)" } ?? text
    }

    private static func srt(_ segments: [TimedText], _ originals: [String?]) -> String {
        numberedCues(segments, originals, millisecondSeparator: ",")
    }

    private static func vtt(_ segments: [TimedText], _ originals: [String?], preserving existing: String?) -> String {
        guard let existing, let document = SubtitleParser.webVTTDocument(in: existing) else {
            return "WEBVTT\n\n" + numberedCues(segments, originals, millisecondSeparator: ".")
        }
        let payloads = segments.indices.map { payload(segments[$0].text, under: originals[$0]) }
        let matches = document.cueMatches(for: segments, payloads: payloads)
        let blocks = document.blocksByDestination(matching: matches, end: segments.count)
        var rendered = [document.header]
        for (index, segment) in segments.enumerated() {
            rendered.append(contentsOf: blocks[index] ?? [])
            let cue = matches[index].map { document.cues[$0] }
            let identifier = cue?.identifier.map { "\($0)\n" } ?? ""
            let timing = timingLine(segment, millisecondSeparator: ".") + (cue?.settings ?? "")
            rendered.append("\(identifier)\(timing)\n\(payloads[index])")
        }
        rendered.append(contentsOf: blocks[segments.count] ?? [])
        return rendered.joined(separator: "\n\n") + "\n\n"
    }

    private static func numberedCues(_ segments: [TimedText], _ originals: [String?], millisecondSeparator: String) -> String {
        segments.enumerated().map { index, segment in
            let timing = timingLine(segment, millisecondSeparator: millisecondSeparator)
            return "\(index + 1)\n\(timing)\n\(payload(segment.text, under: originals[index]))\n\n"
        }.joined()
    }

    private static func timingLine(_ segment: TimedText, millisecondSeparator: String) -> String {
        let start = SubtitleTimestamp.hoursMinutesSeconds(segment.start, millisecondSeparator: millisecondSeparator)
        let end = SubtitleTimestamp.hoursMinutesSeconds(segment.end, millisecondSeparator: millisecondSeparator)
        return "\(start) --> \(end)"
    }

    private static func payload(_ text: String, under original: String?) -> String {
        let text = stacked(text, under: original)
        // A blank line terminates a cue. Pasted blank lines would discard
        // everything after them on reimport, including the original.
        return text.contains(where: \.isNewline)
            ? text.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }.joined(separator: "\n")
            : text
    }

    /// Each line gets a start tag; an end tag follows unless it would repeat
    /// the next line's start tag. An original is a second line with the same
    /// start tag, which lyric players show together.
    private static func lrc(_ segments: [TimedText], _ originals: [String?]) -> String {
        // A lyric occupies one physical line, even for multiline imports.
        func lyric(_ text: String) -> String {
            text.contains(where: \.isNewline) ? text.split(whereSeparator: \.isNewline).joined(separator: " ") : text
        }
        return segments.enumerated().map { index, segment in
            let start = SubtitleTimestamp.lrc(segment.start)
            let end = SubtitleTimestamp.lrc(segment.end)
            var lines = "[\(start)]\(lyric(segment.text))\n"
            if let original = originals[index] {
                lines += "[\(start)]\(lyric(original))\n"
            }
            let nextStart = segments.indices.contains(index + 1) ? SubtitleTimestamp.lrc(segments[index + 1].start) : nil
            if end != nextStart {
                lines += "[\(end)]\n"
            }
            return lines
        }.joined()
    }
}
