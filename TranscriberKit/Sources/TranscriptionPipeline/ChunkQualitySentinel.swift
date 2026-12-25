import TranscriberCore

public enum ChunkQualitySentinel {
    public struct Settings: Hashable, Sendable, Codable {
        public var minimumEvaluatedSpeechDurationSeconds: Double
        public var minimumCoverageRatio: Double
        public var maximumCharactersPerSecond: Double
        public var minimumCueDurationSeconds: Double

        public init(
            minimumEvaluatedSpeechDurationSeconds: Double = 1,
            minimumCoverageRatio: Double = 0.05,
            maximumCharactersPerSecond: Double = 50,
            minimumCueDurationSeconds: Double = 0.02
        ) {
            self.minimumEvaluatedSpeechDurationSeconds = minimumEvaluatedSpeechDurationSeconds
            self.minimumCoverageRatio = minimumCoverageRatio
            self.maximumCharactersPerSecond = maximumCharactersPerSecond
            self.minimumCueDurationSeconds = minimumCueDurationSeconds
        }

        public static let `default` = Settings()
    }

    public enum CollapseReason: Hashable, Sendable {
        case missingText
        case lowCoverage(ratio: Double)
        case excessiveCharacterRate(charactersPerSecond: Double)
        case degenerateTiming(count: Int)
    }

    public struct Assessment: Hashable, Sendable {
        public let collapseReasons: [CollapseReason]
        public let coverageRatio: Double
        public let charactersPerSecond: Double
        public let nonEmptyCharacterCount: Int

        public var isCollapsed: Bool { !collapseReasons.isEmpty }
    }

    public static func assess(
        segments: [TimedText], speechDuration: AudioTime, settings: Settings = .default
    ) -> Assessment {
        var characterCount = 0
        var cueDuration = AudioTime.zero
        var degenerateCount = 0
        for segment in segments {
            let count = segment.text.count { !$0.isWhitespace }
            guard count > 0 else { continue }
            characterCount += count
            let duration = segment.end - segment.start
            cueDuration = cueDuration + max(duration, .zero)
            if duration <= .zero || duration.seconds < settings.minimumCueDurationSeconds {
                degenerateCount += 1
            }
        }

        let coverage = speechDuration > .zero ? cueDuration.seconds / speechDuration.seconds : 0
        let characterRate = cueDuration > .zero ? Double(characterCount) / cueDuration.seconds
            : (characterCount > 0 ? Double.infinity : 0)
        var reasons: [CollapseReason] = []
        if speechDuration.seconds >= settings.minimumEvaluatedSpeechDurationSeconds {
            if characterCount == 0 {
                reasons.append(.missingText)
            } else {
                if degenerateCount > 0 { reasons.append(.degenerateTiming(count: degenerateCount)) }
                if coverage < settings.minimumCoverageRatio { reasons.append(.lowCoverage(ratio: coverage)) }
                if characterRate > settings.maximumCharactersPerSecond {
                    reasons.append(.excessiveCharacterRate(charactersPerSecond: characterRate))
                }
            }
        }

        return Assessment(
            collapseReasons: reasons, coverageRatio: coverage,
            charactersPerSecond: characterRate, nonEmptyCharacterCount: characterCount
        )
    }

    private static let minimumRetrySilence = AudioTime(milliseconds: 100)
    private static let minimumRetryPadding = AudioTime(milliseconds: 50)
    private static let minimumRetryMaximumSpeech = AudioTime(seconds: 5)
    private static let defaultRetryMaximumSpeech = AudioTime(seconds: 10)

    public static func tighterVADSettings(from settings: VADSettings) -> VADSettings {
        var tighter = settings
        tighter.minimumSilenceDuration = max(AudioTime(samples: settings.minimumSilenceDuration.samples / 2), minimumRetrySilence)
        tighter.speechPadding = max(AudioTime(samples: settings.speechPadding.samples / 2), minimumRetryPadding)
        tighter.maximumSpeechDuration = settings.maximumSpeechDuration.map {
            max(AudioTime(samples: $0.samples / 2), minimumRetryMaximumSpeech)
        } ?? defaultRetryMaximumSpeech
        tighter.splitsAtProbabilityDip = true
        return tighter
    }

    public static func chooseBetter(
        original: [TimedText], originalSpeechDuration: AudioTime,
        retry: [TimedText], retrySpeechDuration: AudioTime,
        settings: Settings = .default
    ) -> [TimedText] {
        let first = assess(segments: original, speechDuration: originalSpeechDuration, settings: settings)
        // A tighter VAD pass must not improve its score just by dropping speech.
        let second = assess(segments: retry, speechDuration: max(originalSpeechDuration, retrySpeechDuration), settings: settings)
        guard second.nonEmptyCharacterCount > 0 else { return original }
        if first.isCollapsed != second.isCollapsed {
            return first.isCollapsed ? retry : original
        }
        guard first.isCollapsed else { return original }
        if first.collapseReasons.count != second.collapseReasons.count {
            return second.collapseReasons.count < first.collapseReasons.count ? retry : original
        }
        if first.nonEmptyCharacterCount == 0 { return retry }

        let limit = settings.maximumCharactersPerSecond
        if first.charactersPerSecond > limit && second.charactersPerSecond > limit {
            return second.charactersPerSecond < first.charactersPerSecond ? retry : original
        }
        if first.charactersPerSecond > limit || second.charactersPerSecond > limit {
            return second.charactersPerSecond <= limit ? retry : original
        }
        return min(second.coverageRatio, 1) > min(first.coverageRatio, 1) ? retry : original
    }
}
