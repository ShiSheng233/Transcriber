import Foundation
import JobQueue
import LLMTranslation
import SubtitleExport
import TranscriberCore

/// Everything the user can change in Settings, saved in UserDefaults.
struct AppSettings: Codable, Equatable {
    enum CohereLanguage: String, CaseIterable, Codable {
        case modelDefault
        case automatic = "auto"
        case arabic = "ar"
        case chinese = "zh"
        case dutch = "nl"
        case english = "en"
        case french = "fr"
        case german = "de"
        case greek = "el"
        case italian = "it"
        case japanese = "ja"
        case korean = "ko"
        case polish = "pl"
        case portuguese = "pt"
        case spanish = "es"
        case vietnamese = "vi"
    }

    var modelsDirectory: URL
    /// The `id` of a model.json in the models folder.
    var modelID: String
    var cohereLanguage: CohereLanguage
    var cohereVADEnabled: Bool
    var concurrentChunkCount: Int
    var transcribesFilesInParallel: Bool
    var retryCollapsedChunks: Bool
    var enhanceAudioForVAD: Bool
    static let concurrentChunkRange = 1...EngineSettings.maximumConcurrentChunks
    /// Optional removal of likely-wrong subtitles; all off by default.
    var filter: SubtitleFilterSettings
    var formats: [SubtitleFormat]
    /// `nil`: next to each source file, like the original.
    var outputDirectory: URL?
    var llm: LLMSettings

    static let defaults = AppSettings(
        modelsDirectory: URL.applicationSupportDirectory.appendingPathComponent("Transcriber/Models", isDirectory: true),
        modelID: "whisper-ja-1.5b",
        cohereLanguage: .modelDefault,
        cohereVADEnabled: false,
        concurrentChunkCount: EngineSettings.maximumConcurrentChunks,
        transcribesFilesInParallel: false,
        retryCollapsedChunks: false,
        enhanceAudioForVAD: false,
        filter: .none,
        formats: [.srt, .vtt, .lrc],
        outputDirectory: nil,
        llm: .defaults
    )

    /// Uses the key stored for the chosen LLM service.
    func queueConfiguration(apiKeys: any APIKeyStoring) -> JobQueue.Configuration {
        var languageModel = JobQueue.LLMConfiguration(settings: llm, apiKey: "")
        if llm.isEnabled && !llm.model.isEmpty {
            do {
                let key = try apiKeys.read(for: llm.baseURL)
                try APIKeyError.validate(key)
                languageModel.apiKey = key
            } catch {
                languageModel = JobQueue.LLMConfiguration(settings: llm, apiKey: "", keyReadError: error.localizedDescription)
            }
        }
        return JobQueue.Configuration(
            engine: EngineSettings(
                modelsDirectory: modelsDirectory,
                concurrentChunkCount: concurrentChunkCount,
                concurrentFileCount: transcribesFilesInParallel && concurrentChunkCount > 1 ? EngineSettings.maximumConcurrentFiles : 1,
                retryCollapsedChunks: retryCollapsedChunks
            ),
            filter: filter,
            enhanceAudioForVAD: enhanceAudioForVAD,
            output: OutputSettings(formats: formats, directory: outputDirectory),
            llm: languageModel
        )
    }
}

extension AppSettings {
    /// Recover fields independently so one obsolete value cannot reset the
    /// models folder, output location or language model credentials.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings.defaults
        func directory(_ key: CodingKeys) -> URL? {
            guard let url = try? container.decode(URL.self, forKey: key), url.isFileURL else { return nil }
            return url
        }
        modelsDirectory = directory(.modelsDirectory) ?? defaults.modelsDirectory
        modelID = (try? container.decode(String.self, forKey: .modelID)) ?? defaults.modelID
        cohereLanguage = (try? container.decode(CohereLanguage.self, forKey: .cohereLanguage)) ?? defaults.cohereLanguage
        cohereVADEnabled = (try? container.decode(Bool.self, forKey: .cohereVADEnabled)) ?? defaults.cohereVADEnabled
        let count = (try? container.decode(Int.self, forKey: .concurrentChunkCount)) ?? defaults.concurrentChunkCount
        concurrentChunkCount = min(max(count, Self.concurrentChunkRange.lowerBound), Self.concurrentChunkRange.upperBound)
        transcribesFilesInParallel = (try? container.decode(Bool.self, forKey: .transcribesFilesInParallel)) ?? defaults.transcribesFilesInParallel
        retryCollapsedChunks = (try? container.decode(Bool.self, forKey: .retryCollapsedChunks)) ?? defaults.retryCollapsedChunks
        enhanceAudioForVAD = (try? container.decode(Bool.self, forKey: .enhanceAudioForVAD)) ?? defaults.enhanceAudioForVAD
        filter = (try? container.decode(SubtitleFilterSettings.self, forKey: .filter)) ?? defaults.filter
        if let saved = try? container.decode([String].self, forKey: .formats) {
            formats = SubtitleFormat.allCases.filter { saved.contains($0.rawValue) }
            if formats.isEmpty { formats = [.srt] }
        } else {
            formats = defaults.formats
        }
        outputDirectory = directory(.outputDirectory)
        llm = (try? container.decode(LLMSettings.self, forKey: .llm)) ?? defaults.llm
        if !LLMProvider.isValidBaseURL(llm.baseURL) {
            // Never send a restored job to a different service automatically.
            llm.isEnabled = false
            llm.baseURL = defaults.llm.baseURL
        }
        llm.model = llm.model.trimmingCharacters(in: .whitespacesAndNewlines)
        llm.targetLanguage = llm.targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        if llm.targetLanguage.isEmpty { llm.targetLanguage = defaults.llm.targetLanguage }
    }
}
