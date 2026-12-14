import Foundation
import JobQueue
import Testing
import TranscriberCore

/// The Engine pop-up's three choices and what the queue gets from them, kept
/// in a defaults suite of the test's own (never the app's) with keys in memory.
final class SettingsViewModelEngineTests {
    private let suiteName = "TranscriberTests.Engine.\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
    }

    isolated deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test(arguments: EngineSettings.Backend.allCases)
    func chosenEngineSurvivesRelaunchAndReachesTheQueue(backend: EngineSettings.Backend) {
        let store = SettingsStore(userDefaults: defaults)
        store.update { $0.modelsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
        let viewModel = SettingsViewModel(store: store, apiKeyStore: KeysInMemory(), library: ModelLibrary(settingsStore: store))
        viewModel.setEngine(backend)
        let restored = SettingsStore(userDefaults: defaults)
        let engine = restored.settings.queueConfiguration(apiKeys: KeysInMemory()).engine
        #expect(engine.backend == backend)
    }

    @Test func whisperCPUUsesTheSameWeightsAsMetalAndRequiresTheONNXVoiceDetector() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = folder.appendingPathComponent("test", isDirectory: true)
        let vad = folder.appendingPathComponent("vad", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vad, withIntermediateDirectories: true)
        let configuration = #"{"id":"test","name":"Test","language":"ja","task":"transcribe","llm_mode":"translate","vad":{"model":"speech"}}"#
        try Data(configuration.utf8).write(to: model.appendingPathComponent(ModelCatalog.configurationFileName))
        try Data().write(to: model.appendingPathComponent("ggml.bin"))
        try Data().write(to: model.appendingPathComponent("tokenizer.json"))
        let store = SettingsStore(userDefaults: defaults)
        store.update { $0.modelsDirectory = folder }
        let viewModel = SettingsViewModel(store: store, apiKeyStore: KeysInMemory(), library: ModelLibrary(settingsStore: store))
        #expect(viewModel.modelStatuses.map(\.isReady) == [true, false])
        try Data().write(to: vad.appendingPathComponent("speech.onnx"))
        viewModel.setEngine(.whisperCppCPU)
        #expect(viewModel.modelStatuses.map(\.isReady) == [true, true])
        viewModel.setEngine(.mlx)
        #expect(viewModel.modelStatuses.map(\.isReady) == [false, true])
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

    @Test func olderSettingsPreserveTheConfiguredModelAndItsLanguage() throws {
        defaults.set(Data(#"{"modelID":"custom"}"#.utf8), forKey: "AppSettings")
        let store = SettingsStore(userDefaults: defaults)
        #expect(store.settings.modelID == "custom")
        #expect(store.settings.cohereLanguage == .modelDefault)
        #expect(!store.settings.cohereVADEnabled)
    }

    @Test(arguments: [EngineSettings.Backend.whisperCpp, .mlx])
    func oldEncoderPreferenceIsIgnoredWithoutLosingOtherSettings(backend: EngineSettings.Backend) throws {
        let saved = #"{"backend":"\#(backend.rawValue)","usesNeuralEngineEncoder":true,"modelID":"custom"}"#
        defaults.set(Data(saved.utf8), forKey: "AppSettings")
        let store = SettingsStore(userDefaults: defaults)
        #expect(store.settings.backend == backend)
        #expect(store.settings.modelID == "custom")
        store.update { $0.concurrentChunkCount = 2 }
        let persisted = try #require(defaults.data(forKey: "AppSettings"))
        let fields = try #require(try JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        #expect(fields["usesNeuralEngineEncoder"] == nil)
    }
}

private final class KeysInMemory: APIKeyStoring {
    private var keys: [URL: String] = [:]

    func read(for baseURL: URL) -> String {
        keys[baseURL] ?? ""
    }

    func save(_ key: String, for baseURL: URL) {
        keys[baseURL] = key.isEmpty ? nil : key
    }
}
