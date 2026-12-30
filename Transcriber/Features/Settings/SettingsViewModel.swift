import Foundation
import JobQueue
import LLMTranslation
import Observation
import SubtitleExport
import TranscriberCore

/// Edits the app settings and reports whether the chosen models are present.
@Observable
final class SettingsViewModel {
    enum ModelListState: Equatable {
        case notLoaded
        case loading
        case loaded
        case failed(message: String)
    }

    private let store: SettingsStore
    private let apiKeyStore: any APIKeyStoring
    private let library: ModelLibrary
    private let downloader: any ModelDownloading
    private let modelManifest: (String) -> URL?
    typealias ModelLoader = @MainActor (URL, String) async throws -> [LLMModel]
    private let fetchModels: ModelLoader
    @ObservationIgnored private(set) var pendingModelReload: Task<Void, Never>?
    @ObservationIgnored private var keyReadFailed = false
    @ObservationIgnored private(set) var modelDownloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadToken: UUID?
    private var downloadStates: [String: DownloadState] = [:]
    private(set) var activeModelDownloadID: String?

    private(set) var apiKey = ""
    private(set) var apiKeyProblem: String?
    private(set) var availableModels: [LLMModel] = []
    private(set) var modelListState = ModelListState.notLoaded

    init(
        store: SettingsStore, apiKeyStore: any APIKeyStoring, library: ModelLibrary,
        downloader: any ModelDownloading = URLSessionModelDownloader(),
        modelManifest: @escaping (String) -> URL? = { Bundle.main.url(forResource: $0, withExtension: "json") },
        fetchModels: @escaping ModelLoader = { url, key in
            try await ChatCompletionsClient(baseURL: url, apiKey: key).models()
        }
    ) {
        self.store = store
        self.apiKeyStore = apiKeyStore
        self.library = library
        self.downloader = downloader
        self.modelManifest = modelManifest
        self.fetchModels = fetchModels
        readAPIKey()
    }

    isolated deinit {
        pendingModelReload?.cancel()
        modelDownloadTask?.cancel()
    }

    var settings: AppSettings {
        store.settings
    }

    struct ModelStatus: Equatable {
        let title: String
        let detail: String
        let isReady: Bool
        var diskSizeBytes: Int64?
    }

    enum DownloadState: Equatable {
        case available
        case downloading(ModelDownloadProgress)
        case installed(diskSizeBytes: Int64?)
        case failed(message: String)
    }

    var downloadableModels: [DownloadableModel] { DownloadableModel.catalog }

    func downloadState(for model: DownloadableModel) -> DownloadState {
        if let state = downloadStates[model.id] { return state }
        guard let installed = library.models.first(where: { $0.id == model.id }) else { return .available }
        let ready = switch installed.decoding {
        case .cohereTranscribe2(let decoding): decoding.firstMissingFile == nil
        case .qwen3ASR(let decoding): decoding.firstMissingFile == nil
        case .whisper: false
        }
        let needsVAD = installed.cohereTranscribe2?.usesVAD != false
        guard ready, !needsVAD || Self.isFile(vadFile(for: installed)) else { return .available }
        return .installed(diskSizeBytes: Self.diskSize(of: installed.directory))
    }

    /// Each installed model and whether the chosen engine can run it, then the
    /// VAD models they use, then any model.json that could not be read.
    var modelStatuses: [ModelStatus] {
        let models = library.models
        var statuses = models.map { model in
            let diskSize = Self.diskSize(of: model.directory)
            func status(missingFile: URL?) -> ModelStatus {
                let detail = missingFile.map { String(localized: "Missing model file: \($0.lastPathComponent)") } ?? model.summary
                return ModelStatus(title: model.displayName, detail: detail, isReady: missingFile == nil, diskSizeBytes: diskSize)
            }
            switch model.decoding {
            case .qwen3ASR(let decoding): return status(missingFile: decoding.firstMissingFile)
            case .cohereTranscribe2(let decoding): return status(missingFile: decoding.firstMissingFile)
            case .whisper: break
            }
            guard let weights = settings.backend.weights(of: model) else {
                let detail = String(localized: "No \(settings.backend.displayName) weights in \(model.directory.lastPathComponent)/")
                return ModelStatus(title: model.displayName, detail: detail, isReady: false, diskSizeBytes: diskSize)
            }
            if settings.backend == .mlx {
                for name in ["config.json", "model.safetensors"] {
                    let file = weights.appendingPathComponent(name)
                    if !Self.isFile(file) { return status(missingFile: file) }
                }
            } else if !Self.isFile(weights) {
                return status(missingFile: weights)
            }
            return status(missingFile: Self.isFile(model.files.tokenizer) ? nil : model.files.tokenizer)
        }
        let vadModels = models.lazy.filter { $0.cohereTranscribe2?.usesVAD != false }.map(\.vadModelName)
        for vadModel in Set(vadModels).sorted() {
            let path = "vad/\(vadModel).onnx"
            statuses.append(ModelStatus(
                title: String(localized: "Voice activity detection"),
                detail: path,
                isReady: Self.isFile(settings.modelsDirectory.appending(path: path))
            ))
        }
        for problem in library.catalog.problems {
            let isRoot = problem.configurationURL == settings.modelsDirectory
            let folder = isRoot ? settings.modelsDirectory : problem.configurationURL.deletingLastPathComponent()
            statuses.append(ModelStatus(title: folder.lastPathComponent, detail: problem.message, isReady: false))
        }
        return statuses
    }

    private func vadFile(for model: RecognitionModel) -> URL {
        settings.modelsDirectory.appending(path: "vad/\(model.vadModelName).onnx")
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private static func diskSize(of folder: URL) -> Int64? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        var failed = false
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, errorHandler: { _, _ in
            failed = true
            return false
        }) else { return nil }
        var size: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            if values.isRegularFile == true {
                size += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            }
        }
        return failed ? nil : size
    }

    var hasNoModels: Bool {
        // The empty-folder hint is misleading when a manifest or the folder
        // itself failed to load. Those have their own error rows.
        library.models.isEmpty && library.catalog.problems.isEmpty
    }

    // MARK: Intents

    func setModelsDirectory(_ url: URL) {
        guard activeModelDownloadID == nil else { return }
        downloadStates = [:]
        store.update { $0.modelsDirectory = url }
        library.reload()
    }

    /// Picks up models added to or removed from the folder.
    func reloadModels() {
        library.reload()
    }

    func downloadModel(id: String) {
        guard activeModelDownloadID == nil, let model = downloadableModels.first(where: { $0.id == id }) else { return }
        if case .installed = downloadState(for: model) { return }
        guard let manifest = modelManifest(id) else {
            downloadStates[id] = .failed(message: String(localized: "The bundled model configuration is missing."))
            return
        }
        let directory = settings.modelsDirectory
        let token = UUID()
        downloadToken = token
        activeModelDownloadID = id
        downloadStates[id] = .downloading(.init(downloadedBytes: 0, totalBytes: model.downloadBytes))
        modelDownloadTask = Task { [weak self, downloader] in
            do {
                try await downloader.install(model, manifest: manifest, in: directory) { [weak self] update in
                    Task { @MainActor in
                        self?.reportProgress(update, id: id, token: token)
                    }
                }
                self?.finishDownload(id: id)
            } catch {
                self?.finishDownload(id: id, error: Task.isCancelled ? nil : error)
            }
        }
    }

    func cancelModelDownload(id: String) {
        if activeModelDownloadID == id { modelDownloadTask?.cancel() }
    }

    private func reportProgress(_ update: ModelDownloadProgress, id: String, token: UUID) {
        guard downloadToken == token, !((modelDownloadTask?.isCancelled) ?? true),
              case .downloading(let previous) = downloadStates[id], update.downloadedBytes > previous.downloadedBytes
        else { return }
        let displayStep = max(1, update.totalBytes / 100)
        if update.downloadedBytes / displayStep > previous.downloadedBytes / displayStep {
            downloadStates[id] = .downloading(update)
        }
    }

    private func finishDownload(id: String, error: (any Error)? = nil) {
        downloadToken = nil
        modelDownloadTask = nil
        activeModelDownloadID = nil
        library.reload()
        downloadStates[id] = error.map { .failed(message: Self.downloadErrorMessage($0)) }
    }

    private static func downloadErrorMessage(_ error: any Error) -> String {
        switch error {
        case URLSessionModelDownloader.InstallError.httpStatus(let status):
            String(localized: "The download server returned HTTP \(status).")
        case URLSessionModelDownloader.InstallError.invalidResponse:
            String(localized: "The download server returned an invalid response.")
        case URLSessionModelDownloader.InstallError.invalidFile(let name):
            String(localized: "The downloaded file failed verification: \(name).")
        default:
            error.localizedDescription
        }
    }

    static let cohereLanguages = AppSettings.CohereLanguage.allCases.map { language in
        let title = switch language {
        case .modelDefault: String(localized: "Model Default")
        case .automatic: String(localized: "Automatic")
        default: Locale.current.localizedString(forLanguageCode: language.rawValue) ?? language.rawValue
        }
        return (choice: language, title: title)
    }

    func setCohereLanguage(_ language: AppSettings.CohereLanguage) {
        library.setCohereLanguage(language)
    }

    func setCohereVADEnabled(_ enabled: Bool) {
        library.setCohereVADEnabled(enabled)
    }

    func setEngine(_ backend: EngineSettings.Backend) {
        store.update { $0.backend = backend }
    }

    func setConcurrentChunkCount(_ count: Int) {
        let range = AppSettings.concurrentChunkRange
        store.update { $0.concurrentChunkCount = min(max(count, range.lowerBound), range.upperBound) }
    }

    func setTranscribesFilesInParallel(_ enabled: Bool) {
        store.update { $0.transcribesFilesInParallel = enabled }
    }

    func setEnhanceAudioForVAD(_ isEnabled: Bool) {
        store.update { $0.enhanceAudioForVAD = isEnabled }
    }

    func setFilter(_ option: WritableKeyPath<SubtitleFilterSettings, Bool>, isEnabled: Bool) {
        store.update { $0.filter[keyPath: option] = isEnabled }
    }

    func setFormat(_ format: SubtitleFormat, isEnabled: Bool) {
        store.update { settings in
            var enabled = Set(settings.formats)
            if isEnabled {
                enabled.insert(format)
            } else if enabled.count > 1 {
                enabled.remove(format)
            }
            settings.formats = SubtitleFormat.allCases.filter(enabled.contains)  // keep a stable order
        }
    }

    func setOutputDirectory(_ url: URL?) {
        store.update { $0.outputDirectory = url }
    }

    // MARK: LLM intents

    func setLLMEnabled(_ isEnabled: Bool) {
        store.update { $0.llm.isEnabled = isEnabled }
    }

    func setAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try APIKeyError.validate(trimmed)
            if trimmed == apiKey {
                // A failed read leaves the field blank. Ending editing must
                // neither delete the unknown key nor hide the failure.
                if !keyReadFailed { apiKeyProblem = nil }
                return
            }
            try apiKeyStore.save(trimmed, for: settings.llm.baseURL)
        } catch {
            apiKeyProblem = error.localizedDescription
            return
        }
        apiKey = trimmed
        apiKeyProblem = nil
        keyReadFailed = false
        // Save on each keystroke, but wait for typing to stop before fetching.
        reloadLLMModels(afterTyping: true)
    }

    private func readAPIKey() {
        apiKey = ""
        do {
            apiKey = try apiKeyStore.read(for: settings.llm.baseURL)
            try APIKeyError.validate(apiKey)
            keyReadFailed = false
            apiKeyProblem = nil
        } catch {
            keyReadFailed = true
            apiKeyProblem = error.localizedDescription
            modelListState = .failed(message: error.localizedDescription)
        }
    }

    func setModel(_ modelID: String) {
        store.update { $0.llm.model = modelID.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    var llmProvider: LLMProvider {
        settings.llm.provider
    }

    /// Picks a preset service; `.custom` keeps the current URL for editing.
    func setLLMProvider(_ provider: LLMProvider) {
        if let url = provider.baseURL {
            setLLMBaseURL(url)
        }
    }

    /// Returns false for text that is not an http(s) URL.
    @discardableResult
    func setLLMBaseURL(text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = trimmed.hasSuffix("/") && !trimmed.contains("?") ? String(trimmed.dropLast()) : trimmed
        guard let url = URL(string: address), LLMProvider.isValidBaseURL(url) else {
            return false
        }
        setLLMBaseURL(url)
        return true
    }

    private func setLLMBaseURL(_ url: URL) {
        guard url != settings.llm.baseURL else {
            return
        }
        store.update { $0.llm.baseURL = url }
        readAPIKey()
        reloadLLMModels(afterTyping: false)
    }

    func setTargetLanguage(_ language: String) {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        store.update { $0.llm.targetLanguage = trimmed.isEmpty ? LLMSettings.defaults.targetLanguage : trimmed }
    }

    func setKeepsOriginalLine(_ keepsOriginalLine: Bool) {
        store.update { $0.llm.keepsOriginalLine = keepsOriginalLine }
    }

    func setProofreadsTranscript(_ proofreads: Bool) {
        store.update { $0.llm.proofreadsTranscript = proofreads }
    }

    func setRemovesHallucinations(_ removes: Bool) {
        store.update { $0.llm.removesHallucinations = removes }
    }

    func setGlossary(_ glossary: String) {
        store.update { $0.llm.glossary = glossary }
    }

    func loadModels() {
        if keyReadFailed { readAPIKey() }
        reloadLLMModels(afterTyping: false)
    }

    private func reloadLLMModels(afterTyping: Bool) {
        // Refresh can overlap another request with identical credentials, or
        // the user may switch A → B → A. Only the newest request may publish.
        pendingModelReload?.cancel()
        availableModels = []
        if keyReadFailed, let apiKeyProblem {
            modelListState = .failed(message: apiKeyProblem)
            return
        }
        let baseURL = settings.llm.baseURL
        let key = apiKey
        modelListState = .loading
        pendingModelReload = Task { [weak self, fetchModels] in
            do {
                if afterTyping { try await Task.sleep(for: .milliseconds(800)) }
                guard !Task.isCancelled, self != nil else { return }
                let models = try await fetchModels(baseURL, key)
                guard !Task.isCancelled, let self else { return }
                self.availableModels = models
                self.modelListState = .loaded
            } catch {
                guard !Task.isCancelled else { return }
                self?.modelListState = .failed(message: error.localizedDescription)
            }
        }
    }
}
