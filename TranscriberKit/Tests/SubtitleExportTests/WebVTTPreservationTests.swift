import Foundation
import SubtitleExport
import Testing
import TranscriberCore

struct WebVTTPreservationTests {
    private let source = """
        WEBVTT - Scene notes
        Kind: captions
        Language: en

        NOTE opening
        00:00.000 --> 00:00.500
        commented-out cue

        STYLE
        ::cue { color: yellow }

        REGION
        id:lower
        lines:2

        1
        00:01.000 --> 00:02.000 position:50% region:lower
        First

        NOTE middle

        second
        00:03.000 --> 00:04.000\talign:end\tline:90%
        Second

        00:05.000 --> 00:06.000
        Third

        NOTE trailing
        """

    @Test func keepsMetadataByIndexWhenTextAndTimesAreBothEdited() {
        let segments = [cue(1, "New first"), cue(4, "New second"), cue(7, "New third")]
        let rendered = SubtitleRenderer.render(segments, as: .vtt, preserving: "\u{FEFF}" + source)
        #expect(SubtitleParser.parse(rendered) == segments)
        #expect(rendered == """
            WEBVTT - Scene notes
            Kind: captions
            Language: en

            NOTE opening
            00:00.000 --> 00:00.500
            commented-out cue

            STYLE
            ::cue { color: yellow }

            REGION
            id:lower
            lines:2

            1
            00:00:01.000 --> 00:00:02.000 position:50% region:lower
            New first

            NOTE middle

            second
            00:00:04.000 --> 00:00:05.000\talign:end\tline:90%
            New second

            00:00:07.000 --> 00:00:08.000
            New third

            NOTE trailing
            """ + "\n\n")
    }

    @Test func matchesSurvivingCuesByTextOrTimeAndKeepsInsertedCuesAnonymous() {
        let segments = [cue(0, "Inserted"), cue(1, "Changed first"), cue(4, "Second"), cue(5, "Third")]
        let rendered = SubtitleRenderer.render(segments, as: .vtt, preserving: source)
        #expect(SubtitleParser.parse(rendered) == segments)
        #expect(rendered.contains("\nid:lower\nlines:2\n\n00:00:00.000 --> 00:00:01.000\nInserted\n\n1\n"))
        #expect(rendered.contains("\n1\n00:00:01.000 --> 00:00:02.000 position:50% region:lower\nChanged first"))
        #expect(rendered.contains("\nNOTE middle\n\nsecond\n00:00:04.000 --> 00:00:05.000\talign:end\tline:90%\nSecond"))
        #expect(rendered.hasSuffix("\n\nNOTE trailing\n\n"))
    }

    @Test func keepsCueMetadataWhenReplaceAllReusesAnotherCuesText() {
        let segments = [cue(1, "Second"), cue(3, "Changed second"), cue(5, "Third")]
        let rendered = SubtitleRenderer.render(segments, as: .vtt, preserving: source)
        #expect(SubtitleParser.parse(rendered) == segments)
        #expect(rendered.contains("\n1\n00:00:01.000 --> 00:00:02.000 position:50% region:lower\nSecond"))
        #expect(rendered.contains("\nsecond\n00:00:03.000 --> 00:00:04.000\talign:end\tline:90%\nChanged second"))
    }

    @Test func preservesCueMetadataWhenRetimingChangesTheOrder() {
        let segments = [cue(3, "Second"), cue(4, "First"), cue(5, "Third")]
        let rendered = SubtitleRenderer.render(segments, as: .vtt, preserving: source)
        #expect(SubtitleParser.parse(rendered) == segments)
        #expect(rendered.contains("\nsecond\n00:00:03.000 --> 00:00:04.000\talign:end\tline:90%\nSecond"))
        #expect(rendered.contains("\n1\n00:00:04.000 --> 00:00:05.000 position:50% region:lower\nFirst"))
    }

    @Test func keepsTheSurvivingCuesMetadataWhenDeletingACueWithIdenticalTimes() {
        let duplicateTimes = source.replacingOccurrences(of: "00:03.000 --> 00:04.000", with: "00:01.000 --> 00:02.000")
        let segments = [cue(1, "Second"), cue(5, "Third")]
        let rendered = SubtitleRenderer.render(segments, as: .vtt, preserving: duplicateTimes)
        #expect(SubtitleParser.parse(rendered) == segments)
        #expect(rendered.contains("\nsecond\n00:00:01.000 --> 00:00:02.000\talign:end\tline:90%\nSecond"))
        #expect(!rendered.contains("\n1\n"))
        #expect(!rendered.contains("position:50%"))
    }

    @Test func movesBlocksBeforeDeletedCuesToTheNextSurvivingCue() {
        let segments = [cue(1, "First"), cue(5, "Third")]
        let rendered = SubtitleRenderer.render(segments, as: .vtt, preserving: source)
        #expect(SubtitleParser.parse(rendered) == segments)
        #expect(rendered.contains("\n\nNOTE middle\n\n00:00:05.000 --> 00:00:06.000\nThird"))
        #expect(rendered.hasSuffix("\n\nNOTE trailing\n\n"))
        #expect(!rendered.contains("\nsecond\n"))
        #expect(!rendered.contains("align:end"))
    }

    @Test func retainsAllNonCueBlocksAfterDeletingEveryCue() {
        let rendered = SubtitleRenderer.render([], as: .vtt, preserving: source)
        #expect(SubtitleParser.parse(rendered).isEmpty)
        #expect(rendered == """
            WEBVTT - Scene notes
            Kind: captions
            Language: en

            NOTE opening
            00:00.000 --> 00:00.500
            commented-out cue

            STYLE
            ::cue { color: yellow }

            REGION
            id:lower
            lines:2

            NOTE middle

            NOTE trailing
            """ + "\n\n")
    }

    private func cue(_ start: Int, _ text: String) -> TimedText {
        TimedText(start: AudioTime(seconds: Double(start)), end: AudioTime(seconds: Double(start + 1)), text: text)
    }
}
