public enum SubtitleQA {
    public enum Rule: String, CaseIterable, Hashable, Sendable, Codable {
        case readingSpeed, tooShort, tooLong, overlapping, lineTooLong, tooManyLines
    }

    public struct Thresholds: Equatable, Sendable, Codable {
        public static let `default` = Self()

        public var maxCharactersPerSecond: Double
        public var minDuration: AudioTime
        public var maxDuration: AudioTime
        public var maxOverlap: AudioTime
        public var maxCharactersPerLine: Int
        public var maxLineCount: Int
        public var enabledRules: Set<Rule>

        public init(
            maxCharactersPerSecond: Double = 15,
            minDuration: AudioTime = AudioTime(milliseconds: 500),
            maxDuration: AudioTime = AudioTime(milliseconds: 10_000),
            maxOverlap: AudioTime = .zero,
            maxCharactersPerLine: Int = SubtitleEditing.characterLimit,
            maxLineCount: Int = 2,
            enabledRules: Set<Rule> = Set(Rule.allCases)
        ) {
            self.maxCharactersPerSecond = maxCharactersPerSecond
            self.minDuration = minDuration
            self.maxDuration = maxDuration
            self.maxOverlap = maxOverlap
            self.maxCharactersPerLine = maxCharactersPerLine
            self.maxLineCount = maxLineCount
            self.enabledRules = enabledRules
        }

        public var isValid: Bool {
            maxCharactersPerSecond.isFinite && maxCharactersPerSecond > 0
                && minDuration >= .zero && minDuration <= maxDuration && maxDuration <= .maximumSubtitleTime
                && maxOverlap >= .zero && maxOverlap <= .maximumSubtitleTime
                && maxCharactersPerLine > 0 && maxLineCount > 0
        }
    }

    public struct Issue: Equatable, Sendable {
        public let lineIndex: Int
        public let rules: [Rule]
    }

    public struct Report: Equatable, Sendable {
        public let issues: [Issue]
        /// Counts include disabled rules so they still show what enabling them would find.
        public let countsByRule: [Rule: Int]
    }

    public static func review(_ lines: [TimedText], thresholds: Thresholds = .default) -> Report {
        let overlaps = Set(SubtitleSelection.overlappingIndices(lines, tolerance: max(.zero, thresholds.maxOverlap)))
        var counts = Dictionary(uniqueKeysWithValues: Rule.allCases.map { ($0, 0) })
        var issues: [Issue] = []
        for (index, line) in lines.enumerated() {
            let duration = line.end - line.start
            let rules = Rule.allCases.filter { rule in
                switch rule {
                case .readingSpeed: (SubtitleEditing.readingSpeed(line) ?? 0) > thresholds.maxCharactersPerSecond
                case .tooShort: duration < thresholds.minDuration
                case .tooLong: duration > thresholds.maxDuration
                case .overlapping: overlaps.contains(index)
                case .lineTooLong: SubtitleEditing.longestLineLength(line.text) > thresholds.maxCharactersPerLine
                case .tooManyLines: line.text.split(separator: "\n", omittingEmptySubsequences: false).count > thresholds.maxLineCount
                }
            }
            for rule in rules {
                counts[rule, default: 0] += 1
            }
            let enabled = rules.filter(thresholds.enabledRules.contains)
            if !enabled.isEmpty {
                issues.append(Issue(lineIndex: index, rules: enabled))
            }
        }
        return Report(issues: issues, countsByRule: counts)
    }

    public static func nextIssueIndex(after currentIndex: Int?, in issues: [Issue]) -> Int? {
        guard let currentIndex else { return issues.first?.lineIndex }
        return issues.first { $0.lineIndex > currentIndex }?.lineIndex ?? issues.first?.lineIndex
    }

    public static func previousIssueIndex(before currentIndex: Int?, in issues: [Issue]) -> Int? {
        guard let currentIndex else { return issues.last?.lineIndex }
        return issues.last { $0.lineIndex < currentIndex }?.lineIndex ?? issues.last?.lineIndex
    }
}
