import Foundation
import TranscriberCore

/// What the inspector shows for one file, worked out from the job alone: its
/// facts, and the one thing to do next.
struct JobInspectorContent: Equatable {
    enum NextStep: Equatable {
        /// Waiting, and nothing runs.
        case start
        case cancel
        case retry
        /// Edited, or made but never written.
        case save
        case translate
        case showSubtitles
    }

    struct Fact: Equatable {
        let name: String
        let value: String
    }

    let facts: [Fact]
    let nextStep: NextStep?

    init(job: Job, isEdited: Bool, isQueueRunning: Bool, canRetry: Bool) {
        facts = Self.facts(of: job)
        nextStep = switch job.status {
        case .queued: isQueueRunning ? .cancel : .start
        case .failed, .cancelled:
            if !job.pendingOutputURLs.isEmpty { .save } else { canRetry ? .retry : nil }
        case .completed:
            if isEdited {
                .save
            } else if job.kind == .subtitleEditing {
                .translate
            } else {
                job.outputURLs.isEmpty ? nil : .showSubtitles
            }
        default: .cancel
        }
    }

    private static func facts(of job: Job) -> [Fact] {
        var facts: [Fact] = []
        switch job.kind {
        case .transcription(let model): facts.append(Fact(name: String(localized: "Model"), value: model.displayName))
        case .subtitleTranslation: facts.append(Fact(name: String(localized: "Task"), value: String(localized: "Translation")))
        case .subtitleEditing: facts.append(Fact(name: String(localized: "Task"), value: String(localized: "Editing")))
        }
        if let language = job.translationLanguage {
            facts.append(Fact(name: String(localized: "Translated into"), value: language))
        }
        if !job.segments.isEmpty {
            if job.kind != .subtitleEditing {
                facts.append(Fact(name: String(localized: "Subtitles"), value: job.segments.count.formatted()))
            }
            // Only finished speech recognition says how sure it was.
            let doubtful = job.segments.count { $0.confidence?.isDoubtful == true }
            if job.status == .completed, doubtful > 0 {
                facts.append(Fact(name: String(localized: "Doubtful"), value: doubtful.formatted()))
            }
        }
        return facts
    }
}
