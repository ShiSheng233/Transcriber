import Foundation
import Testing
import TranscriberCore
@testable import SubtitleExport

struct SubtitleParserTests {
    @Test(arguments: [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian])
    func readsUTF16WithOrWithoutAByteOrderMark(_ encoding: String.Encoding) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("srt")
        defer { try? FileManager.default.removeItem(at: file) }
        try "1\n00:00:01,000 --> 00:00:02,000\nHello".write(to: file, atomically: true, encoding: encoding)
        let cues = try SubtitleParser.parse(fileAt: file)
        #expect(cues.map(\.text) == ["Hello"])
    }

    @Test func rejectsTheEntireImportWhenOneCueExceedsTheEditorLimit() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("vtt")
        defer { try? FileManager.default.removeItem(at: file) }
        let limit = AudioTime.maximumSubtitleTime
        let lines = [
            TimedText(start: .zero, end: limit, text: "allowed"),
            TimedText(start: limit, end: limit + AudioTime(milliseconds: 1), text: "too late"),
        ]
        try SubtitleRenderer.render([lines[0]], as: .vtt).write(to: file, atomically: true, encoding: .utf8)
        #expect(try SubtitleParser.parse(fileAt: file) == [lines[0]])
        let rendered = SubtitleRenderer.render(lines, as: .vtt)
        #expect(SubtitleParser.parse(rendered) == lines)
        try rendered.write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: SubtitleParserError.timeOutOfRange) { try SubtitleParser.parse(fileAt: file) }
        let overflow = SubtitleRenderer.render([lines[0]], as: .vtt)
            + "9999999999999999999999:00:00.000 --> 9999999999999999999999:00:01.000\nlarge\n"
        try overflow.write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: SubtitleParserError.timeOutOfRange) { try SubtitleParser.parse(fileAt: file) }
    }

    @Test(arguments: [SubtitleFormat.srt, .vtt])
    func roundTripsTheLastRepresentableMillisecond(_ format: SubtitleFormat) {
        let last = AudioTime(milliseconds: AudioTime(samples: .max).milliseconds)
        let cue = TimedText(start: last - AudioTime(milliseconds: 1), end: last, text: "end")
        #expect(SubtitleParser.parse(SubtitleRenderer.render([cue], as: format)) == [cue])
    }

    @Test func readsSRTWithBOMCRLFAndMultilineCues() {
        let srt = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,500\r\nこんにちは\r\n\r\n2\r\n00:01:02,250 --> 00:01:04,000\r\n一行目\r\n二行目\r\n\r\n"
        let cues = SubtitleParser.parse(srt)
        #expect(cues.map(\.text) == ["こんにちは", "一行目\n二行目"])
        #expect(cues.map(\.start.milliseconds) == [1_000, 62_250])
        #expect(cues.map(\.end.milliseconds) == [2_500, 64_000])
    }

    @Test func readsVTTWithShortTimesSettingsAndNotes() {
        let vtt = "WEBVTT\n\nNOTE made by hand\n\ncue-1\n00:01.000 --> 00:02.000 align:start\nHello\n\n00:00:03.000 --> 00:00:04.000\nWorld\n"
        let cues = SubtitleParser.parse(vtt)
        #expect(cues.map(\.text) == ["Hello", "World"])
        #expect(cues.map(\.start.milliseconds) == [1_000, 3_000])
    }

    @Test func ignoresCommentedCuesAndAcceptsTabSeparatedSettings() {
        let vtt = "WEBVTT\n\nNOTE\tdraft\n00:01.000 --> 00:02.000\nDraft\n\n00:03.000 --> 00:04.000\talign:end\nFinal"
        #expect(SubtitleParser.parse(vtt).map(\.text) == ["Final"])
    }

    @Test(arguments: [
        "00:nan", "00:inf", "00:1e30", "-01:02.000", "00:01:-02.000", "00:60.000", "00:60:00.000",
        "00::01.000", "0.5:01.000", "160127986750:57:03.488", "999999999999999999999999:00:00.000",
    ])
    func skipsInvalidTimestampsAndRecoversAtTheNextCue(_ invalid: String) {
        let text = "\(invalid) --> 03:00:00.000\nbad start\n\n00:00.000 --> \(invalid)\nbad end\n\n00:01.000 --> 00:02.000\nok"
        #expect(SubtitleParser.parse(text).map(\.text) == ["ok"])
    }

    @Test func handlesLongHoursShortFractionsAndRoundingAcrossAMinute() {
        let cues = SubtitleParser.parse("100:00:01,2 --> 100:00:59,9995\ntext")
        #expect(cues == [TimedText(start: AudioTime(milliseconds: 360_001_200), end: AudioTime(milliseconds: 360_060_000), text: "text")])
    }

    @Test(arguments: [SubtitleFormat.srt, .vtt])
    func roundTripsOurOwnCues(_ format: SubtitleFormat) {
        let segments = [
            TimedText(start: AudioTime(milliseconds: 0), end: AudioTime(milliseconds: 3_720), text: "你好"),
            TimedText(start: AudioTime(milliseconds: 6_100), end: AudioTime(milliseconds: 12_000), text: "  昨天\n今\u{FEFF}天  "),
        ]
        #expect(SubtitleParser.parse(SubtitleRenderer.render(segments, as: format)) == segments)
    }
}
