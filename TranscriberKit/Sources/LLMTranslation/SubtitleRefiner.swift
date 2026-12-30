import Foundation
import Synchronization
import TranscriberCore

/// Polishes or translates subtitle text with a language model.
///
/// Times never change: the model sees each line's start and end to judge
/// pauses and pace, but its reply has no place for times, and only each
/// line's text is replaced (a time it writes into the text is removed).
/// Lines are sent in batches with a few lines of context on both sides;
/// context lines the scene already answered carry that answer too. Within a
/// scene (lines without a long pause) batches go one after another, each
/// with the summaries the model wrote for the earlier ones; scenes run at
/// the same time. Incomplete replies get up to `maxFormatRetries` repairs;
/// lines without usable answers keep their original text. A failed request
/// also leaves its batch's lines unchanged and is counted in the result.
/// A rejected key, no credits, or every batch failing ends the whole run.
/// Complete replies are kept in an optional cache, so running the same
/// lines again reuses them.
///
/// Lines the speech model was unsure of are marked doubtful in the request.
/// With `marksHallucinations`, the model may also mark lines that cannot be
/// speech; they are reported in `droppedLines` for the caller to remove.
/// With `correctsSources`, a translation also returns each original line
/// with what the speech model misheard fixed, in `correctedSources`, so
/// proofreading costs no second pass.
public struct SubtitleRefiner: Sendable {
    public enum Job: Sendable {
        case polishChinese
        case translate(targetLanguage: String)
        /// Existing subtitles in any language, e.g. imported from a file.
        case translateSubtitles(targetLanguage: String)
        /// Japanese transcripts with what the speech model misheard fixed,
        /// nothing else; for chosen lines (a full run proofreads within the
        /// translation, see `correctsSources`).
        case proofreadJapanese

        /// Only explicitly Japanese transcripts should get the Japanese ASR prompt.
        public static func forModel(_ model: RecognitionModel?, targetLanguage: String) -> Job {
            guard let model else { return .translateSubtitles(targetLanguage: targetLanguage) }
            if model.llmMode == .polish { return .polishChinese }
            let isJapaneseTranscript = switch model.decoding {
            case .whisper(let settings): settings.task == .transcribe && settings.languageCode == "ja"
            case .qwen3ASR(let settings): settings.languageCode == "ja"
            case .cohereTranscribe2(let settings): settings.languageCode == "ja"
            }
            return isJapaneseTranscript ? .translate(targetLanguage: targetLanguage) : .translateSubtitles(targetLanguage: targetLanguage)
        }
    }

    public struct Configuration: Sendable {
        public var model: String
        public var batchSize = 20
        public var maxFormatRetries = 2
        public var contextLineCount = 8
        /// Scenes in flight at once.
        package static let defaultConcurrentSceneCount = 4
        public var concurrentSceneCount = Self.defaultConcurrentSceneCount
        public var temperature = 0.3
        /// A pause this long starts a new scene (PySubtrans' `scene_threshold`,
        /// WhisperJAV's default of 120 s).
        public var sceneGap = AudioTime(seconds: 120)
        /// Longer scenes are split, so a film without long pauses still runs
        /// several requests at once; summaries do not cross the split.
        public var maximumBatchesPerScene = 5
        /// Summaries of earlier batches in the scene sent with each request.
        public var earlierBatchSummaryCount = 5
        /// Lets the model mark lines that cannot be speech, to be removed.
        public var marksHallucinations = false
        /// For `.translate`: also return each original with its mishearings fixed.
        public var correctsSources = false

        public init(model: String) {
            self.model = model
        }
    }

    private let client: any StructuredChatCompleting
    private let configuration: Configuration
    private let cache: LLMReplyCache?

    public init(client: any StructuredChatCompleting, configuration: Configuration, cache: LLMReplyCache? = nil) {
        var configuration = configuration
        configuration.maxFormatRetries = max(configuration.maxFormatRetries, 0)
        configuration.contextLineCount = max(configuration.contextLineCount, 0)
        configuration.earlierBatchSummaryCount = max(configuration.earlierBatchSummaryCount, 0)
        self.client = client
        self.configuration = configuration
        self.cache = cache
    }

    public struct Result: Sendable {
        public let segments: [TimedText]
        /// The new text of every line the model answered, by index.
        public let answeredLines: [Int: String]
        /// With `correctsSources`, each answered line's original as the model
        /// corrected it, by index (unchanged lines included).
        public let correctedSources: [Int: String]
        /// Lines the model marked as not speech (with `marksHallucinations`);
        /// they keep their text in `segments`.
        public let droppedLines: Set<Int>
        /// Batches that kept their original text because the request failed.
        public let failedBatchCount: Int
        public let batchCount: Int
        /// Batches answered from the cache instead of the model.
        public let reusedBatchCount: Int
        /// The error of a failed batch, for a warning.
        public let firstFailure: String?
    }

    /// Stream previews never advance the finished-batch counter. The final
    /// event replaces the whole batch, including any rejected preview lines.
    public struct BatchProgress: Sendable {
        public let completed: Int
        public let total: Int
        public let isPreview: Bool
        public let batchIndices: [Int]
        /// New text by line index; empty for a batch that failed.
        public let lines: [Int: String]
        /// Lines marked as not speech.
        public let droppedLines: Set<Int>
    }

    /// - Parameters:
    ///   - lineIndices: only these lines are sent (the rest serve as context
    ///     and keep their text); `nil` sends every line.
    ///   - reusesCachedReplies: false asks the model again even for lines it
    ///     answered before, e.g. when the user wants a new translation.
    ///   - progress: provisional lines followed by the validated batch result.
    public func refine(
        _ segments: [TimedText],
        job: Job,
        glossary: [(source: String, target: String)] = [],
        lineIndices: [Int]? = nil,
        reusesCachedReplies: Bool = true,
        progress: @escaping @Sendable (BatchProgress) -> Void = { _ in }
    ) async throws -> Result {
        try Task.checkCancellation()
        let selected = lineIndices.map { Set($0.filter(segments.indices.contains)).sorted() } ?? Array(segments.indices)
        let promptJob: SubtitlePrompt.Job = switch job {
        case .polishChinese: .polishChinese
        case .translate(let language): .translate(targetLanguage: language)
        case .translateSubtitles(let language): .translateSubtitles(targetLanguage: language)
        case .proofreadJapanese: .proofreadJapanese
        }
        let plan = RefinementPlan(
            lineIndices: selected,
            of: segments,
            batchSize: configuration.batchSize,
            sceneGap: configuration.sceneGap,
            maximumBatchesPerScene: configuration.maximumBatchesPerScene,
            minimumSceneCount: promptJob.translationTarget == nil ? 1 : configuration.concurrentSceneCount
        )
        guard plan.batchCount > 0 else {
            return Result(
                segments: segments, answeredLines: [:], correctedSources: [:], droppedLines: [], failedBatchCount: 0, batchCount: 0, reusedBatchCount: 0, firstFailure: nil
            )
        }
        let system = ChatMessage(role: .system, content: SubtitlePrompt.systemMessage(
            for: promptJob, glossary: glossary, correctsSources: correctsSources(for: job), marksHallucinations: configuration.marksHallucinations
        ))
        let context = SceneContext(
            segments: segments, system: system, translationTarget: promptJob.translationTarget,
            correctsSources: correctsSources(for: job), total: plan.batchCount,
            reusesCachedReplies: reusesCachedReplies, progress: progress
        )

        var answeredLines: [Int: String] = [:]
        var correctedSources: [Int: String] = [:]
        var droppedLines = Set<Int>()
        var failures: [any Error] = []
        var repairFailure: String?
        var reusedCount = 0
        try await withThrowingTaskGroup(of: [BatchOutcome].self) { group in
            var nextScene = 0
            func startNextScene() {
                let scene = plan.scenes[nextScene]
                nextScene += 1
                group.addTask { try await refineScene(scene, context: context) }
            }
            while nextScene < min(max(configuration.concurrentSceneCount, 1), plan.scenes.count) {
                startNextScene()
            }
            while let outcomes = try await group.next() {
                for outcome in outcomes {
                    switch outcome.result {
                    case .success(let answer):
                        answeredLines.merge(answer.lines) { _, new in new }
                        correctedSources.merge(answer.sources) { _, new in new }
                        droppedLines.formUnion(answer.dropped)
                        reusedCount += outcome.wasCached ? 1 : 0
                        if repairFailure == nil { repairFailure = answer.repairFailure }
                    case .failure(let error):
                        failures.append(error)
                    }
                }
                if nextScene < plan.scenes.count {
                    startNextScene()
                }
            }
        }
        try Task.checkCancellation()
        if failures.count == plan.batchCount, let error = failures.first {
            throw error  // nothing came back: the run failed
        }

        let refined = segments.enumerated().map { index, segment in
            var refined = segment
            refined.text = answeredLines[index] ?? segment.text
            return refined
        }
        return Result(
            segments: refined,
            answeredLines: answeredLines,
            correctedSources: correctedSources,
            droppedLines: droppedLines,
            failedBatchCount: failures.count,
            batchCount: plan.batchCount,
            reusedBatchCount: reusedCount,
            firstFailure: failures.first?.localizedDescription ?? repairFailure
        )
    }

    /// Only translations of transcripts proofread their originals.
    private func correctsSources(for job: Job) -> Bool {
        guard configuration.correctsSources, case .translate = job else {
            return false
        }
        return true
    }

    /// What every scene of one run shares, including the count of finished batches.
    private final class SceneContext: Sendable {
        let segments: [TimedText]
        let system: ChatMessage
        let translationTarget: String?
        let correctsSources: Bool
        let total: Int
        let reusesCachedReplies: Bool
        let progress: @Sendable (BatchProgress) -> Void
        private let completed = Mutex(0)

        init(
            segments: [TimedText],
            system: ChatMessage,
            translationTarget: String?,
            correctsSources: Bool,
            total: Int,
            reusesCachedReplies: Bool,
            progress: @escaping @Sendable (BatchProgress) -> Void
        ) {
            self.segments = segments
            self.system = system
            self.translationTarget = translationTarget
            self.correctsSources = correctsSources
            self.total = total
            self.reusesCachedReplies = reusesCachedReplies
            self.progress = progress
        }

        func report(_ batch: [Int], lines: [Int: String], dropped: Set<Int> = [], preview: Bool = false) {
            completed.withLock { count in
                guard !Task.isCancelled else { return }
                if !preview { count += 1 }
                progress(BatchProgress(completed: count, total: total, isPreview: preview, batchIndices: batch, lines: lines, droppedLines: dropped))
            }
        }
    }

    private struct BatchAnswer: Sendable {
        /// New text by line index.
        var lines: [Int: String] = [:]
        /// Corrected originals by line index, when asked for.
        var sources: [Int: String] = [:]
        /// Lines marked as not speech.
        var dropped: Set<Int> = []
        var batchSummary: String?
        var sceneSummary: String?
        var repairFailure: String?

        var count: Int { lines.count + dropped.count }
    }

    private struct BatchOutcome: Sendable {
        let result: Swift.Result<BatchAnswer, any Error>
        let wasCached: Bool
    }

    /// The scene's batches in order, each with the summaries of those before.
    private func refineScene(_ scene: [RefinementPlan.Batch], context: SceneContext) async throws -> [BatchOutcome] {
        let segments = context.segments
        var sceneSummary: String?
        var batchSummaries: [String] = []
        var outcomes: [BatchOutcome] = []
        /// What the model wrote for this scene's lines so far, for later batches' context.
        var written: [Int: String] = [:]
        for batch in scene {
            try Task.checkCancellation()
            guard let first = batch.first, let last = batch.last else {
                continue
            }
            func contextLines(_ indices: Range<Int>) -> [SubtitlePrompt.ContextLine] {
                indices.map { SubtitlePrompt.ContextLine(text: segments[$0].text, start: segments[$0].start, end: segments[$0].end, output: written[$0]) }
            }
            let request = BatchRequest(
                lines: batch.map {
                    SubtitlePrompt.Line(
                        id: $0, text: segments[$0].text, start: segments[$0].start, end: segments[$0].end,
                        isDoubtful: segments[$0].confidence?.isDoubtful ?? false
                    )
                },
                contextBefore: contextLines((0..<first).suffix(configuration.contextLineCount)),
                contextAfter: contextLines(((last + 1)..<segments.count).prefix(configuration.contextLineCount)),
                sceneSoFar: sceneSummary,
                earlierBatches: Array(batchSummaries.suffix(configuration.earlierBatchSummaryCount))
            )
            do {
                let (answer, wasCached) = try await requestLines(request, context: context)
                try Task.checkCancellation()
                written.merge(answer.lines) { _, new in new }
                if let summary = answer.batchSummary?.pythonStripped, !summary.isEmpty {
                    batchSummaries.append(summary)
                }
                if let summary = answer.sceneSummary?.pythonStripped, !summary.isEmpty {
                    sceneSummary = summary
                }
                outcomes.append(BatchOutcome(result: .success(answer), wasCached: wasCached))
                context.report(batch, lines: answer.lines, dropped: answer.dropped)
            } catch where Task.isCancelled {
                throw CancellationError()
            } catch let error where Self.endsTheRun(error) {
                throw error
            } catch {
                outcomes.append(BatchOutcome(result: .failure(error), wasCached: false))
                context.report(batch, lines: [:])
            }
        }
        return outcomes
    }

    /// Errors no other batch can avoid.
    private static func endsTheRun(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError, LLMServiceError.invalidAPIKey, LLMServiceError.insufficientCredits: true
        case let error as URLError: error.code == .badURL || error.code == .unsupportedURL
        default: false
        }
    }

    private struct BatchRequest {
        let lines: [SubtitlePrompt.Line]
        let contextBefore: [SubtitlePrompt.ContextLine]
        let contextAfter: [SubtitlePrompt.ContextLine]
        let sceneSoFar: String?
        let earlierBatches: [String]
    }

    /// Usable answers for the requested ids; retries if any are missing.
    private func requestLines(_ request: BatchRequest, context: SceneContext) async throws -> (BatchAnswer, wasCached: Bool) {
        let originals = Dictionary(uniqueKeysWithValues: request.lines.map { ($0.id, $0.text) })
        // Without the summaries and the context's earlier answers: they depend
        // on earlier replies (see LLMReplyCache).
        func withoutOutputs(_ context: [SubtitlePrompt.ContextLine]) -> [SubtitlePrompt.ContextLine] {
            context.map { SubtitlePrompt.ContextLine(text: $0.text, start: $0.start, end: $0.end) }
        }
        let cacheKey = try (context.reusesCachedReplies ? cache : nil).map { _ in LLMReplyCache.Key(
            endpoint: client.cacheEndpoint,
            temperature: configuration.temperature,
            model: configuration.model,
            instructions: context.system.content,
            request: try SubtitlePrompt.userMessage(
                lines: request.lines,
                contextBefore: withoutOutputs(request.contextBefore),
                contextAfter: withoutOutputs(request.contextAfter),
                sortsKeys: true
            )
        ) }
        if let cacheKey, let data = cache?.reply(for: cacheKey),
           let reply = try? JSONDecoder().decode(SubtitlePrompt.Reply.self, from: data) {
            let answer = resolve(reply, originals: originals, context: context)
            if answer.count == originals.count { return (answer, true) }
        }

        var pending = request.lines
        var best = BatchAnswer()
        var acceptedReplies: [SubtitlePrompt.Reply] = []
        let batch = request.lines.map(\.id)
        for attempt in 0...configuration.maxFormatRetries {
            let isLastAttempt = attempt == configuration.maxFormatRetries
            try Task.checkCancellation()
            // Don't pay to generate good lines twice. Include their translations
            // as context for a repair, preserving the original ids and timing.
            let accepted = request.lines.compactMap { line -> SubtitlePrompt.ContextLine? in
                guard let output = best.lines[line.id] else { return nil }
                return .init(text: line.text, start: line.start, end: line.end, output: output)
            }
            let before = accepted.filter { $0.start < (pending.first?.start ?? .zero) }
            let after = accepted.filter { $0.start >= (pending.first?.start ?? .zero) }
            let user = ChatMessage(role: .user, content: try SubtitlePrompt.userMessage(
                lines: pending,
                contextBefore: Array((request.contextBefore + before).suffix(configuration.contextLineCount)),
                contextAfter: Array((after + request.contextAfter).prefix(configuration.contextLineCount)),
                sceneSoFar: request.sceneSoFar, earlierBatches: request.earlierBatches
            ))
            let data: Data
            let reply: SubtitlePrompt.Reply
            var stream = SubtitleStream()
            var preview = BatchAnswer()
            do {
                data = try await client.completeJSON(
                    model: configuration.model,
                    messages: [context.system, user],
                    schemaName: SubtitlePrompt.schemaName,
                    schema: SubtitlePrompt.schema(correctsSources: context.correctsSources, marksHallucinations: configuration.marksHallucinations),
                    temperature: configuration.temperature
                ) { delta in
                    guard !Task.isCancelled else { return }
                    guard let delta else {
                        stream = SubtitleStream()
                        preview = BatchAnswer()
                        return
                    }
                    var updates: [Int: String] = [:]
                    stream.append(delta) { line in
                        guard best.lines[line.id] == nil, !best.dropped.contains(line.id), preview.lines[line.id] == nil else { return }
                        accept(line, into: &preview, originals: originals, context: context)
                        if let text = preview.lines[line.id] { updates[line.id] = text }
                    }
                    if !updates.isEmpty { context.report(batch, lines: updates, preview: true) }
                }
                try Task.checkCancellation()
                reply = try JSONDecoder().decode(SubtitlePrompt.Reply.self, from: data)
            } catch where Task.isCancelled {
                throw CancellationError()
            } catch LLMServiceError.emptyResponse where !isLastAttempt {
                continue
            } catch is DecodingError where !isLastAttempt {
                // A truncated HTTP envelope, SSE event or subtitle object uses
                // the same repair budget, always asking only for pending IDs.
                continue
            } catch where best.count > 0 && !Self.endsTheRun(error) {
                best.repairFailure = error.localizedDescription
                break  // Keep the usable answers from earlier attempts.
            }
            let acceptedCount = best.count
            if acceptedCount == 0 {
                best = resolve(reply, originals: originals, context: context)
            } else {
                for line in reply.lines { accept(line, into: &best, originals: originals, context: context) }
            }
            if cacheKey != nil, best.count > acceptedCount { acceptedReplies.append(reply) }
            if best.count == originals.count {
                try Task.checkCancellation()
                if let cacheKey, let cache {
                    if acceptedReplies.count > 1 {
                        // Replay the raw lines in acceptance order. Saving cleaned
                        // text would strip a second timestamp on the next run.
                        let merged = SubtitlePrompt.Reply(
                            lines: acceptedReplies.flatMap(\.lines), batchSummary: best.batchSummary, sceneSummary: best.sceneSummary
                        )
                        cache.store(try JSONEncoder().encode(merged), for: cacheKey)
                    } else {
                        cache.store(data, for: cacheKey)
                    }
                }
                break
            }
            pending.removeAll { best.lines[$0.id] != nil || best.dropped.contains($0.id) }
        }
        return (best, false)
    }

    private func resolve(_ reply: SubtitlePrompt.Reply, originals: [Int: String], context: SceneContext) -> BatchAnswer {
        var answer = BatchAnswer(batchSummary: reply.batchSummary, sceneSummary: reply.sceneSummary)
        for line in reply.lines { accept(line, into: &answer, originals: originals, context: context) }
        return answer
    }

    private func accept(_ line: SubtitlePrompt.Reply.Line, into answer: inout BatchAnswer, originals: [Int: String], context: SceneContext) {
        let id = line.id
        guard let original = originals[id], answer.lines[id] == nil, !answer.dropped.contains(id) else { return }
        if configuration.marksHallucinations, line.drop == true {
            answer.dropped.insert(id)
            return
        }
        let source = context.correctsSources ? line.source.map { SubtitlePrompt.removingAddedTime(from: $0, original: original) } : nil
        let cleaned = SubtitlePrompt.removingAddedTime(from: line.text, original: original)
        if let target = context.translationTarget {
            guard let translation = SubtitlePrompt.translationText(cleaned, original: original, correctedSource: source, target: target) else { return }
            answer.lines[id] = translation
        } else {
            guard !cleaned.pythonStripped.isEmpty else { return }
            answer.lines[id] = cleaned
        }
        if let source, !source.pythonStripped.isEmpty { answer.sources[id] = source }
    }
}
