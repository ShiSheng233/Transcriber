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
    private var scannedDirectory: URL

    init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
        let directory = settingsStore.settings.modelsDirectory
        scannedDirectory = directory
        catalog = ModelCatalog.scan(directory)
        applyCohereLanguage()
    }

    func setCohereLanguage(_ language: AppSettings.CohereLanguage) {
        settingsStore.update { $0.cohereLanguage = language }
        applyCohereLanguage()
    }

    private func applyCohereLanguage() {
        let language = settingsStore.settings.cohereLanguage
        var configured = catalog.models
        if language != .modelDefault {
            for index in configured.indices where configured[index].cohereTranscribe2 != nil {
                configured[index].setCohereLanguageCode(language.rawValue)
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
        scannedDirectory = settingsStore.settings.modelsDirectory
        catalog = ModelCatalog.scan(scannedDirectory)
        applyCohereLanguage()
    }

    func reloadIfFolderChanged() {
        if settingsStore.settings.modelsDirectory != scannedDirectory {
            reload()
        }
    }
}
