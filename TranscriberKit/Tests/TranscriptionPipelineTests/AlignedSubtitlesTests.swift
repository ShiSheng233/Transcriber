import Testing
import TranscriberCore
@testable import TranscriptionPipeline

struct AlignedSubtitlesTests {
    private func timed(_ start: Int, _ end: Int, _ text: String) -> TimedText {
        TimedText(start: AudioTime(milliseconds: start), end: AudioTime(milliseconds: end), text: text)
    }

    @Test func usesWordTimesAtTheGapAndDurationLimits() {
        var settings = SegmentationSettings.chunks
        settings.groupGap = AudioTime(milliseconds: 100)
        settings.groupMaximumDuration = AudioTime(milliseconds: 500)
        let words = [
            timed(300, 500, "one"), timed(599, 800, "two"), timed(810, 900, "three"),
            timed(1000, 1100, "four"), timed(1110, 1700, "five"),
        ]
        let cues = AlignedSubtitles.split(text: "One  two, three four five.", words: words, settings: settings)
        #expect(cues == [
            timed(300, 800, "One  two,"), timed(810, 900, "three"),
            timed(1000, 1100, "four"), timed(1110, 1700, "five."),
        ])
    }

    @Test func preservesRepeatedWordsAndPunctuationAcrossSentences() {
        let words = [timed(50, 150, "go"), timed(160, 300, " go!"), timed(300, 500, "Go"), timed(510, 650, "dont")]
        let cues = AlignedSubtitles.split(text: "“GO,  go!” Go? Don’t.", words: words, settings: .chunks)
        #expect(cues == [timed(50, 300, "“GO,  go!”"), timed(300, 500, "Go?"), timed(510, 650, "Don’t.")])
    }

    @Test func keepsOpeningQuotesWithTheNextSentenceWithoutAddingSpaces() {
        let words = [timed(20, 80, "はい"), timed(80, 120, "本"), timed(120, 180, "当"), timed(190, 260, "はい")]
        let cues = AlignedSubtitles.split(text: "はい。「本当！？」はい。", words: words, settings: .chunks)
        #expect(cues == [timed(20, 80, "はい。"), timed(80, 180, "「本当！？」"), timed(190, 260, "はい。")])
    }

    @Test func keepsAdjacentJapanesePiecesTogetherAcrossShortPauses() {
        let words = [timed(0, 1000, "面白"), timed(1320, 1800, "かったです"), timed(2300, 2800, "本当に")]
        let cues = AlignedSubtitles.split(text: "面白かったです本当に。", words: words, settings: .chunks)
        #expect(cues == [timed(0, 1800, "面白かったです"), timed(2300, 2800, "本当に。")])
    }

    @Test func keepsDecimalPiecesTogether() {
        let words = [timed(0, 100, "3"), timed(100, 200, "14"), timed(210, 400, "next")]
        let cues = AlignedSubtitles.split(text: "3.14. Next!", words: words, settings: .chunks)
        #expect(cues == [timed(0, 200, "3.14."), timed(210, 400, "Next!")])
    }

    @Test(arguments: ["Wait. No.", "Wait. Wait. Yes.", "Wait. Yes, please."])
    func keepsTheWholeTranscriptWhenAlignmentIsIncomplete(_ text: String) {
        let words = [timed(100, 200, "wait"), timed(800, 900, "yes")]
        #expect(AlignedSubtitles.split(text: text, words: words, settings: .chunks) == [timed(100, 900, text)])
    }

    @Test func leavesUntimedTextToTheCaller() {
        #expect(AlignedSubtitles.split(text: "Hello", words: [], settings: .chunks).isEmpty)
    }
}
