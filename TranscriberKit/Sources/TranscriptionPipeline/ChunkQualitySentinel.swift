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

    public enum RetryOutcome: Sendable, Equatable {
        case replaced
        case keptOriginal
        case failed
    }

    public struct RetrySummary: Sendable, Equatable {
        public private(set) var attempted = 0
        public private(set) var replaced = 0
        public private(set) var failed = 0

        mutating func record(_ outcome: RetryOutcome) {
            attempted += 1
            switch outcome {
            case .replaced: replaced += 1
            case .failed: failed += 1
            case .keptOriginal: break
            }
        }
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
        assess(segments: segments, speechDuration: speechDuration, speechSpans: nil, settings: settings)
    }

    public static func assess(
        segments: [TimedText], speechSpans: [SpeechSpan], settings: Settings = .default
    ) -> Assessment {
        let speech = merged(speechSpans)
        return assess(segments: segments, speechDuration: duration(of: speech), speechSpans: speech, settings: settings)
    }

    private static func assess(
        segments: [TimedText], speechDuration: AudioTime, speechSpans: [SpeechSpan]?, settings: Settings
    ) -> Assessment {
        var characterCount = 0
        var cueDuration = AudioTime.zero
        var cueSpans: [SpeechSpan] = []
        var degenerateCount = 0
        for segment in segments {
            let count = segment.text.count { !$0.isWhitespace }
            guard count > 0 else { continue }
            characterCount += count
            let duration = segment.end - segment.start
            cueDuration = cueDuration + max(duration, .zero)
            if speechSpans != nil, duration > .zero {
                cueSpans.append(SpeechSpan(start: segment.start, end: segment.end))
            }
            if duration <= .zero || duration.seconds < settings.minimumCueDurationSeconds {
                degenerateCount += 1
            }
        }

        let coveredDuration = speechSpans.map { coveredSpeechDuration(cueSpans: cueSpans, speechSpans: $0) } ?? cueDuration
        let coverage = speechDuration > .zero ? coveredDuration.seconds / speechDuration.seconds : 0
        let characterRate = coveredDuration > .zero ? Double(characterCount) / coveredDuration.seconds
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

    private static func merged(_ spans: [SpeechSpan]) -> [SpeechSpan] {
        var result: [SpeechSpan] = []
        for span in spans.sorted(by: { $0.start < $1.start }) where span.end > span.start {
            if let previous = result.last, span.start <= previous.end {
                result[result.count - 1].end = max(span.end, previous.end)
            } else {
                result.append(span)
            }
        }
        return result
    }

    private static func duration(of spans: [SpeechSpan]) -> AudioTime {
        spans.reduce(.zero) { $0 + $1.duration }
    }

    private static func coveredSpeechDuration(cueSpans: [SpeechSpan], speechSpans: [SpeechSpan]) -> AudioTime {
        var covered = AudioTime.zero
        let cues = merged(cueSpans)
        var cueIndex = 0
        var speechIndex = 0
        while cueIndex < cues.count, speechIndex < speechSpans.count {
            let cue = cues[cueIndex]
            let speech = speechSpans[speechIndex]
            covered = covered + max(.zero, min(cue.end, speech.end) - max(cue.start, speech.start))
            if cue.end < speech.end {
                cueIndex += 1
            } else {
                speechIndex += 1
            }
        }
        return covered
    }

    private static let minimumRetrySilence = AudioTime(milliseconds: 100)
    private static let minimumRetryPadding = AudioTime(milliseconds: 50)
    private static let minimumRetryMaximumSpeech = AudioTime(seconds: 5)
    private static let defaultRetryMaximumSpeech = AudioTime(seconds: 10)

    public static func tighterVADSettings(from settings: VADSettings) -> VADSettings {
        var tighter = settings
        // A custom model can already have shorter spans or no padding.
        func reduced(_ value: AudioTime, floor: AudioTime) -> AudioTime {
            min(value, max(AudioTime(samples: value.samples / 2), floor))
        }
        tighter.minimumSilenceDuration = reduced(settings.minimumSilenceDuration, floor: minimumRetrySilence)
        tighter.speechPadding = reduced(settings.speechPadding, floor: minimumRetryPadding)
        tighter.maximumSpeechDuration = settings.maximumSpeechDuration.map {
            reduced($0, floor: minimumRetryMaximumSpeech)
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
        return chooseBetter(original: original, retry: retry, first: first, second: second, settings: settings)
    }

    public static func chooseBetter(
        original: [TimedText], originalSpeechSpans: [SpeechSpan],
        retry: [TimedText], retrySpeechSpans: [SpeechSpan],
        settings: Settings = .default
    ) -> [TimedText] {
        let originalSpeech = merged(originalSpeechSpans)
        let retrySpeech = merged(retrySpeechSpans)
        let originalDuration = duration(of: originalSpeech)
        let first = assess(segments: original, speechDuration: originalDuration, speechSpans: originalSpeech, settings: settings)
        let second = assess(
            segments: retry, speechDuration: max(originalDuration, duration(of: retrySpeech)),
            speechSpans: retrySpeech, settings: settings
        )
        return chooseBetter(original: original, retry: retry, first: first, second: second, settings: settings)
    }

    private static func chooseBetter(
        original: [TimedText], retry: [TimedText], first: Assessment, second: Assessment, settings: Settings
    ) -> [TimedText] {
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
