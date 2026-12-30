import Foundation
import JobQueue
import Observation
import TranscriberCore

/// The activity log and a one-line summary of what is happening now.
@Observable
final class ActivityViewModel {
    private static let capacity = 5_000
    /// Dropped together once the log is full, so the window rebuilds its rows
    /// now and then rather than for every new entry.
    private static let trimmedCount = 500

    /// Which entries the log shows.
    enum Scope: CaseIterable {
        /// Also timings, counts and file paths.
        case everything
        /// The main steps and problems.
        case steps
        /// Warnings and errors only.
        case issues

        var title: String {
            switch self {
            case .everything: String(localized: "All")
            case .steps: String(localized: "Steps")
            case .issues: String(localized: "Issues")
            }
        }

        func includes(_ level: LogEntry.Level) -> Bool {
            switch self {
            case .everything: true
            case .steps: level != .detail
            case .issues: level == .warning || level == .error
            }
        }
    }

    /// A row of the log: entries under the name of the file they belong to.
    enum LogItem: Equatable {
        /// Starts a file's entries; the id is the first one's.
        case file(id: UUID, name: String)
        case entry(LogEntry)

        var entry: LogEntry? {
            if case .entry(let entry) = self { entry } else { nil }
        }
    }

    private(set) var entries: [LogEntry] = []
    private(set) var scope = Scope.everything
    private(set) var searchText = ""
    /// Each job's file name, kept after the job leaves the list: the log stays.
    private var fileNames: [UUID: String] = [:]
    private(set) var isBusy = false
    /// Files whose failure, warning or cancellation the list and banner show.
    private var flaggedJobIDs: Set<UUID> = []
    /// A queue position, or how many files are being recognized in parallel.
    private(set) var queuePositionText: String?
    /// The running job's step, e.g. "Transcribing".
    private(set) var stepText: String?
    /// 0…1 while a step with known progress runs.
    private(set) var fractionCompleted: Double?
    /// "153/309, about 4 min left".
    private(set) var progressDetailText: String?

    /// Progress of all files in the queue, for the Dock icon; nil when idle.
    private(set) var queueFraction: Double?
    /// Files not finished yet, for the Dock badge.
    private(set) var remainingFileCount = 0

    typealias RunSummary = JobQueue.RunSummary

    /// Set when the queue goes idle after working, for a notification.
    private(set) var finishedRun: RunSummary?

    /// When the running job's current counted step began, for the estimate.
    @ObservationIgnored private var stepStart: (jobID: UUID, step: String, date: Date)?

    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    init(queue: JobQueue) {
        tasks.append(Task { [weak self] in
            for await entry in await queue.logs() {
                self?.append(entry)
            }
        })
        tasks.append(Task { [weak self] in
            for await state in await queue.states() {
                self?.apply(state)
            }
        })
    }

    deinit {
        tasks.forEach { $0.cancel() }
    }

    /// The status bar's first line when idle: empty unless the last main step
    /// went wrong and nothing else shows it.
    var idleText: String {
        unshownProblem.map(message(of:)) ?? ""
    }

    var latestLevel: LogEntry.Level? {
        unshownProblem?.level
    }

    private var unshownProblem: LogEntry? {
        guard let last = entries.last(where: { $0.level != .detail }), last.level != .info,
              !(last.jobID.map(flaggedJobIDs.contains) ?? false) else {
            return nil
        }
        return last
    }

    var visibleEntries: [LogEntry] {
        entries.filter { entry in
            scope.includes(entry.level) && (searchText.isEmpty || entry.message.localizedStandardContains(searchText)
                || (entry.jobID.flatMap { fileNames[$0] }?.localizedStandardContains(searchText) ?? false))
        }
    }

    /// The visible entries in order, with a file heading wherever the file
    /// changes. Two files' steps can alternate: one is translated while the
    /// next is recognized.
    var logItems: [LogItem] {
        var items: [LogItem] = []
        var currentJobID: UUID?
        for entry in visibleEntries {
            if let jobID = entry.jobID, jobID != currentJobID {
                currentJobID = jobID
                items.append(.file(id: entry.id, name: fileNames[jobID] ?? String(localized: "File")))
            }
            items.append(.entry(entry))
        }
        return items
    }

    /// "128 entries, 2 issues".
    var logSummary: String {
        guard !entries.isEmpty else { return "" }
        let count = entries.count == 1 ? String(localized: "1 entry") : String(localized: "\(entries.count) entries")
        let issues = entries.count { Scope.issues.includes($0.level) }
        guard issues > 0 else { return count }
        return count + ", " + (issues == 1 ? String(localized: "1 issue") : String(localized: "\(issues) issues"))
    }

    /// The message under its file's heading: without the file name the queue
    /// starts many messages with.
    func message(of entry: LogEntry) -> String {
        guard let name = entry.jobID.flatMap({ fileNames[$0] }), entry.message.hasPrefix(name + ": ") else { return entry.message }
        let message = entry.message.dropFirst(name.count + 2)
        return message.prefix(1).uppercased() + message.dropFirst()
    }

    func time(of entry: LogEntry) -> String {
        dateFormatter.string(from: entry.date)
    }

    func line(for entry: LogEntry) -> String {
        let marker = switch entry.level {
        case .info, .detail: " "
        case .warning: "!"
        case .error: "✕"
        }
        let indent = entry.level == .detail ? "    " : ""
        return "\(dateFormatter.string(from: entry.date)) \(marker) \(indent)\(entry.message)"
    }

    func setScope(_ scope: Scope) {
        self.scope = scope
    }

    func search(_ text: String) {
        searchText = text.trimmingCharacters(in: .whitespaces)
    }

    func clear() {
        entries = []
    }

    private func append(_ entry: LogEntry) {
        entries.append(entry)
        if entries.count > Self.capacity {
            entries.removeFirst(entries.count - Self.capacity + Self.trimmedCount)
        }
    }

    private func apply(_ state: JobQueue.State) {
        let newNames = state.jobs.filter { fileNames[$0.id] == nil }
        if !newNames.isEmpty {
            for job in newNames { fileNames[job.id] = job.sourceURL.lastPathComponent }
        }
        flaggedJobIDs = Set(state.jobs.filter { job in
            switch job.status {
            case .failed, .cancelled: true
            default: job.warning != nil
            }
        }.map(\.id))
        let jobs = state.jobs.filter { $0.kind != .subtitleEditing }
        let running = jobs.first { !$0.status.isFinished && $0.status != .queued }
        isBusy = state.isRunning
        if finishedRun != state.finishedRun { finishedRun = state.finishedRun }
        remainingFileCount = jobs.filter { !$0.status.isFinished }.count
        if isBusy {
            let total = jobs.reduce(0.0) { sum, job in
                sum + (job.status.isFinished ? 1 : job.status.fractionCompleted ?? 0)
            }
            queueFraction = total / Double(max(jobs.count, 1))
        } else {
            queueFraction = nil
        }
        queuePositionText = isBusy ? Self.positionText(for: jobs.lazy.map(\.status)) : nil
        guard let running else {
            stepText = nil
            fractionCompleted = nil
            progressDetailText = nil
            stepStart = nil
            return
        }
        let counted: (step: String, completed: Int, total: Int)? = switch running.status {
        case .transcribing(let completed, let total): (String(localized: "Transcribing"), completed, total)
        case .refining(let completed, let total): (String(localized: "Improving with LLM"), completed, total)
        default: nil
        }
        let uncountedStep: String = switch running.status {
        case .loadingModel: String(localized: "Loading model")
        case .readingSubtitles: String(localized: "Reading subtitles")
        case .decodingAudio: String(localized: "Reading audio")
        case .detectingSpeech: String(localized: "Finding speech")
        case .exporting: String(localized: "Writing subtitles")
        default: String(localized: "Working")
        }
        stepText = counted?.step ?? uncountedStep
        fractionCompleted = running.status.fractionCompleted
        guard let counted else {
            progressDetailText = nil
            return
        }
        if stepStart?.jobID != running.id || stepStart?.step != counted.step {
            stepStart = (running.id, counted.step, Date())
        }
        var detail = "\(counted.completed)/\(counted.total)"
        if let remaining = remainingTime(completed: counted.completed, total: counted.total) {
            detail += ", " + remaining
        }
        progressDetailText = detail
    }

    /// The bar and ETA still describe the first active file, whose row omits
    /// its own progress. A language-model step may be ahead of both ASR files.
    static func positionText(for statuses: some Collection<JobStatus>) -> String? {
        guard statuses.count > 1 else { return nil }
        func recognizing(_ status: JobStatus) -> Bool {
            switch status {
            case .loadingModel, .decodingAudio, .detectingSpeech, .transcribing: true
            default: false
            }
        }
        let count = statuses.count(where: recognizing)
        if count > 1, let first = statuses.first(where: { !$0.isFinished && $0 != .queued }) {
            return recognizing(first) ? String(localized: "\(count) in parallel") : String(localized: "+ \(count) transcribing")
        }
        let finished = statuses.count(where: \.isFinished)
        return String(localized: "\(min(finished + 1, statuses.count)) of \(statuses.count)")
    }

    /// From the pace so far; nothing until there is enough to go on.
    private func remainingTime(completed: Int, total: Int) -> String? {
        guard let stepStart, completed >= 2, completed < total else {
            return nil
        }
        let elapsed = Date().timeIntervalSince(stepStart.date)
        guard elapsed >= 3 else {
            return nil
        }
        let remaining = elapsed / Double(completed) * Double(total - completed)
        if remaining < 60 {
            return String(localized: "less than a minute left")
        }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .short
        formatter.allowedUnits = remaining >= 3600 ? [.hour, .minute] : [.minute]
        formatter.maximumUnitCount = 2
        return String(localized: "about \(formatter.string(from: remaining) ?? "") left")
    }
}
