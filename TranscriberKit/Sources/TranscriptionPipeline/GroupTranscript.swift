import TranscriberCore

/// Times are relative to the recognizer's input, including any leading silence.
package struct GroupTranscript: Sendable {
    let text: String
    /// Text-only models omit this. An empty array means alignment found no usable words.
    let words: [TimedText]?
    let confidence: RecognitionConfidence?

    package init(text: String, words: [TimedText]? = nil, confidence: RecognitionConfidence? = nil) {
        self.text = text
        self.words = words
        self.confidence = confidence
    }
}
