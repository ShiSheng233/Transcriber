import AudioOverview
import Foundation
import LLMTranslation
import MediaDecoding
import SubtitleExport
import TranscriberCore
import TranscriptionPipeline
import WhisperCpp

/// Runs jobs one at a time (each one already uses the GPU fully) and
/// publishes a snapshot of all jobs after every change.
public actor JobQueue {
    public struct Configuration: Sendable {
        public var engine: EngineSettings
        /// Optional removal of likely-wrong subtitles; off reproduces the original.
        public var filter: SubtitleFilterSettings
        public var enhanceAudioForVAD: Bool
        public var output: OutputSettings
        /// `nil` skips the LLM step.
        public var llm: LLMConfiguration?

        public init(
            engine: EngineSettings, filter: SubtitleFilterSettings = .none, enhanceAudioForVAD: Bool = false,
            output: OutputSettings, llm: LLMConfiguration? = nil
        ) {
            self.engine = engine
            self.filter = filter
            self.enhanceAudioForVAD = enhanceAudioForVAD
            self.output = output
            self.llm = llm
        }

        func recognitionOptions(
            for model: RecognitionModel, audioDecoded: (@Sendable ([Float]) -> Void)? = nil
        ) -> TranscriptionPipeline.Options {
            var options = TranscriptionPipeline.Options(filter: filter, enhanceAudioForVAD: enhanceAudioForVAD, audioDecoded: audioDecoded)
            if case .qwen3ASR = model.decoding, let llm {
                options.qwenContext = llm.settings.glossaryEntries.map(\.source).joined(separator: ", ")
            }
            return options
        }
    }

    public struct LLMConfiguration: Sendable {
        public var settings: LLMSettings
        public var apiKey: String
        public var keyReadError: String?

        public init(settings: LLMSettings, apiKey: String, keyReadError: String? = nil) {
            self.settings = settings
            self.apiKey = apiKey
            self.keyReadError = keyReadError
        }

        /// Local servers need no key; a missing one shows up as a rejected request.
        var isUsable: Bool {
            settings.isEnabled && !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        func validate() throws {
            guard isUsable else { throw JobQueueError.languageModelRequired }
            if let keyReadError { throw JobQueueError.keyReadFailed(keyReadError) }
        }
    }

    private let engine: TranscriptionEngine
    private let makeChatClient: @Sendable (_ baseURL: URL, _ apiKey: String) -> any StructuredChatCompleting
    /// Keeps finished LLM batches, so a run started again reuses them.
    private let llmReplyCache: LLMReplyCache?
    /// Gets each transcribed file's waveform, made from the audio the
    /// transcription decodes anyway, so the editor need not decode it again.
    private let waveformCache: WaveformCache?
    private var jobs: [Job] = []
    private var runningTask: Task<Void, Never>?
    private var restartConfiguration: Configuration?
    private var isShuttingDown = false
    private var editorRecognitions: [UUID: Task<[TimedText], Error>] = [:]
    /// The stage each started job is in (recognition, or waiting for or in
    /// the language model step), so one job can be cancelled alone.
    private var jobTasks: [UUID: Task<Void, Never>] = [:]
    private var languageModelJobID: UUID?
    private var waitingSteps: [(job: Job, step: LanguageModelStep, configuration: Configuration)] = []
    private var waitingSubtitleIDs = Set<UUID>()
    /// One queued file's audio can be decoded while the previous file is recognized.
    private var prefetchedAudio: (jobID: UUID, task: Task<PrefetchedAudio?, Never>)?
    /// When each running job started, for the "done in" figure.
    private var jobStarts: [UUID: ContinuousClock.Instant] = [:]
    /// The idle queue waiting for a language model step to end or a job to arrive.
    private var driverWakeUp: CheckedContinuation<Void, Never>?
    /// Set by `stop()`: interrupted jobs go back to the queue.
    private var isStopping = false
    /// One recognition at a time, the queue's or a re-transcription's: each
    /// already uses the GPU fully.
    private var isRecognizing = false
    private var recognitionWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var observers: [UUID: @Sendable (State) -> Void] = [:]
    private var currentRun: RunSummary?
    private var finishedRun: RunSummary?
    private static let logCapacity = 5_000
    private var logEntries: [LogEntry] = []
    private var logObservers: [UUID: AsyncStream<LogEntry>.Continuation] = [:]
    /// When the running job's transcription started, for the speed figure.
    private var transcriptionStart: ContinuousClock.Instant?
    private var audioDuration: AudioTime?

    public init(
        engine: TranscriptionEngine = TranscriptionEngine(),
        makeChatClient: @escaping @Sendable (_ baseURL: URL, _ apiKey: String) -> any StructuredChatCompleting = { ChatCompletionsClient(baseURL: $0, apiKey: $1) },
        llmReplyCache: LLMReplyCache? = nil,
        waveformCache: WaveformCache? = nil
    ) {
        self.engine = engine
        self.makeChatClient = makeChatClient
        self.llmReplyCache = llmReplyCache
        self.waveformCache = waveformCache
    }

    public struct RunSummary: Equatable, Sendable {
        public let id = UUID()
        public fileprivate(set) var completed = 0
        public fileprivate(set) var failed = 0
    }

    public struct State: Sendable {
        public let jobs: [Job]
        public let isRunning: Bool
        public let finishedRun: RunSummary?
    }

    private var state: State {
        State(jobs: jobs, isRunning: isRunning, finishedRun: finishedRun)
    }

    /// A run stays active between files and while waiting for the editor to release the GPU.
    public func states() -> AsyncStream<State> {
        observe { $0 }
    }

    /// Current jobs first, then every change.
    public func snapshots() -> AsyncStream<[Job]> {
        observe { $0.jobs }
    }

    private func observe<Value: Sendable>(_ value: @escaping @Sendable (State) -> Value) -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observerID = UUID()
        observers[observerID] = { continuation.yield(value($0)) }
        continuation.yield(value(state))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(observerID) }
        }
        return stream
    }

    /// The kept history first, then every new entry.
    public func logs() -> AsyncStream<LogEntry> {
        let (stream, continuation) = AsyncStream<LogEntry>.makeStream(bufferingPolicy: .bufferingNewest(Self.logCapacity))
        let observerID = UUID()
        logObservers[observerID] = continuation
        for entry in logEntries {
            continuation.yield(entry)
        }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeLogObserver(observerID) }
        }
        return stream
    }

    public func add(_ sourceURLs: [URL], model: RecognitionModel) {
        var known = Set(jobs.filter { !$0.status.isFinished }.map { $0.sourceURL.standardizedFileURL })
        let newJobs = sourceURLs.filter { known.insert($0.standardizedFileURL).inserted }.map { Job(sourceURL: $0, model: model) }
        jobs += newJobs
        publish()
        wakeDriver()
        for job in newJobs {
            log(.detail, job.id, "\(job.sourceURL.lastPathComponent): queued with \(model.displayName)")
        }
        refreshAudioPrefetch()
    }

    public var isRunning: Bool {
        runningTask != nil
    }

    /// Opens subtitle files for editing; they are ready at once. A file that
    /// cannot be read shows up as a failed job with the reason.
    public func openSubtitles(_ files: [(subtitleURL: URL, mediaURL: URL?)]) -> [UUID] {
        var open = Set(jobs.filter { $0.kind == .subtitleEditing }.map { $0.sourceURL.standardizedFileURL })
        var opened: [UUID] = []
        for file in files where open.insert(file.subtitleURL.standardizedFileURL).inserted {
            var job: Job
            do {
                job = Job(editing: file.subtitleURL, mediaURL: file.mediaURL, lines: try SubtitleParser.parse(fileAt: file.subtitleURL))
                log(.info, job.id, "\(file.subtitleURL.lastPathComponent): opened, \(job.segments.count) subtitles")
            } catch {
                job = Job(editing: file.subtitleURL, mediaURL: file.mediaURL, lines: [])
                job.status = .failed(message: error.localizedDescription)
                job.outputURLs = []
                log(.error, job.id, "\(file.subtitleURL.lastPathComponent): \(error.localizedDescription)")
            }
            jobs.append(job)
            opened.append(job.id)
        }
        publish()
        return opened
    }

    /// Queues subtitle files for translation by the language model; `mediaURL`
    /// is what the preview plays, if a media file sits next to the subtitles.
    /// With `lines`, those are translated instead of the file's contents.
    @discardableResult
    public func addSubtitleTranslations(_ files: [(subtitleURL: URL, mediaURL: URL?)], lines: [TimedText] = []) -> [UUID] {
        var known = Set(jobs.filter { !$0.status.isFinished && $0.kind == .subtitleTranslation }.map { $0.sourceURL.standardizedFileURL })
        let newJobs = files.filter { known.insert($0.subtitleURL.standardizedFileURL).inserted }.map {
            Job(subtitlesAt: $0.subtitleURL, mediaURL: $0.mediaURL, lines: lines)
        }
        jobs += newJobs
        publish()
        wakeDriver()
        for job in newJobs {
            log(.detail, job.id, "\(job.sourceURL.lastPathComponent): queued for translation")
        }
        return newJobs.map(\.id)
    }

    /// The editor's version of a finished job's subtitles; `save` writes them.
    public func replaceSegments(of jobID: UUID, with segments: [TimedText], originals: [TimedText]? = nil) {
        update(jobID) {
            guard $0.status == .completed else { return }
            $0.segments = segments
            if let originals { $0.linesBeforeLanguageModel = originals }
        }
    }

    /// Whether `changeModel` can act on the job: a transcription that is
    /// waiting or finished.
    public func canChangeModel(of jobID: UUID) -> Bool {
        guard let job = jobs.first(where: { $0.id == jobID }), job.model != nil, jobTasks[jobID] == nil,
              job.pendingOutputURLs.isEmpty else {
            return false
        }
        return job.status == .queued || job.status.isFinished
    }

    /// Transcribes the file with `model` instead: a waiting job switches, a
    /// finished one goes back to the queue and exports to new files.
    public func changeModel(of jobID: UUID, to model: RecognitionModel) {
        guard canChangeModel(of: jobID), let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            return
        }
        let job = jobs[index]
        jobs[index] = Job(id: job.id, sourceURL: job.sourceURL, model: model)
        publish()
        log(.detail, jobID, "\(job.sourceURL.lastPathComponent): queued with \(model.displayName)")
        wakeDriver()
        refreshAudioPrefetch()
    }

    public struct Retranscription: Sendable {
        /// The lines given, with the chosen ones replaced by the new ones.
        public let lines: [TimedText]
        /// Where the new lines are in `lines`.
        public let newLineIndices: [Int]
        /// New lines the language model did not answer; nil if it did not run.
        public let untranslatedCount: Int?
        /// Commit with the new lines only if the editor accepts the result.
        public let originals: [TimedText]?
    }

    /// Recognizes the time the chosen lines cover again and puts the new
    /// lines in their place; when the job went through the language model
    /// and it is on, the new lines go through it too. Waits for a
    /// recognition the queue is running.
    /// - Parameters:
    ///   - lines: the editor's lines. Each contiguous selection is recognized separately.
    ///   - model: used when the job has none (a subtitle file with media).
    public func retranscribe(
        _ lineIndices: [Int],
        of lines: [TimedText],
        in jobID: UUID,
        model: RecognitionModel?,
        configuration: Configuration
    ) async throws -> Retranscription {
        let chosen = IndexSet(lineIndices.filter(lines.indices.contains))
        guard let job = jobs.first(where: { $0.id == jobID }), job.status == .completed, !chosen.isEmpty else {
            throw JobQueueError.nothingToRetranscribe
        }
        guard let mediaURL = job.mediaURL else {
            throw JobQueueError.noMediaToTranscribe
        }
        guard let model = job.model ?? model else {
            throw JobQueueError.noSpeechModel
        }
        var updated: [TimedText] = []
        var newLineIndices: [Int] = []
        var cursor = 0
        for range in chosen.rangeView {
            guard !isShuttingDown else { throw CancellationError() }
            try Task.checkCancellation()
            guard let start = lines[range].map(\.start).min(), let end = lines[range].map(\.end).max() else { continue }
            log(.info, jobID, "Transcribing \(ActivityFormatting.clock(start.seconds))–\(ActivityFormatting.clock(end.seconds)) again with \(model.displayName)…")
            let recognitionID = UUID()
            let task = Task {
                try await recognizeRange(from: start, to: end, of: mediaURL, with: model, for: jobID, configuration: configuration)
            }
            editorRecognitions[recognitionID] = task
            defer { editorRecognitions[recognitionID] = nil }
            let segments = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard !isShuttingDown else { throw CancellationError() }
            updated += lines[cursor..<range.lowerBound]
            newLineIndices += updated.count..<(updated.count + segments.count)
            updated += segments
            cursor = range.upperBound
        }
        updated += lines[cursor...]
        log(.info, jobID, "\(chosen.count) line(s) replaced by \(newLineIndices.count)")
        guard !job.linesBeforeLanguageModel.isEmpty else {
            return Retranscription(lines: updated, newLineIndices: newLineIndices, untranslatedCount: nil, originals: nil)
        }
        let matches = SubtitleSources.exactIndices(of: lines, in: job.linesBeforeLanguageModel)
        let replaced = Set(chosen.compactMap { matches[$0] })
        var originals = job.linesBeforeLanguageModel.enumerated().compactMap { replaced.contains($0.offset) ? nil : $0.element }
        originals += newLineIndices.map { updated[$0] }
        originals.sort { $0.start < $1.start }
        guard let llm = configuration.llm, llm.isUsable, !newLineIndices.isEmpty else {
            return Retranscription(lines: updated, newLineIndices: newLineIndices, untranslatedCount: nil, originals: originals)
        }
        let translated = try await translateSelection(newLineIndices, of: updated, job: job, originals: originals, llm: llm)
        return Retranscription(lines: translated.lines, newLineIndices: newLineIndices, untranslatedCount: translated.unansweredCount,
                               originals: translated.correctedOriginals ?? originals)
    }

    public struct Retranslation: Sendable {
        /// The lines given, with the answered ones replaced.
        public let lines: [TimedText]
        /// Chosen lines the model did not answer; they keep their text.
        public let unansweredCount: Int
        public let correctedOriginals: [TimedText]?
    }

    /// Sends chosen lines of a job through the language model again, e.g.
    /// after a batch failed or a translation came out wrong. Each line is
    /// sent as it was before the language model ran (matched by its times),
    /// or as it is now if it is new or its times changed; its neighbors go
    /// along as context. Cached replies are not reused.
    /// - Parameter lines: the job's lines as the editor has them.
    public func retranslate(_ lineIndices: [Int], of lines: [TimedText], in jobID: UUID, with llm: LLMConfiguration) async throws -> Retranslation {
        guard let job = jobs.first(where: { $0.id == jobID }), llm.isUsable else {
            throw JobQueueError.languageModelRequired
        }
        let result = try await translateSelection(lineIndices, of: lines, job: job, originals: job.linesBeforeLanguageModel, llm: llm)
        if let corrected = result.correctedOriginals {
            update(jobID) {
                guard $0.status == .completed, $0.linesBeforeLanguageModel == job.linesBeforeLanguageModel else { return }
                $0.linesBeforeLanguageModel = corrected
            }
        }
        return result
    }

    private func translateSelection(_ lineIndices: [Int], of lines: [TimedText], job: Job,
                                    originals: [TimedText], llm: LLMConfiguration) async throws -> Retranslation {
        try llm.validate()
        let jobID = job.id
        let refinerJob = SubtitleRefiner.Job.forModel(job.model, targetLanguage: llm.settings.targetLanguage)
        let matches = SubtitleSources.exactIndices(of: lines, in: originals)
        var sources = lines
        for (index, match) in matches.enumerated() {
            if let match { sources[index].text = originals[match].text }
        }
        let chosen = Set(lineIndices.filter(lines.indices.contains)).sorted()
        log(.info, jobID, "Sending \(chosen.count) line(s) to \(llm.settings.model) again…")
        let result = try await makeRefiner(for: llm).refine(
            sources, job: refinerJob, glossary: llm.settings.glossaryEntries, lineIndices: chosen, reusesCachedReplies: false
        )
        var updated = lines
        var corrections: [Int: String] = [:]
        for (index, text) in result.answeredLines where chosen.contains(index) {
            updated[index].text = text
            // Only a known original is corrected; a new line's text may be a translation already.
            if let match = matches[index], let source = result.correctedSources[index], source != sources[index].text {
                corrections[match] = source
            }
        }
        try Task.checkCancellation()
        var corrected = originals
        if !corrections.isEmpty {
            for (index, text) in corrections { corrected[index].text = text }
            log(.info, jobID, "\(corrections.count) recognized line(s) corrected")
        }
        let unanswered = chosen.count - result.answeredLines.count
        log(unanswered > 0 ? .warning : .info, jobID, unanswered > 0
            ? "\(unanswered) of \(chosen.count) line(s) got no answer and kept their text (\(result.firstFailure ?? "incomplete reply"))"
            : "\(chosen.count) line(s) updated")
        return Retranslation(lines: updated, unansweredCount: unanswered, correctedOriginals: corrections.isEmpty ? nil : corrected)
    }

    public struct Proofreading: Sendable {
        /// The lines given, with the chosen ones corrected when they are the
        /// transcript itself; unchanged when their originals were corrected.
        public let lines: [TimedText]
        /// Whether the corrections went to the job's originals (a
        /// translated job) rather than to `lines`.
        public let correctedOriginals: Bool
        /// Lines the model changed.
        public let correctedCount: Int
        /// Chosen lines the model did not answer; they keep their text.
        public let unansweredCount: Int
        /// Chosen lines with no original to correct (added or retimed).
        public let skippedCount: Int
    }

    /// Whether `proofread` can act on the job: its speech model writes
    /// Japanese that the language model step translates. Chinese output
    /// is polished as a whole instead.
    public static func canProofread(_ job: Job) -> Bool {
        guard let model = job.model, job.status == .completed else { return false }
        if case .translate = SubtitleRefiner.Job.forModel(model, targetLanguage: "") { return true }
        return false
    }

    /// Sends chosen lines to the language model only to fix what the speech
    /// model misheard, without translating (see `ProofreadingPlan` for which
    /// text that is). Corrected originals replace the job's at once and are
    /// not an editor undo step; corrected lines come back in the result.
    /// Cached replies are not reused.
    /// - Parameter lines: the job's lines as the editor has them.
    public func proofread(_ lineIndices: [Int], of lines: [TimedText], in jobID: UUID, with llm: LLMConfiguration) async throws -> Proofreading {
        guard let job = jobs.first(where: { $0.id == jobID }), llm.isUsable else {
            throw JobQueueError.languageModelRequired
        }
        try llm.validate()
        guard Self.canProofread(job) else {
            throw JobQueueError.nothingToProofread
        }
        let plan = ProofreadingPlan(chosen: lineIndices, of: lines, originals: job.linesBeforeLanguageModel)
        guard !plan.lineIndices.isEmpty else {
            throw plan.skippedCount > 0 ? JobQueueError.noOriginalsToProofread : JobQueueError.nothingToProofread
        }
        log(.info, jobID, "Proofreading \(plan.lineIndices.count) line(s) with \(llm.settings.model)…")
        let result = try await makeRefiner(for: llm).refine(
            plan.segments, job: .proofreadJapanese, glossary: llm.settings.glossaryEntries, lineIndices: plan.lineIndices, reusesCachedReplies: false
        )
        try Task.checkCancellation()
        let corrections = plan.corrections(from: result.answeredLines)
        var updated = lines
        switch plan.target {
        case .lines:
            for (index, text) in corrections {
                updated[index].text = text
            }
        case .originals:
            if !corrections.isEmpty {
                update(jobID) { current in
                    guard current.status == .completed, current.linesBeforeLanguageModel == plan.segments else { return }
                    for (index, text) in corrections { current.linesBeforeLanguageModel[index].text = text }
                }
            }
        }
        let unanswered = plan.lineIndices.count - result.answeredLines.count
        if plan.skippedCount > 0 {
            log(.warning, jobID, "\(plan.skippedCount) line(s) have no recognized original (added or retimed) and were skipped")
        }
        log(unanswered > 0 ? .warning : .info, jobID, unanswered > 0
            ? "\(unanswered) of \(plan.lineIndices.count) line(s) got no answer and kept their text (\(result.firstFailure ?? "incomplete reply"))"
            : "\(corrections.count) of \(plan.lineIndices.count) line(s) corrected")
        return Proofreading(
            lines: updated,
            correctedOriginals: plan.target == .originals,
            correctedCount: corrections.count,
            unansweredCount: unanswered,
            skippedCount: plan.skippedCount
        )
    }

    /// Translations of Japanese transcripts also proofread them when the
    /// settings ask; the refiner ignores that for other jobs.
    private func makeRefiner(for llm: LLMConfiguration, marksHallucinations: Bool = false) -> SubtitleRefiner {
        var configuration = SubtitleRefiner.Configuration(model: llm.settings.model)
        configuration.marksHallucinations = marksHallucinations
        configuration.correctsSources = llm.settings.proofreadsTranscript
        return SubtitleRefiner(client: makeChatClient(llm.settings.baseURL, llm.apiKey), configuration: configuration, cache: llmReplyCache)
    }

    /// Writes a finished job's current subtitles over the files it produced.
    public func saveSubtitles(of jobID: UUID) throws -> [URL] {
        guard let job = jobs.first(where: { $0.id == jobID }) else { throw JobQueueError.nothingToSave }
        if !job.pendingOutputURLs.isEmpty {
            try SubtitleFileWriter.export(job.segments, originals: job.originalsToWrite(for: job.segments), to: job.pendingOutputURLs)
            update(jobID) {
                $0.outputURLs = job.pendingOutputURLs
                $0.pendingOutputURLs = []
                $0.status = .completed
            }
            log(.info, jobID, "Saved \(job.pendingOutputURLs.map(\.lastPathComponent).joined(separator: ", "))")
            return job.pendingOutputURLs
        }
        guard job.status == .completed, !job.outputURLs.isEmpty else {
            throw JobQueueError.nothingToSave
        }
        try SubtitleFileWriter.rewrite(job.segments, originals: job.originalsToWrite(for: job.segments), to: job.outputURLs)
        log(.info, jobID, "Saved \(job.outputURLs.map(\.lastPathComponent).joined(separator: ", "))")
        return job.outputURLs
    }

    public func remove(_ jobID: UUID) {
        jobTasks[jobID]?.cancel()
        removeWaitingStep(jobID)
        jobs.removeAll { $0.id == jobID }
        publish()
        refreshAudioPrefetch()
    }

    public func removeFinished() {
        // A failed export still holds the only copy of the generated subtitles.
        jobs.removeAll { $0.status.isFinished && $0.pendingOutputURLs.isEmpty }
        publish()
    }

    /// Cancels one job, in whichever stage it is; the queue goes on.
    public func cancel(_ jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }), !job.status.isFinished else { return }
        jobTasks[jobID]?.cancel()
        removeWaitingStep(jobID)
        update(jobID) {
            $0.status = .cancelled
            $0.segments = []
            $0.linesBeforeLanguageModel = []
            $0.writesOriginalLines = false
            $0.translationLanguage = nil
        }
        refreshAudioPrefetch()
    }

    private func removeWaitingStep(_ jobID: UUID) {
        waitingSteps.removeAll { $0.job.id == jobID }
        waitingSubtitleIDs.remove(jobID)
        jobStarts[jobID] = nil
    }

    /// Stops after interrupting the running jobs, which go back to waiting;
    /// queued jobs stay queued for the next `start`.
    public func stop() {
        guard let runningTask else {
            return
        }
        isStopping = true
        restartConfiguration = nil
        for step in waitingSteps {
            update(step.job.id) { $0 = step.job }
            jobStarts[step.job.id] = nil
        }
        waitingSteps.removeAll()
        waitingSubtitleIDs.removeAll()
        for task in jobTasks.values {
            task.cancel()
        }
        prefetchedAudio?.task.cancel()
        runningTask.cancel()
        wakeDriver()
    }

    /// Cancels the running jobs and frees the model once they no longer use
    /// it. Cancelled media reads leave their I/O workers without joining them.
    public func shutDown() async {
        isShuttingDown = true
        stop()
        for task in editorRecognitions.values { task.cancel() }
        await runningTask?.value
        for task in editorRecognitions.values { _ = await task.result }
        await engine.unload()
    }

    /// Processes queued jobs until none are left.
    public func start(configuration: Configuration) {
        guard !isShuttingDown else { return }
        if isStopping {
            restartConfiguration = configuration
            return
        }
        guard runningTask == nil else {
            return
        }
        currentRun = RunSummary()
        runningTask = Task { await processQueuedJobs(configuration: configuration) }
        publish()
    }

    /// Paths held by listed jobs. New exports also skip files already on disk,
    /// even after the job that created them leaves the queue.
    var reservedPaths: Set<String> {
        Set(jobs.flatMap { [$0.sourceURL] + $0.outputURLs + $0.pendingOutputURLs }.map(SubtitleFileWriter.pathKey))
    }

    private var nextJob: Job? {
        jobs.first { $0.status == .queued && jobTasks[$0.id] == nil && !waitingSubtitleIDs.contains($0.id) }
    }

    /// Speech recognition runs one file at a time (it already uses the GPU
    /// fully). A file's language model step is handed to its own lane, so the
    /// next file is recognized meanwhile; those steps run one at a time, in
    /// order. The model stays loaded while files wait and is freed once none do.
    private func processQueuedJobs(configuration: Configuration) async {
        while !Task.isCancelled {
            if let job = nextJob {
                switch job.kind {
                case .transcription(let model):
                    update(job.id) { $0.status = .loadingModel }
                    let task = Task { await recognize(job, with: model, configuration: configuration) }
                    jobTasks[job.id] = task
                    refreshAudioPrefetch()
                    await task.value
                    // Model loading can fail before the job takes its audio.
                    if prefetchedAudio?.jobID == job.id {
                        prefetchedAudio?.task.cancel()
                        prefetchedAudio = nil
                    }
                    if jobTasks[job.id] == task {
                        jobTasks[job.id] = nil  // done, not handed to the language model lane
                    }
                case .subtitleTranslation:
                    handToLanguageModel(job, step: .translateSubtitles, configuration: configuration)
                case .subtitleEditing:
                    update(job.id) { $0.status = .completed }  // ready since it was opened; never queued
                }
                continue
            }
            // Gigabytes of weights and buffers: free them while no file waits.
            // The next file loads the model again (memory-mapped, about half a second).
            await unloadModel()
            // A wake-up during the actor hop to the engine has no waiter yet.
            if Task.isCancelled || nextJob != nil {
                continue
            }
            guard !jobTasks.isEmpty else {
                break
            }
            await waitForWork()
        }
        // Stopped: every job records how it ended before the queue is idle.
        while let task = jobTasks.values.first {
            await task.value
            jobTasks = jobTasks.filter { $0.value != task }
        }
        if let prefetch = prefetchedAudio {
            prefetch.task.cancel()
            prefetchedAudio = nil
            _ = await prefetch.task.value
        }
        if Task.isCancelled { await unloadModel() }
        if !isStopping { finishedRun = currentRun }
        currentRun = nil
        runningTask = nil
        isStopping = false
        if let restart = restartConfiguration {
            restartConfiguration = nil
            start(configuration: restart)
        } else {
            publish()
        }
    }

    private func unloadModel() async {
        guard !isRecognizing else { return }
        isRecognizing = true
        defer { endRecognition() }
        if await engine.isLoaded {
            await engine.unload()
            log(.detail, nil, "Model unloaded")
        }
    }

    private func waitForWork() async {
        await withCheckedContinuation { driverWakeUp = $0 }
    }

    private func wakeDriver() {
        driverWakeUp?.resume()
        driverWakeUp = nil
    }

    /// Waits until no other recognition runs; the caller then owns it.
    @discardableResult
    func beginRecognition() async -> Bool {
        guard isRecognizing else {
            isRecognizing = true
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { recognitionWaiters.append((id, $0)) }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = recognitionWaiters.firstIndex(where: { $0.id == id }) else { return }
        recognitionWaiters.remove(at: index).continuation.resume(returning: false)
    }

    /// `retranscribe`'s recognition, in turn with the queue's.
    private func recognizeRange(
        from start: AudioTime,
        to end: AudioTime,
        of mediaURL: URL,
        with model: RecognitionModel,
        for jobID: UUID,
        configuration: Configuration
    ) async throws -> [TimedText] {
        guard await beginRecognition() else { throw CancellationError() }
        defer {
            endRecognition()
            if runningTask == nil || nextJob == nil {
                // A queue waiting only on the language model no longer needs the weights.
                Task { await unloadModel() }
            }
        }
        try Task.checkCancellation()
        let pipeline = try await loadPipeline(model, for: jobID, settings: configuration.engine)
        return try await pipeline.transcribe(fileAt: mediaURL, from: start, to: end, options: configuration.recognitionOptions(for: model))
    }

    /// Hands recognition to the next waiter, or frees it.
    func endRecognition() {
        if recognitionWaiters.isEmpty {
            isRecognizing = false
        } else {
            recognitionWaiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private struct PrefetchedAudio: Sendable {
        let audio: AudioPrefetch
        let version: FileVersion
    }

    private struct FileVersion: Equatable, Sendable {
        let size: Int
        let modified: Date
        let fileNumber: Int

        init?(of url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? Int,
                  let modified = attributes[.modificationDate] as? Date,
                  let fileNumber = attributes[.systemFileNumber] as? Int else { return nil }
            self.size = size
            self.modified = modified
            self.fileNumber = fileNumber
        }
    }

    /// Keep one slot for the earliest waiting transcription, including files
    /// added while the driver is loading a model or waiting on the LLM lane.
    private func refreshAudioPrefetch() {
        guard runningTask?.isCancelled == false else { return }
        let next = jobs.first { $0.status == .queued && $0.model != nil && jobTasks[$0.id] == nil }
        if let current = prefetchedAudio {
            // A starting job retains its audio until its pipeline is ready.
            if current.jobID == next?.id || jobTasks[current.jobID]?.isCancelled == false { return }
            current.task.cancel()
            prefetchedAudio = nil
        }
        guard let next else { return }
        let url = next.sourceURL
        let id = next.id
        log(.detail, id, "\(url.lastPathComponent): prefetching audio…")
        prefetchedAudio = (id, Task.detached(priority: .utility) { [weak self] in
            let result: PrefetchedAudio? = try? await MediaRead.run { read in
                guard let version = FileVersion(of: url),
                      let audio = try MediaDecoder().prefetchAudio(at: url, read: read) else { return nil }
                return PrefetchedAudio(audio: audio, version: version)
            }
            guard !Task.isCancelled else { return nil }
            let message = result == nil ? "audio prefetch unavailable" : "prefetched audio ready"
            await self?.log(.detail, id, "\(url.lastPathComponent): \(message)")
            return result
        })
    }

    private func takePrefetchedAudio(for job: Job) async throws -> DecodedAudio? {
        guard let prefetch = prefetchedAudio, prefetch.jobID == job.id else { return nil }
        prefetchedAudio = nil
        refreshAudioPrefetch()
        let result = await withTaskCancellationHandler {
            await prefetch.task.value
        } onCancel: {
            prefetch.task.cancel()
        }
        try Task.checkCancellation()
        let url = job.sourceURL
        guard !prefetch.task.isCancelled, let result,
              try await MediaRead.run({ _ in FileVersion(of: url) == result.version }),
              let audio = try? await result.audio.decodedAudio() else {
            try Task.checkCancellation()
            return nil
        }
        log(.detail, job.id, "Using prefetched audio")
        return audio
    }

    /// Subtitles ready to be written, and what goes before the extension.
    private struct FinishedSubtitles {
        let segments: [TimedText]
        var nameSuffix = ""
    }

    /// Runs one stage of a job and records how it ended: written and
    /// completed when `body` returns subtitles, untouched when it returns
    /// nil (a later stage takes over), cancelled, put back, or failed.
    private func runStage(of job: Job, configuration: Configuration, _ body: () async throws -> FinishedSubtitles?) async {
        let fileName = job.sourceURL.lastPathComponent
        do {
            guard let finished = try await body() else {
                return
            }
            try Task.checkCancellation()
            let outputURLs = SubtitleFileWriter.destinations(for: job.sourceURL, settings: configuration.output,
                                                            nameSuffix: finished.nameSuffix, reserved: reservedPaths)
            update(job.id) {
                $0.status = .exporting
                $0.segments = finished.segments
                $0.pendingOutputURLs = outputURLs
            }
            let originals = jobs.first { $0.id == job.id }?.originalsToWrite(for: finished.segments) ?? []
            try SubtitleFileWriter.export(finished.segments, originals: originals, to: outputURLs)
            currentRun?.completed += 1
            update(job.id) {
                $0.pendingOutputURLs = []
                $0.outputURLs = outputURLs
                $0.status = .completed
            }
            if let folder = outputURLs.first?.deletingLastPathComponent().path {
                log(.detail, job.id, "Wrote \(outputURLs.map(\.lastPathComponent).joined(separator: ", ")) to \(folder)")
            }
            let elapsed = jobStarts[job.id].map { " in \(ActivityFormatting.seconds(ContinuousClock.now - $0))" } ?? ""
            log(.info, job.id, "\(fileName): done\(elapsed), \(finished.segments.count) subtitles")
        } catch where Task.isCancelled || error is CancellationError {
            let requeues = isStopping && jobs.first(where: { $0.id == job.id })?.status != .cancelled
            update(job.id) {
                $0 = job  // restore the input, including any unsaved editor text supplied for translation
                if !requeues {
                    $0.status = .cancelled
                    $0.segments = []
                }
            }
            log(.warning, job.id, requeues ? "\(fileName): stopped, waiting to start again" : "\(fileName): cancelled")
        } catch {
            currentRun?.failed += 1
            update(job.id) {
                $0.status = .failed(message: error.localizedDescription)
                if $0.pendingOutputURLs.isEmpty { $0.segments = [] }
            }
            log(.error, job.id, "\(fileName): \(error.localizedDescription)")
        }
        jobStarts[job.id] = nil
    }

    private func markStarted(_ job: Job) {
        jobStarts[job.id] = ContinuousClock.now
        log(.info, job.id, "\(job.sourceURL.lastPathComponent): started")
    }

    /// Speech recognition; with the language model on, its step is handed
    /// to the lane and this returns without writing.
    private func recognize(_ job: Job, with model: RecognitionModel, configuration: Configuration) async {
        markStarted(job)
        await runStage(of: job, configuration: configuration) {
            guard await beginRecognition() else { throw CancellationError() }
            defer { endRecognition() }
            try Task.checkCancellation()
            let segments = try await recognizeSpeech(in: job, with: model, configuration: configuration)
            try Task.checkCancellation()
            guard let llm = configuration.llm, llm.settings.isEnabled, !segments.isEmpty else {
                return FinishedSubtitles(segments: segments)
            }
            update(job.id) {
                $0.segments = segments
                $0.status = .refining(completedBatches: 0, totalBatches: 1)
            }
            handToLanguageModel(job, step: .refineRecognized(segments, model: model), configuration: configuration)
            return nil
        }
    }

    private enum LanguageModelStep: Sendable {
        /// A transcription's subtitles; a failure keeps them as they are.
        case refineRecognized([TimedText], model: RecognitionModel)
        /// A subtitle file; the translation is the whole job.
        case translateSubtitles
    }

    /// Queues the step behind the language model steps already handed over.
    private func handToLanguageModel(_ job: Job, step: LanguageModelStep, configuration: Configuration) {
        if languageModelJobID != nil {
            waitingSteps.append((job, step, configuration))
            if case .translateSubtitles = step { waitingSubtitleIDs.insert(job.id) }
            log(.detail, job.id, "Waiting for the language model to finish the previous file")
            return
        }
        languageModelJobID = job.id
        jobTasks[job.id] = Task { await runLanguageModelStep(step, of: job, configuration: configuration) }
    }

    private func runLanguageModelStep(_ step: LanguageModelStep, of job: Job, configuration: Configuration) async {
        if case .translateSubtitles = step {
            markStarted(job)
        }
        await runStage(of: job, configuration: configuration) {
            try Task.checkCancellation()
            switch step {
            case .refineRecognized(let segments, let model):
                return FinishedSubtitles(segments: try await refineRecognized(segments, of: job, model: model, with: configuration.llm))
            case .translateSubtitles:
                guard let llm = configuration.llm else { throw JobQueueError.languageModelRequired }
                try llm.validate()
                // Never overwrite the file being translated: "movie.简体中文.srt".
                return FinishedSubtitles(
                    segments: try await translateSubtitles(of: job, with: llm),
                    nameSuffix: "." + SubtitleFileWriter.safeNamePart(llm.settings.targetLanguage)
                )
            }
        }
        jobTasks[job.id] = nil
        languageModelJobID = nil
        if !waitingSteps.isEmpty {
            let next = waitingSteps.removeFirst()
            waitingSubtitleIDs.remove(next.job.id)
            handToLanguageModel(next.job, step: next.step, configuration: next.configuration)
        }
        wakeDriver()
    }

    /// A transcription through the language model; if that fails, the
    /// machine subtitles are still worth keeping.
    private func refineRecognized(
        _ segments: [TimedText],
        of job: Job,
        model: RecognitionModel,
        with llm: LLMConfiguration?
    ) async throws -> [TimedText] {
        guard let llm else {
            return segments
        }
        let refinerJob = SubtitleRefiner.Job.forModel(model, targetLanguage: llm.settings.targetLanguage)
        do {
            try llm.validate()
            return try await refine(segments, jobID: job.id, as: refinerJob, removesHallucinations: llm.settings.removesHallucinations, with: llm)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            update(job.id) {
                $0.warning = "LLM step skipped: \(error.localizedDescription)"
                $0.linesBeforeLanguageModel = []
                $0.writesOriginalLines = false
                $0.translationLanguage = nil
            }
            return segments
        }
    }

    /// Speech recognition alone. The pipeline lives only in this scope, so
    /// unloading the engine afterwards frees the model.
    private func recognizeSpeech(
        in job: Job,
        with model: RecognitionModel,
        configuration: Configuration
    ) async throws -> [TimedText] {
        try Task.checkCancellation()
        let pipeline = try await loadPipeline(model, for: job.id, settings: configuration.engine)
        try Task.checkCancellation()
        update(job.id) { $0.status = .decodingAudio }

        let jobID = job.id
        transcriptionStart = ContinuousClock.now
        audioDuration = nil
        let segments = try await withOrderedProgress { queue, progress in
            queue.record(progress, for: jobID)
        } work: { report in
            let options = configuration.recognitionOptions(for: model, audioDecoded: waveformKeeper(for: job.sourceURL))
            if let audio = try await takePrefetchedAudio(for: job) {
                return try await pipeline.transcribe(audio: audio, options: options, progress: report)
            }
            log(.info, job.id, "Reading audio…")
            return try await pipeline.transcribe(fileAt: job.sourceURL, options: options, progress: report)
        }
        try Task.checkCancellation()
        logTranscriptionSpeed(for: job.id, segmentCount: segments.count)
        return segments
    }

    /// Stores the waveform of audio the transcription decoded; `nil` without a cache.
    private nonisolated func waveformKeeper(for mediaURL: URL) -> (@Sendable ([Float]) -> Void)? {
        guard let cache = waveformCache else { return nil }
        return { @Sendable samples in
            cache.store(Waveform(samples: samples), for: mediaURL)
        }
    }

    /// An existing subtitle file through the language model; here the
    /// translation is the whole job, so its errors fail the job.
    private func translateSubtitles(of job: Job, with llm: LLMConfiguration) async throws -> [TimedText] {
        update(job.id) { $0.status = .readingSubtitles }
        let original = job.segments.isEmpty ? try SubtitleParser.parse(fileAt: job.sourceURL) : job.segments
        log(.info, job.id, "Read \(original.count) subtitles")
        update(job.id) { $0.segments = original }  // shown while translating
        return try await refine(
            original, jobID: job.id, as: .translateSubtitles(targetLanguage: llm.settings.targetLanguage), removesHallucinations: false, with: llm
        )
    }

    private func loadPipeline(_ model: RecognitionModel, for jobID: UUID, settings: EngineSettings) async throws -> TranscriptionPipeline {
        // A queued model keeps its own weights and matching VAD even after the user changes folders.
        var settings = settings
        settings.modelsDirectory = model.directory.deletingLastPathComponent()
        let engineName: String = switch model.decoding {
        case .whisper: settings.backend.displayName
        case .qwen3ASR: "Qwen3-ASR (MLX)"
        case .cohereTranscribe2: "Cohere Transcribe 2 (MLX)"
        }
        if await engine.isLoaded(model, settings: settings) {
            log(.detail, jobID, "\(model.displayName) is already loaded (\(engineName))")
            return try await engine.pipeline(for: model, settings: settings)
        }
        let weights = settings.backend.weights(of: model)
        let size = weights.flatMap(ActivityFormatting.fileSize(of:)).map { ", \($0)" } ?? ""
        log(.info, jobID, "Loading \(model.displayName) with \(engineName)…")
        log(.detail, jobID, "Weights: \(weights?.path ?? "none")\(size)")
        switch model.decoding {
        case .qwen3ASR(let decoding):
            log(.detail, jobID, "Decoding: transcript language \(decoding.languageCode), one VAD group at a time")
        case .cohereTranscribe2(let decoding):
            log(.detail, jobID, "Decoding: transcript language \(decoding.languageCode), \(decoding.transcriptMode.rawValue), "
                + "word alignment, ASMR VAD \(decoding.usesVAD ? "on" : "off")")
        case .whisper(let decoding):
            log(.detail, jobID, "Decoding: task \(decoding.task.rawValue), audio language \(decoding.languageCode), "
                + "temperatures \(decoding.temperatures.map { String(format: "%.1f", $0) }.joined(separator: "/")), "
                + "\(settings.concurrentChunkCount) chunk(s) at once")
        }
        let start = ContinuousClock.now
        let pipeline = try await engine.pipeline(for: model, settings: settings)
        log(.info, jobID, "\(model.displayName) loaded in \(ActivityFormatting.seconds(ContinuousClock.now - start))")
        return pipeline
    }

    /// Holes would otherwise shift every later subtitle; say they were fixed.
    private func logTimestampJumps(_ jumps: [AudioTimestampJump], for jobID: UUID) {
        let holes = jumps.filter { $0.offset > .zero }
        let overlaps = jumps.count - holes.count
        let filledSeconds = holes.reduce(0) { $0 + $1.offset.seconds }
        var parts: [String] = []
        if !holes.isEmpty {
            parts.append("\(holes.count) hole(s) in the audio timeline (\(String(format: "%.1f", filledSeconds)) s) filled with silence")
        }
        if overlaps > 0 {
            parts.append("\(overlaps) overlap(s) trimmed")
        }
        log(.warning, jobID, parts.joined(separator: ", ") + ", so subtitles stay in sync")
        for jump in jumps {
            log(.detail, jobID, "Timestamp jump of \(String(format: "%+.2f", jump.offset.seconds)) s at \(ActivityFormatting.clock(jump.position.seconds))")
        }
    }

    private func logTranscriptionSpeed(for jobID: UUID, segmentCount: Int) {
        guard let transcriptionStart, let audioDuration else {
            return
        }
        let elapsed = ContinuousClock.now - transcriptionStart
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let speed = seconds > 0 ? String(format: " (%.1f× realtime)", audioDuration.seconds / seconds) : ""
        log(.info, jobID, "Transcribed \(ActivityFormatting.clock(audioDuration.seconds)) of audio in \(ActivityFormatting.seconds(elapsed))\(speed)")
    }

    /// Runs the language model over `segments`, keeping them as the job's
    /// originals (for bilingual files, which add them when written).
    /// With `removesHallucinations`, lines the model marks as not speech are
    /// left out of the result.
    private func refine(
        _ segments: [TimedText],
        jobID: UUID,
        as refinerJob: SubtitleRefiner.Job,
        removesHallucinations: Bool,
        with llm: LLMConfiguration
    ) async throws -> [TimedText] {
        let refiner = makeRefiner(for: llm, marksHallucinations: removesHallucinations)
        let writesOriginalLines = switch refinerJob {
        case .translate, .translateSubtitles: llm.settings.keepsOriginalLine
        case .polishChinese, .proofreadJapanese: false  // the original is a rougher version of the same line
        }
        update(jobID) {
            $0.status = .refining(completedBatches: 0, totalBatches: 1)
            $0.segments = segments  // finished batches replace their lines as they arrive
            $0.linesBeforeLanguageModel = segments
            $0.writesOriginalLines = writesOriginalLines
            if case .polishChinese = refinerJob {
                $0.translationLanguage = nil
            } else {
                $0.translationLanguage = llm.settings.targetLanguage
            }
        }
        let action = switch refinerJob {
        case .polishChinese: "Polishing"
        case .proofreadJapanese: "Proofreading"
        case .translate, .translateSubtitles: "Translating"
        }
        log(.info, jobID, "\(action) \(segments.count) subtitles with \(llm.settings.model)…")
        let start = ContinuousClock.now
        let result = try await withOrderedProgress { (queue, batch: SubtitleRefiner.BatchProgress) in
            guard queue.jobTasks[jobID]?.isCancelled == false else { return }
            queue.update(jobID) { job in
                job.status = .refining(completedBatches: batch.completed, totalBatches: batch.total)
                if batch.isPreview {
                    for (index, text) in batch.lines { job.segments[index].text = text }
                } else {
                    for index in batch.batchIndices { job.segments[index].text = batch.lines[index] ?? segments[index].text }
                }
            }
            if !batch.isPreview { queue.log(.detail, jobID, "LLM batch \(batch.completed)/\(batch.total) done") }
        } work: { report in
            try await refiner.refine(segments, job: refinerJob, glossary: llm.settings.glossaryEntries, progress: report)
        }
        log(.info, jobID, "LLM step finished in \(ActivityFormatting.seconds(ContinuousClock.now - start))")
        if result.reusedBatchCount > 0 {
            log(.detail, jobID, "\(result.reusedBatchCount) of \(result.batchCount) LLM batches reused from an earlier run")
        }
        let unanswered = segments.count - result.answeredLines.count - result.droppedLines.count
        if unanswered > 0 {
            let warning = "\(unanswered) of \(segments.count) lines kept their original text after the LLM step (\(result.firstFailure ?? "incomplete reply"))"
            update(jobID) { $0.warning = warning }
            log(.warning, jobID, warning)
        }
        // Proofread originals replace what the speech model heard, for the
        // editor, bilingual files and any later retranslation.
        var originals = segments
        for (index, source) in result.correctedSources where originals.indices.contains(index) {
            originals[index].text = source
        }
        if !result.correctedSources.isEmpty {
            let changed = result.correctedSources.filter { segments[$0.key].text != $0.value }.count
            log(.info, jobID, "\(changed) recognized line(s) corrected")
            update(jobID) { $0.linesBeforeLanguageModel = originals }
        }
        let refined = result.segments
        guard !result.droppedLines.isEmpty else {
            return refined
        }
        for index in result.droppedLines.sorted() where segments.indices.contains(index) {
            log(.detail, jobID, "Removed as not speech: \(ActivityFormatting.clock(segments[index].start.seconds)) “\(segments[index].text)”")
        }
        log(.info, jobID, "\(result.droppedLines.count) line(s) removed as not speech")
        return refined.enumerated().filter { !result.droppedLines.contains($0.offset) }.map(\.element)
    }

    private func record(_ progress: TranscriptionPipeline.Progress, for jobID: UUID) {
        guard jobTasks[jobID]?.isCancelled == false else { return }
        switch progress {
        case .decodedAudio(let duration, let timestampJumps):
            audioDuration = duration
            log(.detail, jobID, "Audio: \(ActivityFormatting.clock(duration.seconds)) at 16 kHz mono")
            if !timestampJumps.isEmpty {
                logTimestampJumps(timestampJumps, for: jobID)
            }
        case .detectingSpeech:
            update(jobID) { $0.status = .detectingSpeech }
            log(.info, jobID, "Detecting speech…")
        case .detectedSpeech(let spans, let padding):
            let speechSamples = spans.reduce(0) { $0 + max($1.duration.samples, 0) }
            log(.detail, jobID, "Speech: \(spans.count) span(s), \(ActivityFormatting.clock(AudioTime(samples: speechSamples).seconds)) in total")
            update(jobID) { $0.speechSpans = spans.compactMap { $0.trimmed(by: padding) } }
        case .wordAlignmentFailed(let chunk):
            log(.info, jobID, "Word alignment unavailable at \(ActivityFormatting.clock(chunk.startSeconds)), using chunk times")
        case .plannedChunks(let count):
            update(jobID) { $0.status = .transcribing(completedChunks: 0, totalChunks: count) }
            log(.info, jobID, "Transcribing \(count) chunk(s)…")
        case .transcribedChunk(let completed, let count, let chunk, let segments):
            update(jobID) { job in
                job.status = .transcribing(completedChunks: completed, totalChunks: count)
                // A preview while the file runs; replaced by the final subtitles.
                job.segments = (job.segments + segments).sorted { $0.start < $1.start }
            }
            log(.detail, jobID, "Chunk \(completed)/\(count) "
                + "(\(ActivityFormatting.clock(chunk.startSeconds))–\(ActivityFormatting.clock(chunk.endSeconds))): \(segments.count) segment(s)")
        case .postProcessed(let segmentCount):
            log(.detail, jobID, "Merged into \(segmentCount) subtitle(s)")
        }
    }

    /// Runs `work` and handles everything it reports, in order, before
    /// returning, so later log lines never overtake its progress.
    private func withOrderedProgress<Progress: Sendable, Result: Sendable>(
        handle: @escaping @Sendable (isolated JobQueue, Progress) -> Void,
        work: (_ report: @escaping @Sendable (Progress) -> Void) async throws -> Result
    ) async throws -> Result {
        let (stream, continuation) = AsyncStream<Progress>.makeStream()
        let consumer = Task {
            for await progress in stream {
                handle(self, progress)
            }
        }
        do {
            let result = try await work { continuation.yield($0) }
            continuation.finish()
            await consumer.value
            return result
        } catch {
            continuation.finish()
            await consumer.value
            throw error
        }
    }

    private func log(_ level: LogEntry.Level, _ jobID: UUID?, _ message: String) {
        let entry = LogEntry(level: level, jobID: jobID, message: message)
        logEntries.append(entry)
        if logEntries.count > Self.logCapacity {
            logEntries.removeFirst(logEntries.count - Self.logCapacity)
        }
        for continuation in logObservers.values {
            continuation.yield(entry)
        }
    }

    private func removeLogObserver(_ observerID: UUID) {
        logObservers[observerID] = nil
    }

    private func update(_ jobID: UUID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            return
        }
        change(&jobs[index])
        publish()
    }

    private func publish() {
        let current = state
        for observer in observers.values { observer(current) }
    }

    private func removeObserver(_ observerID: UUID) {
        observers[observerID] = nil
    }
}

public enum JobQueueError: LocalizedError, Equatable {
    case languageModelRequired
    case keyReadFailed(String)
    case nothingToSave
    case nothingToRetranscribe
    case noMediaToTranscribe
    case noSpeechModel
    case nothingToProofread
    case noOriginalsToProofread

    public var errorDescription: String? {
        switch self {
        case .nothingToSave: "Only finished files with written subtitles can be saved."
        case .keyReadFailed(let message): message
        case .languageModelRequired: "Translating subtitles needs the language model: turn it on and choose a model in Settings › LLM."
        case .nothingToRetranscribe: "Select the lines to transcribe again."
        case .noMediaToTranscribe: "There is no media file to transcribe for these subtitles."
        case .noSpeechModel: "Choose a speech model in the toolbar first."
        case .nothingToProofread: "Only Japanese transcripts can be proofread: select lines of a file whose speech model writes Japanese."
        case .noOriginalsToProofread: "The selected lines have no recognized original to correct: they were added or retimed after the language model ran."
        }
    }
}
