import Foundation
import Observation
import TranscriberCore

/// The models installed in the chosen models folder, read from their
/// model.json files. Rescanned when the folder changes or on request.
@Observable
final class ModelLibrary {
    private let settingsStore: SettingsStore
    private(set) var catalog: ModelCatalog
    /// New files and explicit model changes use these settings. Jobs keep their own copy.
    private(set) var models: [RecognitionModel] = []

    init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
        let directory = settingsStore.settings.modelsDirectory
        catalog = ModelCatalog.scan(directory, missingDirectoryIsEmpty: true)
        applyCohereSettings()
    }

    func setCohereLanguage(_ language: AppSettings.CohereLanguage) {
        settingsStore.update { $0.cohereLanguage = language }
        applyCohereSettings()
    }

    func setCohereVADEnabled(_ enabled: Bool) {
        settingsStore.update { $0.cohereVADEnabled = enabled }
        applyCohereSettings()
    }

    private func applyCohereSettings() {
        let settings = settingsStore.settings
        var configured = catalog.models
        for index in configured.indices {
            guard let cohere = configured[index].cohereTranscribe2 else { continue }
            if settings.cohereLanguage != .modelDefault {
                configured[index].setCohereLanguageCode(settings.cohereLanguage.rawValue)
            }
            if cohere.usesVAD != settings.cohereVADEnabled {
                configured[index].setCohereVADEnabled(settings.cohereVADEnabled)
            }
        }
        models = configured
    }

    /// The model new files use: the chosen one, else the first installed one.
    var selectedModel: RecognitionModel? {
        let modelID = settingsStore.settings.modelID
        return models.first { $0.id == modelID } ?? models.first
    }

    func reload() {
        catalog = ModelCatalog.scan(settingsStore.settings.modelsDirectory, missingDirectoryIsEmpty: true)
        applyCohereSettings()
    }

    func reloadIfFolderChanged() {
        // A mounted folder can disappear, or models can be installed or
        // removed in place. Recheck the small manifests once per media intake.
        reload()
    }
}
