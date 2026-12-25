import Foundation
import Testing
import TranscriberCore

final class SettingsViewModelDownloadTests {
    private let suite = "TranscriberTests.Download.\(UUID().uuidString)"
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let defaults: UserDefaults
    private let library: ModelLibrary
    private let downloader = FakeDownloader()
    private let viewModel: SettingsViewModel

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let store = SettingsStore(userDefaults: defaults)
        let directory = root
        store.update { $0.modelsDirectory = directory }
        library = ModelLibrary(settingsStore: store)
        viewModel = SettingsViewModel(
            store: store, apiKeyStore: Keys(), library: library, downloader: downloader, modelManifest: { _ in directory }
        )
    }

    isolated deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aMissingModelsDirectoryIsShownAsEmpty() {
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(viewModel.hasNoModels)
        #expect(viewModel.modelStatuses.isEmpty)
    }

    @Test func downloadReportsProgressThenReloadsTheInstalledModelAndItsSize() async throws {
        let model = try #require(viewModel.downloadableModels.first)
        #expect(viewModel.downloadState(for: model) == .available)
        viewModel.downloadModel(id: model.id)
        let task = try #require(viewModel.modelDownloadTask)
        try await waitUntil {
            if case .downloading(let progress) = viewModel.downloadState(for: model) {
                return progress.downloadedBytes == model.downloadBytes / 2 && progress.totalBytes == model.downloadBytes
            }
            return false
        }
        #expect(library.models.isEmpty)
        downloader.shouldFinish = true
        await task.value
        #expect(library.models.map(\.id) == [model.id])
        guard case .installed(let size) = viewModel.downloadState(for: model) else {
            Issue.record("Expected an installed model")
            return
        }
        #expect(size.map { $0 > 0 } == true)
        #expect(viewModel.modelStatuses.first?.diskSizeBytes == size)
    }

    @Test func cancellationReturnsToAvailableWithoutRegisteringAModel() async throws {
        let model = try #require(viewModel.downloadableModels.first)
        viewModel.downloadModel(id: model.id)
        let task = try #require(viewModel.modelDownloadTask)
        try await waitUntil { downloader.didStart }
        viewModel.cancelModelDownload(id: model.id)
        await task.value
        #expect(viewModel.downloadState(for: model) == .available)
        #expect(library.models.isEmpty)
        #expect(viewModel.activeModelDownloadID == nil)
    }

    @Test func aFailedDownloadCanBeRetried() async throws {
        let model = try #require(viewModel.downloadableModels.first)
        downloader.shouldFail = true
        viewModel.downloadModel(id: model.id)
        let task = try #require(viewModel.modelDownloadTask)
        await task.value
        #expect(viewModel.downloadState(for: model) == .failed(message: "The download server returned HTTP 503."))
        #expect(library.models.isEmpty)
        downloader.shouldFail = false
        downloader.shouldFinish = true
        viewModel.downloadModel(id: model.id)
        let retry = try #require(viewModel.modelDownloadTask)
        await retry.value
        #expect(library.models.map(\.id) == [model.id])
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private final class Keys: APIKeyStoring {
        func read(for baseURL: URL) -> String { "" }
        func save(_ key: String, for baseURL: URL) {}
    }

    private final class FakeDownloader: ModelDownloading {
        var didStart = false
        var shouldFinish = false
        var shouldFail = false

        @MainActor func install(
            _ model: DownloadableModel, manifest: URL, in directory: URL,
            progress: @escaping @Sendable (ModelDownloadProgress) -> Void
        ) async throws {
            didStart = true
            if shouldFail { throw URLSessionModelDownloader.InstallError.httpStatus(503) }
            progress(.init(downloadedBytes: model.downloadBytes / 2, totalBytes: model.downloadBytes))
            while !shouldFinish { try await Task.sleep(for: .milliseconds(5)) }
            for file in model.files {
                let url = directory.appending(path: file.path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("test".utf8).write(to: url)
            }
            let configuration = """
                {"id":"\(model.id)","name":"Test","language":"auto","llm_mode":"translate","files":{"cohere_transcribe_2":"cohere-transcribe-2"}}
                """
            let url = directory.appending(path: model.id).appendingPathComponent(ModelCatalog.configurationFileName)
            try Data(configuration.utf8).write(to: url)
        }
    }
}
