import Foundation
import JobQueue
import LLMTranslation
import SubtitleExport
import Testing
import TranscriberCore

/// Settings and the configuration they pass to the queue. Uses a private
/// defaults suite for each test and keeps API keys in memory.
final class SettingsViewModelEngineTests {
    private let suiteName = "TranscriberTests.Engine.\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
    }

    isolated deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test(arguments: [0, 1, 2, 3, 4, 8, 32])
    func chunkCountSurvivesRelaunchWithinTheDecoderLimit(count: Int) {
        let store = SettingsStore(userDefaults: defaults)
        let keys = KeysInMemory()
        let viewModel = settingsViewModel(store: store, keys: keys)
        viewModel.setConcurrentChunkCount(count)
        let expected = min(max(count, 1), EngineSettings.maximumConcurrentChunks)
        #expect(viewModel.settings.concurrentChunkCount == expected)
        let restored = SettingsStore(userDefaults: defaults)
        #expect(restored.settings.queueConfiguration(apiKeys: keys).engine.concurrentChunkCount == expected)
    }

    @Test func parallelFilesAreOptInAndShareTheExistingChunkLimit() throws {
        let store = SettingsStore(userDefaults: defaults)
        let keys = KeysInMemory()
        let model = SettingsViewModel(store: store, apiKeyStore: keys, library: ModelLibrary(settingsStore: store))
        func restoredEngine() -> EngineSettings {
            SettingsStore(userDefaults: defaults).settings.queueConfiguration(apiKeys: keys).engine
        }
        #expect(try !JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).transcribesFilesInParallel)
        #expect(restoredEngine().concurrentFileCount == 1)
        model.setTranscribesFilesInParallel(true)
        #expect(restoredEngine().concurrentFileCount == 2)
        #expect(restoredEngine().concurrentChunkCount == 4)
        model.setConcurrentChunkCount(1)
        #expect(restoredEngine().concurrentFileCount == 1)
        model.setConcurrentChunkCount(2)
        #expect(restoredEngine().concurrentFileCount == 2)
        model.setTranscribesFilesInParallel(false)
        #expect(restoredEngine().concurrentFileCount == 1)
    }

    @Test func retryingCollapsedChunksIsOptInAndSurvivesRelaunch() {
        let store = SettingsStore(userDefaults: defaults)
        let keys = KeysInMemory()
        let viewModel = settingsViewModel(store: store, keys: keys)
        func restoredEngine() -> EngineSettings {
            SettingsStore(userDefaults: defaults).settings.queueConfiguration(apiKeys: keys).engine
        }
        #expect(!viewModel.settings.retryCollapsedChunks)
        #expect(!restoredEngine().retryCollapsedChunks)
        viewModel.setRetryCollapsedChunks(true)
        #expect(restoredEngine().retryCollapsedChunks)
        viewModel.setRetryCollapsedChunks(false)
        #expect(!restoredEngine().retryCollapsedChunks)
    }

    @Test(arguments: [
        #"{"modelID":"custom","concurrentChunkCount":2}"#,
        #"{"modelID":"custom","concurrentChunkCount":2,"retryCollapsedChunks":"invalid"}"#,
    ])
    func legacyOrInvalidRetrySettingsPreserveOtherChoices(saved: String) throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(saved.utf8))
        #expect(!settings.retryCollapsedChunks)
        #expect(settings.modelID == "custom")
        #expect(settings.concurrentChunkCount == 2)
    }

    @Test func audioEnhancementDefaultsOffAndSurvivesEncoding() throws {
        let decoder = JSONDecoder()
        for json in ["{}", #"{"enhanceAudioForVAD":"invalid"}"#] {
            #expect(try !decoder.decode(AppSettings.self, from: Data(json.utf8)).enhanceAudioForVAD)
        }
        var settings = AppSettings.defaults
        settings.enhanceAudioForVAD = true
        #expect(try decoder.decode(AppSettings.self, from: JSONEncoder().encode(settings)) == settings)
    }

    @Test func audioEnhancementChoiceSurvivesRelaunchAndReachesTheQueue() {
        let store = SettingsStore(userDefaults: defaults)
        let keys = KeysInMemory()
        let viewModel = SettingsViewModel(store: store, apiKeyStore: keys, library: ModelLibrary(settingsStore: store))
        #expect(!viewModel.settings.enhanceAudioForVAD)
        viewModel.setEnhanceAudioForVAD(true)
        #expect(SettingsStore(userDefaults: defaults).settings.queueConfiguration(apiKeys: keys).enhanceAudioForVAD)
        viewModel.setEnhanceAudioForVAD(false)
        #expect(!SettingsStore(userDefaults: defaults).settings.queueConfiguration(apiKeys: keys).enhanceAudioForVAD)
    }

    @Test func whisperRequiresMLXFilesTokenizerAndTheONNXVoiceDetector() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = folder.appendingPathComponent("test", isDirectory: true)
        let vad = folder.appendingPathComponent("vad", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vad, withIntermediateDirectories: true)
        let configuration = #"{"id":"test","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate","vad":{"model":"speech"}}"#
        try Data(configuration.utf8).write(to: model.appendingPathComponent(ModelCatalog.configurationFileName))
        try Data().write(to: model.appendingPathComponent("tokenizer.json"))
        let store = SettingsStore(userDefaults: defaults)
        store.update { $0.modelsDirectory = folder }
        let viewModel = SettingsViewModel(store: store, apiKeyStore: KeysInMemory(), library: ModelLibrary(settingsStore: store))
        #expect(viewModel.modelStatuses.map(\.isReady) == [false, false])
        try Data().write(to: vad.appendingPathComponent("speech.onnx"))
        #expect(viewModel.modelStatuses.map(\.isReady) == [false, true])
        let mlx = model.appendingPathComponent("mlx", isDirectory: true)
        try FileManager.default.createDirectory(at: mlx, withIntermediateDirectories: true)
        let config = mlx.appendingPathComponent("config.json")
        let weights = mlx.appendingPathComponent("model.safetensors")
        try Data().write(to: config)
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: false)
        #expect(viewModel.modelStatuses.first?.isReady == false)
        #expect(viewModel.modelStatuses.first?.detail.contains("model.safetensors") == true)
        try FileManager.default.removeItem(at: weights)
        try Data().write(to: weights)
        #expect(viewModel.modelStatuses.map(\.isReady) == [true, true])
        try FileManager.default.removeItem(at: config)
        #expect(viewModel.modelStatuses.first?.detail.contains("config.json") == true)
        try Data().write(to: config)
        try FileManager.default.removeItem(at: model.appendingPathComponent("tokenizer.json"))
        #expect(viewModel.modelStatuses.first?.isReady == false)
        #expect(viewModel.modelStatuses.first?.detail.contains("tokenizer.json") == true)
    }

    @Test func cohereSettingsApplyToNewJobsAndModelChangesAndSurviveReload() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let configurations = [
            "auto": #"{"id":"auto","name":"Automatic","language":"auto","llm_mode":"translate","files":{"cohere_transcribe_2":"mlx"}}"#,
            "fixed": #"{"id":"fixed","name":"French","language":"fr","llm_mode":"translate","files":{"cohere_transcribe_2":"mlx"}}"#,
            "whisper": #"{"id":"whisper","name":"Whisper","language":"ja","llm_mode":"translate","task":"transcribe","vad":{"model":"speech"}}"#,
        ]
        for (name, configuration) in configurations {
            let directory = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(configuration.utf8).write(to: directory.appendingPathComponent(ModelCatalog.configurationFileName))
        }
        let store = SettingsStore(userDefaults: defaults)
        store.update {
            $0.modelsDirectory = folder
            $0.modelID = "auto"
        }
        let library = ModelLibrary(settingsStore: store)
        let viewModel = SettingsViewModel(store: store, apiKeyStore: KeysInMemory(), library: library)
        let original = try #require(library.selectedModel)
        let queued = Job(sourceURL: folder.appendingPathComponent("audio.wav"), model: original)
        let whisper = try #require(library.models.first { $0.id == "whisper" })
        #expect(original.cohereTranscribe2?.usesVAD == false)
        let detectors = viewModel.modelStatuses.map(\.detail).filter { $0.hasPrefix("vad/") }
        #expect(detectors == ["vad/speech.onnx"])

        viewModel.setCohereLanguage(.korean)
        viewModel.setCohereVADEnabled(true)
        #expect(library.selectedModel?.cohereTranscribe2?.usesVAD == true)
        #expect(library.models.first { $0.id == "fixed" }?.cohereTranscribe2?.usesVAD == true)
        #expect(queued.model?.cohereTranscribe2?.usesVAD == false)
        #expect(viewModel.modelStatuses.map(\.detail).contains("vad/whisper-vad-asmr.onnx"))
        #expect(library.selectedModel?.cohereTranscribe2?.languageCode == "ko")
        #expect(library.models.first { $0.id == "fixed" }?.cohereTranscribe2?.languageCode == "ko")
        #expect(library.models.contains(whisper))
        #expect(queued.model?.cohereTranscribe2?.languageCode == "auto")
        let restored = ModelLibrary(settingsStore: SettingsStore(userDefaults: defaults))
        #expect(restored.selectedModel?.cohereTranscribe2?.languageCode == "ko")
        #expect(restored.selectedModel?.cohereTranscribe2?.usesVAD == true)

        store.update { $0.modelID = "fixed" }
        viewModel.setCohereLanguage(.automatic)
        viewModel.reloadModels()
        #expect(library.selectedModel?.cohereTranscribe2?.languageCode == "auto")
        #expect(library.selectedModel?.cohereTranscribe2?.usesVAD == true)
        viewModel.setCohereLanguage(.modelDefault)
        #expect(library.selectedModel?.cohereTranscribe2?.languageCode == "fr")
        let grouped = Job(sourceURL: folder.appendingPathComponent("grouped.wav"), model: try #require(library.selectedModel))
        viewModel.setCohereVADEnabled(false)
        #expect(grouped.model?.cohereTranscribe2?.usesVAD == true)
        #expect(library.selectedModel?.cohereTranscribe2?.usesVAD == false)
        #expect(!viewModel.modelStatuses.map(\.detail).contains("vad/whisper-vad-asmr.onnx"))
    }

    @Test func mediaIntakePicksUpInstallationAndRemovalAtTheSamePath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(userDefaults: defaults)
        store.update {
            $0.modelsDirectory = folder
            $0.modelID = "preferred"
        }
        let library = ModelLibrary(settingsStore: store)
        let viewModel = SettingsViewModel(store: store, apiKeyStore: KeysInMemory(), library: library)
        #expect(library.selectedModel == nil)
        #expect(viewModel.modelStatuses.isEmpty)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        library.reloadIfFolderChanged()
        #expect(viewModel.hasNoModels)

        for id in ["fallback", "preferred"] {
            let directory = folder.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let json = #"{"id":"\#(id)","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate"}"#
            try Data(json.utf8).write(to: directory.appendingPathComponent(ModelCatalog.configurationFileName))
            library.reloadIfFolderChanged()
            #expect(library.selectedModel?.id == id)
        }
        try FileManager.default.removeItem(at: folder.appendingPathComponent("preferred"))
        library.reloadIfFolderChanged()
        #expect(library.selectedModel?.id == "fallback")
        #expect(store.settings.modelID == "preferred")
        try FileManager.default.removeItem(at: folder)
        library.reloadIfFolderChanged()
        #expect(library.selectedModel == nil)
        #expect(library.models.isEmpty)
    }

    @Test func unknownSettingsDoNotDiscardTheOutputLocationOrUsableFormats() {
        let saved = #"{"modelID":"mine","backend":"obsolete","cohereLanguage":"unknown","formats":["ass","removed","ass"],"outputDirectory":"file:///tmp/subtitles/","concurrentChunkCount":0,"llm":{"glossary":"a=b"}}"#
        defaults.set(Data(saved.utf8), forKey: "AppSettings")
        let settings = SettingsStore(userDefaults: defaults).settings
        #expect(settings.modelID == "mine")
        #expect(settings.outputDirectory == URL(string: "file:///tmp/subtitles/"))
        #expect(settings.formats == [.ass])
        #expect(settings.concurrentChunkCount == 1)
        #expect(settings.llm.glossary == "a=b")
    }

    @Test func aSavedJobMustHaveAtLeastOneOutput() {
        defaults.set(Data(#"{"formats":[]}"#.utf8), forKey: "AppSettings")
        let store = SettingsStore(userDefaults: defaults)
        #expect(store.settings.formats == [.srt])
        let viewModel = settingsViewModel(store: store, keys: KeysInMemory())
        viewModel.setFormat(.vtt, isEnabled: true)
        viewModel.setFormat(.srt, isEnabled: false)
        viewModel.setFormat(.vtt, isEnabled: false)
        let restored = SettingsStore(userDefaults: defaults)
        #expect(restored.settings.queueConfiguration(apiKeys: KeysInMemory()).output.formats == [.vtt])
    }

    @Test func invalidServiceCannotReceiveTheKeyOrReuseRestoredLLMSettings() {
        let saved = #"{"llm":{"baseURL":"file:///tmp","model":"old","isEnabled":true,"glossary":"a=b"}}"#
        defaults.set(Data(saved.utf8), forKey: "AppSettings")
        let store = SettingsStore(userDefaults: defaults)
        let viewModel = settingsViewModel(store: store, keys: KeysInMemory())
        #expect(!store.settings.llm.isEnabled)
        #expect(store.settings.llm.glossary == "a=b")
        for url in ["https:///v1", "https://user@localhost/v1", "https://localhost:99999/v1", "https://localhost/v1#fragment"] {
            #expect(!viewModel.setLLMBaseURL(text: url))
        }
        #expect(store.settings.llm.baseURL == LLMSettings.defaults.baseURL)
    }

    @Test func openRouterKeyIsRestrictedToItsHTTPSOrigin() throws {
        let legacy = try APIKeyAccount.name(for: LLMSettings.defaults.baseURL)
        #expect(legacy == "openrouter")
        for address in ["https://notopenrouter.ai", "https://openrouter", "https://sub.openrouter.ai", "https://openrouter.ai:8443", "http://openrouter.ai"] {
            let url = try #require(URL(string: address))
            #expect(try APIKeyAccount.name(for: url) != legacy)
        }
    }

    @Test func failedKeyUpdatesLeaveThePreviousCredentialUsable() throws {
        let store = SettingsStore(userDefaults: defaults)
        let keys = KeysInMemory()
        let url = store.settings.llm.baseURL
        try keys.save("previous", for: url)
        let viewModel = settingsViewModel(store: store, keys: keys)
        keys.writeError = .saveFailed(-1)
        viewModel.setAPIKey("replacement")
        #expect(viewModel.apiKeyProblem != nil)
        #expect(viewModel.apiKey == "previous")
        keys.writeError = .deleteFailed(-1)
        viewModel.setAPIKey("")
        #expect(viewModel.apiKeyProblem != nil)
        #expect(viewModel.apiKey == "previous")
        keys.writeError = nil
        for invalid in ["https://localhost", "line\nsecond"] {
            viewModel.setAPIKey(invalid)
            #expect(viewModel.apiKeyProblem != nil)
            #expect(try keys.read(for: url) == "previous")
        }
        viewModel.setAPIKey(" replacement ")
        #expect(viewModel.apiKeyProblem == nil)
        #expect(try keys.read(for: url) == "replacement")
        viewModel.setAPIKey("")
        #expect(try keys.read(for: url) == "")
    }

    @Test func unavailableKeychainDoesNotTurnIntoAnEmptyCredential() async throws {
        let store = SettingsStore(userDefaults: defaults)
        let keys = KeysInMemory()
        try keys.save("stored", for: store.settings.llm.baseURL)
        keys.readError = .readFailed(-1)
        _ = store.settings.queueConfiguration(apiKeys: keys)
        #expect(keys.readCount == 0)
        let viewModel = settingsViewModel(store: store, keys: keys)
        viewModel.setAPIKey("")
        #expect(viewModel.apiKeyProblem != nil)
        viewModel.setModel("test")
        viewModel.setLLMEnabled(true)
        #expect(store.settings.queueConfiguration(apiKeys: keys).llm?.keyReadError != nil)
        viewModel.loadModels()
        guard case .failed = viewModel.modelListState else {
            Issue.record("Failed read should block the model request")
            return
        }
        keys.readError = nil
        viewModel.loadModels()
        await viewModel.pendingModelReload?.value
        #expect(viewModel.apiKey == "stored")
        #expect(viewModel.apiKeyProblem == nil)
        #expect(viewModel.modelListState == .loaded)
        #expect(store.settings.queueConfiguration(apiKeys: keys).llm?.apiKey == "stored")
    }

    @Test func changingProvidersCancelsThePreviousKeyDebounce() async throws {
        let store = SettingsStore(userDefaults: defaults)
        let keys = KeysInMemory()
        let other = try #require(LLMProvider.openAI.baseURL)
        try keys.save("second", for: other)
        var fetched: [String] = []
        let viewModel = settingsViewModel(store: store, keys: keys) { _, key in
            fetched.append(key)
            return []
        }
        viewModel.setAPIKey("first")
        let pending = try #require(viewModel.pendingModelReload)
        viewModel.setLLMProvider(.openAI)
        await pending.value
        await viewModel.pendingModelReload?.value
        #expect(fetched == ["second"])
        #expect(viewModel.apiKey == "second")
        viewModel.setLLMProvider(.openRouter)
        await viewModel.pendingModelReload?.value
        #expect(fetched == ["second", "first"])
        #expect(viewModel.apiKey == "first")
    }

    @Test func aLateRefreshCannotReplaceANewerResultForTheSameService() async throws {
        let store = SettingsStore(userDefaults: defaults)
        let started = AsyncStream<Void>.makeStream()
        var firstRequest: CheckedContinuation<Void, Never>?
        let viewModel = settingsViewModel(store: store, keys: KeysInMemory()) { _, _ in
            if firstRequest == nil {
                await withCheckedContinuation { continuation in
                    firstRequest = continuation
                    started.continuation.yield(())
                }
                throw URLError(.timedOut)
            }
            return []
        }
        viewModel.loadModels()
        let first = try #require(viewModel.pendingModelReload)
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        viewModel.loadModels()
        await viewModel.pendingModelReload?.value
        firstRequest?.resume()
        await first.value
        #expect(viewModel.modelListState == .loaded)
    }

    private func settingsViewModel(
        store: SettingsStore, keys: KeysInMemory,
        fetchModels: @escaping SettingsViewModel.ModelLoader = { _, _ in [] }
    ) -> SettingsViewModel {
        store.update { $0.modelsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
        return SettingsViewModel(store: store, apiKeyStore: keys, library: ModelLibrary(settingsStore: store), fetchModels: fetchModels)
    }

    @Test func olderSettingsPreserveTheConfiguredModelAndItsLanguage() throws {
        defaults.set(Data(#"{"modelID":"custom"}"#.utf8), forKey: "AppSettings")
        let store = SettingsStore(userDefaults: defaults)
        #expect(store.settings.modelID == "custom")
        #expect(store.settings.cohereLanguage == .modelDefault)
        #expect(!store.settings.cohereVADEnabled)
    }

    @Test(arguments: ["obsolete", "mlx"])
    func retiredEnginePreferencesAreIgnoredWithoutLosingOtherSettings(backend: String) throws {
        let saved = #"{"backend":"\#(backend)","usesNeuralEngineEncoder":true,"modelID":"custom","concurrentChunkCount":32,"transcribesFilesInParallel":true,"llm":{"glossary":"cat=猫"}}"#
        defaults.set(Data(saved.utf8), forKey: "AppSettings")
        let store = SettingsStore(userDefaults: defaults)
        #expect(store.settings.modelID == "custom")
        #expect(store.settings.concurrentChunkCount == EngineSettings.maximumConcurrentChunks)
        #expect(store.settings.transcribesFilesInParallel)
        #expect(store.settings.llm.glossary == "cat=猫")
        store.update { $0.concurrentChunkCount = 2 }
        let persisted = try #require(defaults.data(forKey: "AppSettings"))
        let fields = try #require(try JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        #expect(fields["backend"] == nil)
        #expect(fields["usesNeuralEngineEncoder"] == nil)
    }
}

private final class KeysInMemory: APIKeyStoring {
    private var keys: [URL: String] = [:]

    var readError: APIKeyError?
    var writeError: APIKeyError?
    private(set) var readCount = 0

    func read(for baseURL: URL) throws -> String {
        readCount += 1
        if let readError { throw readError }
        return keys[baseURL] ?? ""
    }

    func save(_ key: String, for baseURL: URL) throws {
        if let writeError { throw writeError }
        keys[baseURL] = key.isEmpty ? nil : key
    }
}
