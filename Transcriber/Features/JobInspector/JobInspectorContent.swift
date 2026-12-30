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
        case showSubtitles
    }

    struct Fact: Equatable {
        let name: String
        let value: String
    }

    let facts: [Fact]
    let nextStep: NextStep?

    init(job: Job, isEdited: Bool, isQueueRunning: Bool, canRetry: Bool, selectedModelID: String?) {
        facts = Self.facts(of: job, selectedModelID: selectedModelID)
        nextStep = switch job.status {
        case .queued: isQueueRunning ? .cancel : .start
        case .exporting: nil  // An in-progress file commit must finish or roll back.
        case .failed: nil  // the banner over the subtitles offers it
        case .cancelled:
            if !job.pendingOutputURLs.isEmpty { .save } else { canRetry ? .retry : nil }
        case .completed:
            if isEdited {
                .save
            } else {
                job.outputURLs.isEmpty ? nil : .showSubtitles
            }
        default: .cancel
        }
    }

    /// The toolbar shows the selected model and the mode switch over the
    /// subtitles shows the task, so neither is repeated here.
    private static func facts(of job: Job, selectedModelID: String?) -> [Fact] {
        var facts: [Fact] = []
        if let model = job.model, model.id != selectedModelID {
            facts.append(Fact(name: String(localized: "Model"), value: model.displayName))
        }
        if let language = job.translationLanguage {
            facts.append(Fact(name: String(localized: "Translated into"), value: language))
        }
        if !job.segments.isEmpty {
            facts.append(Fact(name: String(localized: "Subtitles"), value: job.segments.count.formatted()))
            // Only finished speech recognition says how sure it was.
            let doubtful = job.segments.count { $0.confidence?.isDoubtful == true }
            if job.status == .completed, doubtful > 0 {
                facts.append(Fact(name: String(localized: "Doubtful"), value: doubtful.formatted()))
            }
        }
        return facts
    }
}
