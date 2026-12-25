import Foundation
import Testing
import TranscriberCore
@testable import SubtitleExport

/// Expected files come from the original SubWriter
/// (Tools/parity/make_subtitle_fixture.py).
struct SubtitleRendererTests {
    private struct Segment: Decodable {
        let start: Int
        let end: Int
        let text: String
    }

    @Test(arguments: [SubtitleFormat.srt, .lrc, .txt])
    func matchesOriginalWriter(_ format: SubtitleFormat) throws {
        let rendered = SubtitleRenderer.render(try Self.segments(), as: format)
        #expect(rendered == (try Self.expected(format)))
    }

    @Test func vttDiffersFromOriginalOnlyInTheStandardHeader() throws {
        let rendered = SubtitleRenderer.render(try Self.segments(), as: .vtt)
        let original = try Self.expected(.vtt)
        #expect(original.hasPrefix("WebVTT\n"))
        #expect(rendered == "WEBVTT" + original.dropFirst("WebVTT".count))
    }

    @Test func assEscapesOverrideBracesAndNewlines() {
        let segment = TimedText(start: AudioTime(milliseconds: 3_723_456), end: AudioTime(milliseconds: 3_725_000), text: "{\\b1}一\n二")
        let rendered = SubtitleRenderer.render([segment], as: .ass)
        #expect(rendered.hasSuffix("Dialogue: 0,1:02:03.45,1:02:05.00,Default,,0,0,0,,｛\\b1｝一\\N二\n"))
    }

    @Test func assKeepsLiteralControlSequencesAndCarriageReturnsInOneEvent() {
        let segment = TimedText(start: .zero, end: AudioTime(seconds: 1), text: "C:\\new\\Notes\\home\rnext")
        let rendered = SubtitleRenderer.render([segment], as: .ass, originals: ["one\r\ntwo"])
        #expect(rendered.hasSuffix(",,C:＼new＼Notes＼home\\Nnext\\N{\\rOriginal}one\\Ntwo\n"))
    }

    @Test(arguments: [SubtitleFormat.srt, .vtt])
    func pastedBlankLinesDoNotEndTheCueEarly(_ format: SubtitleFormat) {
        let segment = TimedText(start: .zero, end: AudioTime(seconds: 1), text: "\nfirst\r\n \t\r\nsecond\n\n")
        let rendered = SubtitleRenderer.render([segment], as: format, originals: ["source"])
        #expect(SubtitleParser.parse(rendered).map(\.text) == ["first\nsecond\nsource"])
    }

    @Test func eachMultilineLyricHasASingleTimestamp() {
        let segment = TimedText(start: .zero, end: AudioTime(seconds: 1), text: "first\nsecond")
        let rendered = SubtitleRenderer.render([segment], as: .lrc, originals: ["one\r\ntwo\rthree"])
        #expect(rendered == "[00:00.00]first second\n[00:00.00]one two three\n[00:01.00]\n")
    }

    private static let bilingual = [
        TimedText(start: .zero, end: AudioTime(seconds: 1), text: "你好"),
        TimedText(start: AudioTime(seconds: 2), end: AudioTime(seconds: 3), text: "谢谢"),
        TimedText(start: AudioTime(seconds: 3), end: AudioTime(seconds: 4), text: "同じ"),
    ]
    private static let originals: [String?] = ["こんにちは", nil, "同じ"]

    @Test func bilingualCuesPutTheOriginalOnTheNextLine() {
        let rendered = SubtitleRenderer.render(Self.bilingual, as: .srt, originals: Self.originals)
        #expect(rendered.contains("00:00:00,000 --> 00:00:01,000\n你好\nこんにちは\n\n"))
        #expect(rendered.contains("00:00:02,000 --> 00:00:03,000\n谢谢\n\n"))  // no original
        #expect(rendered.contains("00:00:03,000 --> 00:00:04,000\n同じ\n\n"))  // same as the line: not repeated
    }

    @Test func bilingualLyricsRepeatTheStartTime() {
        let rendered = SubtitleRenderer.render(Self.bilingual, as: .lrc, originals: Self.originals)
        #expect(rendered.hasPrefix("[00:00.00]你好\n[00:00.00]こんにちは\n[00:01.00]\n[00:02.00]谢谢\n"))
    }

    @Test func bilingualASSUsesTheOriginalStyle() {
        let rendered = SubtitleRenderer.render(Self.bilingual, as: .ass, originals: Self.originals)
        #expect(rendered.contains("Style: Original,"))
        #expect(rendered.contains(",,你好\\N{\\rOriginal}こんにちは\n"))
    }

    @Test func spatialASSAddsStylesAndMovesOnlyMovingCues() {
        func cue(_ text: String, _ placement: SpatialPlacement?) -> TimedText {
            TimedText(start: .zero, end: AudioTime(seconds: 1), text: text, spatialPlacement: placement)
        }
        let segments = [
            cue("Left cue", .init(startPan: -1, endPan: -1, earChannel: .left)),
            cue("Right cue", .init(startPan: 1, endPan: 1, earChannel: .right)),
            cue("Dual cue", .init(startPan: 0, endPan: 0, earChannel: .dual)),
            cue("Center cue", .init(startPan: 0, endPan: 0, earChannel: .center)),
            cue("{Moving}", .init(startPan: -1, endPan: 1, earChannel: .left)),
            cue("No placement", nil),
        ]
        let rendered = SubtitleRenderer.render(segments, as: .ass, spatialASS: true)
        #expect(rendered.split(separator: "\n").first { $0.hasPrefix("Style: Left,") }?.hasSuffix(",1,40,40,48,1") == true)
        #expect(rendered.split(separator: "\n").first { $0.hasPrefix("Style: Right,") }?.hasSuffix(",3,40,40,48,1") == true)
        #expect(rendered.contains(",Left,,0,0,0,,Left cue\n"))
        #expect(rendered.contains(",Right,,0,0,0,,Right cue\n"))
        #expect(rendered.contains(",Default,,0,0,0,,Dual cue\n"))
        #expect(rendered.contains(",Default,,0,0,0,,Center cue\n"))
        #expect(rendered.contains(",Default,,0,0,0,,{\\move(240,1032,1680,1032)}｛Moving｝\n"))
        #expect(rendered.contains(",Default,,0,0,0,,No placement\n"))

        let plain = SubtitleRenderer.render(segments, as: .ass)
        #expect(plain == SubtitleRenderer.render(segments, as: .ass, spatialASS: false))
        #expect(plain == SubtitleRenderer.render(segments.map { cue($0.text, nil) }, as: .ass))
        #expect(!plain.contains("Style: Left,"))
        #expect(!plain.contains("Style: Right,"))
        #expect(!plain.contains("\\move"))
        #expect(SubtitleRenderer.render(segments, as: .srt, spatialASS: true) == SubtitleRenderer.render(segments, as: .srt))
    }

    private static func segments() throws -> [TimedText] {
        let url = try #require(Bundle.module.url(forResource: "segments", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode([Segment].self, from: Data(contentsOf: url)).map {
            TimedText(start: AudioTime(milliseconds: $0.start), end: AudioTime(milliseconds: $0.end), text: $0.text)
        }
    }

    private static func expected(_ format: SubtitleFormat) throws -> String {
        let url = try #require(Bundle.module.url(forResource: "expected", withExtension: format.fileExtension, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }
}
