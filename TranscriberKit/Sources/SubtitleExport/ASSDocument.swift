import TranscriberCore

/// An Advanced SubStation Alpha file with a default style, and a smaller
/// grey one for the originals of bilingual subtitles.
///
/// Not part of the original pipeline. Text is escaped so it cannot start
/// override blocks: braces become full-width, newlines become `\N`.
struct ASSDocument {
    private static let playResX = 1920
    private static let playResY = 1080
    private static let verticalMargin = 48
    private static let movementInset = playResX / 4

    private static let styles = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(playResX)
        PlayResY: \(playResY)
        WrapStyle: 0
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, \
        Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, \
        Alignment, MarginL, MarginR, MarginV, Encoding
        \(subtitleStyle("Default", alignment: 2))
        Style: Original,PingFang SC,44,&H00D0D0D0,&H000000FF,&H00000000,&H64000000,\
        0,0,0,0,100,100,0,0,1,2,1,2,40,40,\(verticalMargin),1
        """

    private static let events = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """

    let segments: [TimedText]
    /// One per segment; an original follows its line in the Original style.
    var originals: [String?] = []
    var spatial = false

    var text: String {
        let spatialStyles = spatial ? "\n" + Self.subtitleStyle("Left", alignment: 1)
            + "\n" + Self.subtitleStyle("Right", alignment: 3) : ""
        return Self.styles + spatialStyles + "\n\n" + Self.events + segments.enumerated().map { index, segment in
            let start = SubtitleTimestamp.ass(segment.start)
            let end = SubtitleTimestamp.ass(segment.end)
            let (style, positioning) = Self.positioning(for: spatial ? segment.spatialPlacement : nil)
            var text = positioning + Self.escaped(segment.text)
            if originals.indices.contains(index), let original = originals[index] {
                text += "\\N{\\rOriginal}" + Self.escaped(original)
            }
            return "Dialogue: 0,\(start),\(end),\(style),,0,0,0,,\(text)\n"
        }.joined()
    }

    private static func subtitleStyle(_ name: String, alignment: Int) -> String {
        "Style: \(name),PingFang SC,64,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,"
            + "0,0,0,0,100,100,0,0,1,3,1,\(alignment),40,40,\(verticalMargin),1"
    }

    private static func positioning(for placement: SpatialPlacement?) -> (style: String, override: String) {
        guard let placement else { return ("Default", "") }
        if placement.isMoving {
            let y = playResY - verticalMargin
            return ("Default", "{\\move(\(x(for: placement.startPan)),\(y),\(x(for: placement.endPan)),\(y))}")
        }
        switch placement.earChannel {
        case .left: return ("Left", "")
        case .right: return ("Right", "")
        case .center, .dual: return ("Default", "")
        }
    }

    private static func x(for pan: Double) -> Int {
        let center = playResX / 2
        return center + Int((Double(center - movementInset) * min(max(pan, -1), 1)).rounded())
    }

    private static func escaped(_ text: String) -> String {
        text
            .replacing("{", with: "｛")
            .replacing("}", with: "｝")
            // Outside overrides these are line breaks and a hard space.
            // Protect literal text before inserting our own line breaks.
            .replacing(/\\(?=[Nnh])/, with: "＼")
            .replacing("\r\n", with: "\\N")
            .replacing("\n", with: "\\N")
            .replacing("\r", with: "\\N")
    }
}
