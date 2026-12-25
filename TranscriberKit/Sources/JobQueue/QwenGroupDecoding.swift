enum QwenGroupDecoding {
    private static let retryPenalty: Float = 1.1
    private static let minimumLoopLength = 20
    private static let minimumCopies = 5

    static func transcribe(dropsRepetitionLoops: Bool, generate: (Float) -> String) throws -> String? {
        // MLX Audio's 24-token backstop is active only with a penalty of 1.
        let first = generate(1)
        guard isRepetitionLoop(first) else { return first }

        try Task.checkCancellation()
        let retry = generate(retryPenalty)
        return dropsRepetitionLoops && isRepetitionLoop(retry) ? nil : retry
    }

    private static func isRepetitionLoop(_ text: String) -> Bool {
        let characters = Array(text)
        guard characters.count >= minimumLoopLength else { return false }

        // A repeated run must dominate the group. Compare characters so Japanese
        // text doesn't need word boundaries, and allow an incomplete final copy.
        let minimumRunLength = max(minimumLoopLength, characters.count / 2 + 1)
        for unitLength in 1...(characters.count / minimumCopies) {
            let threshold = max(minimumRunLength, unitLength * minimumCopies)
            var matches = 0
            for index in unitLength..<characters.count {
                if characters[index] == characters[index - unitLength] {
                    matches += 1
                    if matches + unitLength >= threshold { return true }
                } else {
                    matches = 0
                }
            }
        }
        return false
    }
}
