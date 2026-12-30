import Foundation
import JobQueue
import LLMTranslation
import Observation
import TranscriberCore

/// The list of files and what is happening to them.
@Observable
final class JobQueueViewModel {
    struct Row: Identifiable, Equatable {
        enum Outcome: Equatable {
            case none
            case done
            case warning
            case failed
        }

        let id: UUID
        let fileName: String
        let modelName: String
        /// Full status, for the tooltip.
        let statusText: String
        /// Only what nothing else on screen says; often empty.
        let shortStatus: String
        let outcome: Outcome
        let isRunning: Bool
        let canCancel: Bool
        let sourceURL: URL
        let outputURLs: [URL]
    }


    private(set) var rows: [Row] = []
    private(set) var jobs: [Job] = []
    private(set) var selectedJobID: UUID?
    var isMissingModels: Bool { !mediaAwaitingSetupChoice.isEmpty }
    var pendingMediaURLs: [URL] { confirmedPendingMedia + mediaAwaitingSetupChoice }
    private var mediaAwaitingSetupChoice: [URL] = []
    private var confirmedPendingMedia: [URL] = []
    /// Media files with subtitles next to them, waiting for the user to
    /// choose between translating those subtitles and transcribing again.
    private(set) var pendingSubtitleChoice: FileIntake?
    @ObservationIgnored private var waitingChoices: [FileIntake] = []
    @ObservationIgnored private var lastIntake: Task<Void, Never>?
    @ObservationIgnored private var activeScan: Task<FileIntake, Never>?
    /// Files were added but none is audio, video or subtitles the app reads.
    private(set) var foundNothingToAdd = false
    /// A job to show as soon as the queue's snapshot lists it.
    @ObservationIgnored private var awaitedSelection: UUID?
    /// Jobs whose subtitles were edited since they were last written.
    private(set) var unsavedJobIDs: Set<UUID> = []
    /// Jobs with lines at the language model again (one request each at a time).
    private(set) var retranslatingJobIDs: Set<UUID> = []
    /// Jobs with a stretch being transcribed again.
    private(set) var retranscribingJobIDs: Set<UUID> = []

    private let queue: JobQueue
    private let settingsStore: SettingsStore
    private let apiKeyStore: any APIKeyStoring
    private let library: ModelLibrary
    private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var modelObserver: ObservationBinder?
    @ObservationIgnored private var editTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var revisions: [UUID: Int] = [:]
    /// Protect source-line edits until a queue snapshot acknowledges them.
    @ObservationIgnored private var editedOriginals: [UUID: [TimedText]] = [:]

    init(queue: JobQueue, settingsStore: SettingsStore, apiKeyStore: any APIKeyStoring, library: ModelLibrary) {
        self.queue = queue
        self.settingsStore = settingsStore
        self.apiKeyStore = apiKeyStore
        self.library = library
        snapshotTask = Task { [weak self] in
            for await state in await queue.states() {
                self?.apply(state)
            }
        }
        modelObserver = ObservationBinder { [weak self] in self?.enqueuePendingMedia() }
    }

    isolated deinit {
        snapshotTask?.cancel()
        lastIntake?.cancel()
        activeScan?.cancel()
    }

    var selectedJob: Job? {
        jobs.first { $0.id == selectedJobID }
    }

    /// The selected file's name, or the app name.
    var windowTitle: String {
        selectedJob?.sourceURL.lastPathComponent ?? "Transcriber"
    }

    private(set) var isRunning = false

    var canStart: Bool {
        jobs.contains { $0.status == .queued }
    }

    var hasFinishedJobs: Bool {
        jobs.contains { $0.status.isFinished && !unsavedJobIDs.contains($0.id) && !hasEditorRequest($0.id) }
    }

    /// The models in the models folder, for the toolbar's model menu.
    var models: [RecognitionModel] {
        library.models
    }

    var selectedModelID: String? {
        library.selectedModel?.id
    }

    // MARK: Intents

    /// Files added from now on use this model.
    func selectModel(id: String) {
        settingsStore.update { $0.modelID = id }
    }

    enum SubtitleChoice {
        case editSubtitles
        case translateSubtitles
        case transcribe
        case cancel
    }

    /// What a subtitle file is open for; switching moves between its jobs.
    enum SubtitleMode {
        case edit
        case translate
    }

    /// Adds media files to transcribe with the chosen model and subtitle
    /// files to translate, also from inside folders. Media files that already
    /// have subtitles wait in `pendingSubtitleChoice` for the user. With no
    /// speech model installed, media waits while the user sets one up.
    @discardableResult
    func addFiles(_ urls: [URL]) -> Task<Void, Never> {
        // Finder can deliver several open events in quick succession. A small
        // second drop must not get its prompt ahead of a large first one.
        let previous = lastIntake
        let task = Task { [weak self] in
            await previous?.value
            guard self != nil, !Task.isCancelled else { return }
            let scan = Task.detached(priority: .userInitiated) { FileIntake(urls) }
            self?.activeScan = scan
            let intake = await withTaskCancellationHandler {
                await scan.value
            } onCancel: {
                scan.cancel()
            }
            self?.activeScan = nil
            guard let self, !Task.isCancelled else { return }
            if intake.isEmpty {
                foundNothingToAdd = !urls.isEmpty
            } else if intake.mediaWithSubtitles.isEmpty {
                enqueue(intake)
            } else if pendingSubtitleChoice != nil {
                waitingChoices.append(intake)
            } else {
                pendingSubtitleChoice = intake
            }
        }
        lastIntake = task
        return task
    }

    func resolveSubtitleChoice(_ choice: SubtitleChoice) {
        guard var intake = pendingSubtitleChoice else {
            return
        }
        pendingSubtitleChoice = waitingChoices.isEmpty ? nil : waitingChoices.removeFirst()
        let subtitles = intake.mediaWithSubtitles.map { (subtitleURL: $0.subtitleURL, mediaURL: Optional($0.mediaURL)) }
        switch choice {
        case .editSubtitles:
            intake.subtitleFiles += subtitles.map { FileIntake.SubtitleFile(subtitleURL: $0.subtitleURL, mediaURL: $0.mediaURL) }
        case .translateSubtitles:
            translateMatchingSubtitles(subtitles)
        case .transcribe:
            intake.mediaToTranscribe += intake.mediaWithSubtitles.map(\.mediaURL)
        case .cancel:
            return
        }
        intake.mediaWithSubtitles = []
        enqueue(intake)
    }

    private typealias SubtitleInput = (subtitleURL: URL, mediaURL: URL?)
    private typealias TranslationBatch = (files: [SubtitleInput], lines: [TimedText]?)

    private func translateMatchingSubtitles(_ files: [SubtitleInput]) {
        // Take editor snapshots at the time of the choice. An empty snapshot
        // means the user deleted everything, so never fall back to that file.
        var editors: [URL: [TimedText]] = [:]
        for job in jobs where job.kind == .subtitleEditing && job.status == .completed {
            editors[job.sourceURL.standardizedFileURL] = job.segments
        }
        var batches: [TranslationBatch] = []
        for file in files {
            if let lines = editors[file.subtitleURL.standardizedFileURL] {
                if !lines.isEmpty { batches.append(([file], lines)) }
            } else if let last = batches.indices.last, batches[last].lines == nil {
                batches[last].files.append(file)
            } else {
                batches.append(([file], nil))
            }
        }
        guard !batches.isEmpty else { return }
        let configuration = settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore)
        Task { [queue] in
            await Self.submitTranslations(batches, configuration: configuration, to: queue)
        }
    }

    // Submit the entire choice in one queue turn so Stop cannot fall between
    // files. Only adjacent inputs read from disk may share a batch.
    private static func submitTranslations(
        _ batches: [TranslationBatch], configuration: JobQueue.Configuration, to queue: isolated JobQueue
    ) {
        for batch in batches {
            queue.addSubtitleTranslations(batch.files, lines: batch.lines, startWith: configuration)
        }
    }

    private func enqueue(_ intake: FileIntake) {
        let subtitles = intake.subtitleFiles.map { (subtitleURL: $0.subtitleURL, mediaURL: $0.mediaURL) }
        if !subtitles.isEmpty {
            Task {
                // Ready at once: show the first one in the editor.
                if let first = await queue.openSubtitles(subtitles).first {
                    selectOnceListed(first)
                } else if let open = jobs.first(where: { job in
                    job.kind == .subtitleEditing && subtitles.contains { $0.subtitleURL.standardizedFileURL == job.sourceURL.standardizedFileURL }
                }) {
                    select(jobID: open.id)  // already in the list
                }
            }
        }
        let media = intake.mediaToTranscribe
        guard !media.isEmpty else {
            return
        }
        library.reloadIfFolderChanged()
        if library.selectedModel == nil {
            mediaAwaitingSetupChoice += media
        } else {
            confirmedPendingMedia += media
            enqueuePendingMedia()
        }
    }

    private func enqueuePendingMedia() {
        // Always observe the selection, even with no media waiting.
        guard let model = library.selectedModel, !confirmedPendingMedia.isEmpty else { return }
        let media = confirmedPendingMedia
        confirmedPendingMedia = []
        Task {
            let configuration = await queue.isRunning ? settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore) : nil
            await queue.add(media, model: model, ifRunning: configuration)
        }
    }

    /// The editor changed a job's subtitles; they are written on Save.
    func updateSubtitles(of jobID: UUID, to lines: [TimedText], originals: [TimedText]? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }), jobs[index].status == .completed else { return }
        // Switching away and back before the next actor snapshot must show this edit.
        jobs[index].segments = lines
        if let originals {
            jobs[index].linesBeforeLanguageModel = originals
            editedOriginals[jobID] = originals
        }
        markEdited(jobID)
        let previous = editTasks[jobID]
        editTasks[jobID] = Task { [queue] in
            await previous?.value
            await queue.replaceSegments(of: jobID, with: lines, originals: originals)
        }
    }

    /// The answer for a file that is no longer shown, so there is no editor
    /// to put it in: it goes to the job itself. Lines edited, retimed or
    /// removed since they were sent are left alone.
    func applyRetranslation(_ newLines: [TimedText], sentLines: [TimedText], to jobID: UUID) {
        guard newLines.count == sentLines.count, var lines = jobs.first(where: { $0.id == jobID })?.segments else { return }
        for index in newLines.indices where lines.indices.contains(index) && lines[index] == sentLines[index] {
            lines[index].text = newLines[index].text
        }
        if lines != jobs.first(where: { $0.id == jobID })?.segments {
            updateSubtitles(of: jobID, to: lines)
        }
    }

    /// The same for a stretch transcribed again; false when the lines
    /// changed since.
    func applyRetranscription(_ result: JobQueue.Retranscription, sentLines: [TimedText], to jobID: UUID) -> Bool {
        guard jobs.first(where: { $0.id == jobID })?.segments == sentLines else { return false }
        updateSubtitles(of: jobID, to: result.lines, originals: result.originals)
        return true
    }

    private func markEdited(_ jobID: UUID) {
        revisions[jobID, default: 0] += 1
        unsavedJobIDs.insert(jobID)
    }

    /// A newer queue snapshot can replace the one acknowledging a source
    /// edit. Once the edit is committed, let later proofreading through.
    private func waitForEdits(to jobID: UUID) async {
        let revision = revisions[jobID]
        await editTasks[jobID]?.value
        if revision == revisions[jobID] { editedOriginals[jobID] = nil }
    }

    private func hasEditorRequest(_ jobID: UUID) -> Bool {
        retranscribingJobIDs.contains(jobID) || retranslatingJobIDs.contains(jobID)
    }

    /// The language model is on and has a model to send lines to.
    var canUseLanguageModel: Bool {
        let llm = settingsStore.settings.llm
        return llm.isEnabled && !llm.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Keep the language used for this file when the user changes the target.
    func subtitleLanguage(of job: Job) -> String? {
        SpellingLanguage.of(job, targetLanguage: job.translationLanguage ?? settingsStore.settings.llm.targetLanguage)
    }

    /// Both sides of the glossary's entries: names and terms with a known
    /// spelling, for Check Consistency.
    var glossaryTerms: [String] {
        settingsStore.settings.llm.glossaryEntries.flatMap { [$0.source, $0.target] }
    }

    /// Sends the chosen lines through the language model again; see
    /// `JobQueue.retranslate`.
    func retranslate(_ lineIndices: [Int], of lines: [TimedText], in jobID: UUID) async throws -> JobQueue.Retranslation {
        guard let llm = settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore).llm else {
            throw JobQueueError.languageModelRequired
        }
        retranslatingJobIDs.insert(jobID)
        defer { retranslatingJobIDs.remove(jobID) }
        await waitForEdits(to: jobID)
        let result = try await queue.retranslate(lineIndices, of: lines, in: jobID, with: llm)
        if result.correctedOriginals != nil, jobs.first(where: { $0.id == jobID })?.writesOriginalLines == true {
            markEdited(jobID)
        }
        return result
    }

    /// Whether the job's Japanese transcript can be proofread now: the
    /// language model is usable, the job is done, and no other request for
    /// it is running. Not for files whose speech model writes Chinese.
    func canProofread(jobID: UUID) -> Bool {
        guard canUseLanguageModel, let job = jobs.first(where: { $0.id == jobID }) else {
            return false
        }
        return JobQueue.canProofread(job) && !retranslatingJobIDs.contains(jobID) && !retranscribingJobIDs.contains(jobID)
    }

    /// Sends the chosen lines to the language model only to fix what the
    /// speech model misheard; see `JobQueue.proofread`. Corrected originals
    /// that go into bilingual files make the job unsaved.
    func proofread(_ lineIndices: [Int], of lines: [TimedText], in jobID: UUID) async throws -> JobQueue.Proofreading {
        guard let llm = settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore).llm else {
            throw JobQueueError.languageModelRequired
        }
        retranslatingJobIDs.insert(jobID)
        defer { retranslatingJobIDs.remove(jobID) }
        await waitForEdits(to: jobID)
        let result = try await queue.proofread(lineIndices, of: lines, in: jobID, with: llm)
        if result.correctedOriginals, result.correctedCount > 0, jobs.first(where: { $0.id == jobID })?.writesOriginalLines == true {
            markEdited(jobID)
        }
        return result
    }

    /// Whether the job has media to transcribe part of again.
    func canRetranscribe(jobID: UUID) -> Bool {
        guard let job = jobs.first(where: { $0.id == jobID }) else {
            return false
        }
        return job.status == .completed && job.mediaURL != nil && (job.model != nil || library.selectedModel != nil)
            && !hasEditorRequest(jobID)
    }

    /// Transcribes the time the chosen lines cover again (and translates
    /// the new lines when the job was translated); see `JobQueue.retranscribe`.
    /// A job without a model of its own uses the toolbar's.
    func retranscribe(_ lineIndices: [Int], of lines: [TimedText], in jobID: UUID) async throws -> JobQueue.Retranscription {
        let configuration = settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore)
        retranscribingJobIDs.insert(jobID)
        defer { retranscribingJobIDs.remove(jobID) }
        await waitForEdits(to: jobID)
        return try await queue.retranscribe(
            lineIndices, of: lines, in: jobID, model: library.selectedModel, configuration: configuration
        )
    }

    /// Writes the job's subtitle files again.
    func saveSubtitles(of jobID: UUID) async throws {
        let revision = revisions[jobID]
        await waitForEdits(to: jobID)
        _ = try await queue.saveSubtitles(of: jobID)
        guard revision == revisions[jobID] else { return }
        editTasks[jobID] = nil
        unsavedJobIDs.remove(jobID)
    }

    func saveAllSubtitles() async throws {
        while let jobID = unsavedJobIDs.first {
            try await saveSubtitles(of: jobID)
        }
    }

    /// The mode of the job's subtitle file, or nil for a transcription.
    static func subtitleMode(of job: Job) -> SubtitleMode? {
        switch job.kind {
        case .subtitleEditing: .edit
        case .subtitleTranslation: .translate
        case .transcription: nil
        }
    }

    /// Edit: the file's editing job (opened if needed). Translate: its
    /// translation, or a new one of `lines` (the editor's current lines),
    /// started right away. A translation that failed is made again.
    func switchMode(of jobID: UUID, to mode: SubtitleMode, lines: [TimedText]) {
        guard let job = jobs.first(where: { $0.id == jobID }), let current = Self.subtitleMode(of: job), current != mode else {
            return
        }
        let file = (subtitleURL: job.sourceURL, mediaURL: job.mediaURL)
        let counterpart = jobs.last { other in
            other.sourceURL == job.sourceURL && Self.subtitleMode(of: other) == mode && other.status != .cancelled
        }
        if let counterpart, mode == .edit || !Self.isFailed(counterpart) {
            select(jobID: counterpart.id)
            return
        }
        Task {
            switch mode {
            case .edit:
                if let opened = await queue.openSubtitles([file]).first {
                    selectOnceListed(opened)
                }
            case .translate:
                // An empty editor must never send deleted text from the disk copy.
                guard !lines.isEmpty else { return }
                let configuration = settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore)
                if let created = await queue.addSubtitleTranslations([file], lines: lines, startWith: configuration).first {
                    selectOnceListed(created)
                }
            }
        }
    }

    private static func isFailed(_ job: Job) -> Bool {
        if case .failed = job.status { true } else { false }
    }

    private func editorLines(for job: Job) -> [TimedText]? {
        jobs.first {
            $0.kind == .subtitleEditing && $0.status == .completed &&
                $0.sourceURL.standardizedFileURL == job.sourceURL.standardizedFileURL
        }?.segments
    }

    /// A failed or cancelled job that can run again. One whose subtitles are
    /// made but could not be written is saved again instead.
    func canRetry(jobID: UUID) -> Bool {
        guard let job = jobs.first(where: { $0.id == jobID }), Self.isFailed(job) || job.status == .cancelled,
              job.pendingOutputURLs.isEmpty else {
            return false
        }
        if job.kind == .subtitleTranslation { return editorLines(for: job)?.isEmpty != true }
        guard let model = job.model else { return true }
        return modelChange(for: jobID) != nil && models.contains { $0.id == model.id }
    }

    /// Runs the job again as it was asked for: the same speech model, or for
    /// a translation the lines the editor has now, else the file's.
    func retry(jobID: UUID) {
        guard canRetry(jobID: jobID), let job = jobs.first(where: { $0.id == jobID }) else { return }
        if let model = job.model {
            changeModel(of: jobID, toModelWithID: model.id)
            return
        }
        let file = (subtitleURL: job.sourceURL, mediaURL: job.mediaURL)
        Task {
            if job.kind == .subtitleEditing {
                await queue.remove(jobID)
                if let opened = await queue.openSubtitles([file]).first {
                    selectOnceListed(opened)
                }
            } else {
                let configuration = settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore)
                if let created = await queue.retryTranslation(jobID, editedLines: editorLines(for: job), configuration: configuration) {
                    selectOnceListed(created)
                }
            }
        }
    }

    func dismissNothingToAdd() {
        foundNothingToAdd = false
    }

    func resolveMissingModels(setUp: Bool) {
        if setUp { confirmedPendingMedia += mediaAwaitingSetupChoice }
        mediaAwaitingSetupChoice = []
        enqueuePendingMedia()
    }

    func startQueue() {
        startQueue(usesLanguageModel: true)
    }

    /// `usesLanguageModel` false: the debug snapshot run, which must not
    /// send the user's lines to their LLM service.
    func startQueue(usesLanguageModel: Bool) {
        var configuration = settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore)
        if !usesLanguageModel {
            configuration.llm = nil
        }
        Task { await queue.start(configuration: configuration) }
    }

    /// Interrupts the current file (it goes back to waiting) and stops.
    func stopQueue() {
        Task { await queue.stop() }
    }

    /// What the job's Model menu does, or nil when it cannot change: a
    /// waiting transcription switches models, a finished one is transcribed
    /// again (not while it has unsaved edits).
    enum ModelChange {
        case switchModel
        case transcribeAgain
    }

    func modelChange(for jobID: UUID) -> ModelChange? {
        guard let job = jobs.first(where: { $0.id == jobID }), job.model != nil, !hasEditorRequest(jobID) else {
            return nil
        }
        if job.status == .queued {
            return .switchModel
        }
        return job.status.isFinished && !unsavedJobIDs.contains(jobID) ? .transcribeAgain : nil
    }

    struct ModelChoice: Equatable {
        let modelID: String
        let title: String
        /// The waiting job's current model.
        let isCurrent: Bool
    }

    /// The installed models for the job's Model menu.
    func modelChoices(for jobID: UUID) -> [ModelChoice] {
        let change = modelChange(for: jobID)
        let currentID = jobs.first { $0.id == jobID }?.model?.id
        return models.map { model in
            ModelChoice(modelID: model.id, title: model.displayName, isCurrent: change == .switchModel && model.id == currentID)
        }
    }

    /// Transcribes the file with another model; a finished file starts again.
    func changeModel(of jobID: UUID, toModelWithID modelID: String) {
        guard let change = modelChange(for: jobID), let model = models.first(where: { $0.id == modelID }) else {
            return
        }
        Task {
            let running = await queue.isRunning
            let configuration = change == .transcribeAgain || running
                ? settingsStore.settings.queueConfiguration(apiKeys: apiKeyStore) : nil
            await queue.changeModel(of: jobID, to: model, configuration: configuration)
        }
    }

    func cancel(jobID: UUID) {
        Task { await queue.cancel(jobID) }
    }

    func remove(jobID: UUID) {
        unsavedJobIDs.remove(jobID)
        revisions[jobID] = nil
        editTasks[jobID] = nil
        editedOriginals[jobID] = nil
        Task { await queue.remove(jobID) }
    }

    /// Finished files leave the list, except those with unsaved edits.
    func clearFinished() {
        let removable = jobs.filter { $0.status.isFinished && !unsavedJobIDs.contains($0.id) && !hasEditorRequest($0.id) }.map(\.id)
        Task {
            for jobID in removable where !unsavedJobIDs.contains(jobID) && !hasEditorRequest(jobID) {
                revisions[jobID] = nil
                editTasks[jobID] = nil
                editedOriginals[jobID] = nil
                await queue.remove(jobID)
            }
        }
    }

    func select(jobID: UUID?) {
        awaitedSelection = nil
        selectedJobID = jobID
    }

    // MARK: Private

    /// Selects a job just created: a snapshot from before it may still be on
    /// its way, and would drop a selection it does not list.
    private func selectOnceListed(_ jobID: UUID) {
        if jobs.contains(where: { $0.id == jobID }) {
            select(jobID: jobID)
        } else {
            awaitedSelection = jobID
        }
    }

    private func apply(_ state: JobQueue.State) {
        var incoming = state.jobs
        for index in incoming.indices {
            let id = incoming[index].id
            if case .failed = incoming[index].status, !incoming[index].pendingOutputURLs.isEmpty {
                unsavedJobIDs.insert(id)
            }
            if editTasks[id] != nil, incoming[index].status == .completed,
               let local = jobs.first(where: { $0.id == id }), local.segments != incoming[index].segments {
                incoming[index].segments = local.segments
            }
            if let originals = editedOriginals[id], incoming[index].status == .completed {
                if incoming[index].linesBeforeLanguageModel == originals {
                    editedOriginals[id] = nil
                } else {
                    incoming[index].linesBeforeLanguageModel = originals
                }
            }
        }
        if !unsavedJobIDs.isEmpty { unsavedJobIDs.formIntersection(incoming.map(\.id)) }
        isRunning = state.isRunning
        jobs = incoming
        // The status bar reports this one's progress.
        let reported = isRunning ? jobs.first { $0.kind != .subtitleEditing && Self.isInProgress($0) }?.id : nil
        rows = jobs.map { Self.row(for: $0, isReported: $0.id == reported) }
        if let selectedJobID, !jobs.contains(where: { $0.id == selectedJobID }) {
            self.selectedJobID = nil
        }
        if let awaitedSelection, jobs.contains(where: { $0.id == awaitedSelection }) {
            select(jobID: awaitedSelection)
        }
    }

    private static func row(for job: Job, isReported: Bool) -> Row {
        Row(
            id: job.id,
            fileName: job.sourceURL.lastPathComponent,
            modelName: taskName(for: job),
            statusText: statusText(for: job),
            shortStatus: isReported ? "" : shortStatus(for: job),
            outcome: outcome(of: job),
            isRunning: isInProgress(job),
            canCancel: !job.status.isFinished && job.status != .exporting,
            sourceURL: job.sourceURL,
            outputURLs: job.outputURLs
        )
    }

    /// The speech model, or what is being done with a subtitle file.
    private static func taskName(for job: Job) -> String {
        switch job.kind {
        case .transcription(let model): model.displayName
        case .subtitleTranslation: String(localized: "Translation")
        case .subtitleEditing: String(localized: "Subtitles")
        }
    }

    private static func shortStatus(for job: Job) -> String {
        switch job.status {
        case .queued: String(localized: "Waiting")
        case .readingSubtitles: String(localized: "Reading subtitles")
        case .loadingModel: String(localized: "Loading model")
        case .decodingAudio: String(localized: "Reading audio")
        case .detectingSpeech: String(localized: "Finding speech")
        case .transcribing, .refining, .exporting:
            (job.status.fractionCompleted ?? 0).formatted(.percent.precision(.fractionLength(0)))
        case .completed, .failed: ""  // the row's icon says it
        case .cancelled: String(localized: "Cancelled")
        }
    }

    private static func isInProgress(_ job: Job) -> Bool {
        !job.status.isFinished && job.status != .queued
    }

    private static func outcome(of job: Job) -> Row.Outcome {
        switch job.status {
        case .completed: job.warning == nil ? .done : .warning
        case .failed: .failed
        default: .none
        }
    }

    private static func statusText(for job: Job) -> String {
        if job.status == .completed, let warning = job.warning {
            return String(localized: "Done. \(warning)")
        }
        return switch job.status {
        case .queued: String(localized: "Waiting")
        case .loadingModel: String(localized: "Loading model…")
        case .decodingAudio: String(localized: "Reading audio…")
        case .readingSubtitles: String(localized: "Reading subtitles…")
        case .detectingSpeech: String(localized: "Detecting speech…")
        case .transcribing(let completed, let total): String(localized: "Transcribing \(completed)/\(total)")
        case .refining(let completed, let total): String(localized: "Improving with LLM \(completed)/\(total)")
        case .exporting: String(localized: "Writing subtitles…")
        case .completed: String(localized: "Done")
        case .failed(let message): String(localized: "Failed: \(message)")
        case .cancelled: String(localized: "Cancelled")
        }
    }
}
