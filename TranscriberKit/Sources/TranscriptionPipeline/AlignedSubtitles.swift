import TranscriberCore

/// Cohere may time individual tokenizer pieces and omit punctuation. Use the
/// pieces only to locate cuts, taking every cue's text from the transcript.
enum AlignedSubtitles {
    private static let sentenceEnds = Set(".?!。！？．…؟।")
    // Chinese and Japanese pieces can split a word. A brief pause alone
    // between adjacent pieces can strand a suffix in a sub-second cue.
    private static let minimumUnseparatedPause = AudioTime(milliseconds: 500)

    static func split(text: String, words: [TimedText], settings: SegmentationSettings) -> [TimedText] {
        guard let first = words.first, let last = words.last else { return [] }
        func unsplit() -> [TimedText] {
            [TimedText(start: first.start, end: last.end, text: text)]
        }

        var cues: [TimedText] = []
        var start = first.start
        var cueStart = text.startIndex
        var cursor = text.startIndex
        for (index, word) in words.enumerated() {
            guard let range = match(word.text, in: text, from: cursor) else { return unsplit() }
            if index > 0 {
                let previous = words[index - 1]
                let separator = text[cursor..<range.lowerBound]
                let pause = separator.isEmpty ? max(settings.groupGap, minimumUnseparatedPause) : settings.groupGap
                if word.start - previous.end >= pause || word.end - start > settings.groupMaximumDuration
                    || endsSentence(separator, in: text) {
                    let cut = nextCueStart(in: separator)
                    let end = separator[..<cut].lastIndex { !$0.isWhitespace }.map { text.index(after: $0) } ?? cursor
                    cues.append(TimedText(start: start, end: previous.end, text: String(text[cueStart..<end])))
                    cueStart = cut
                    start = word.start
                }
            }
            cursor = range.upperBound
        }
        guard !text[cursor...].contains(where: isContent) else { return unsplit() }
        cues.append(TimedText(start: start, end: last.end, text: String(text[cueStart...])))
        return cues
    }

    private static func isContent(_ character: Character) -> Bool {
        !character.isWhitespace && !character.isPunctuation && !character.isSymbol
    }

    // Match in order without skipping any spoken characters, even on repeats.
    private static func match(_ piece: String, in text: String, from start: String.Index) -> Range<String.Index>? {
        var cursor = start
        var first: String.Index?
        for character in piece where isContent(character) {
            guard let index = text[cursor...].firstIndex(where: isContent),
                  text[index] == character || text[index].lowercased() == character.lowercased() else { return nil }
            if first == nil { first = index }
            cursor = text.index(after: index)
        }
        return first.map { $0..<cursor }
    }

    private static func endsSentence(_ separator: Substring, in text: String) -> Bool {
        // A decimal point may sit between two timed pieces of the same number.
        if separator == ".", text[text.index(before: separator.startIndex)].isNumber, text[separator.endIndex].isNumber {
            return false
        }
        return separator.contains(where: sentenceEnds.contains)
    }

    private static func nextCueStart(in separator: Substring) -> String.Index {
        for index in separator.indices {
            let character = separator[index]
            let category = character.unicodeScalars.first?.properties.generalCategory
            if category == .openPunctuation || category == .initialPunctuation { return index }
            if (character == "\"" || character == "'"), index > separator.startIndex,
               separator[separator.index(before: index)].isWhitespace { return index }
        }
        return separator.endIndex
    }
}
