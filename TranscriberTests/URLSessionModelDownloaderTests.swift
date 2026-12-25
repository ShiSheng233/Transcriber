import Foundation
import Testing
import TranscriberCore

final class URLSessionModelDownloaderTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let model: DownloadableModel
    private var manifest: URL { root.appendingPathComponent("fixture.json") }
    private var modelsDirectory: URL { root.appendingPathComponent("Models") }
    private var destination: URL { modelsDirectory.appending(path: "example/model.bin") }
    private var installedManifest: URL { modelsDirectory.appending(path: "example/\(ModelCatalog.configurationFileName)") }

    init() throws {
        let source = root.appendingPathComponent("source")
        model = .init(id: "example", title: "Example", summary: "", files: [
            .init(url: source, path: "example/model.bin", bytes: 3,
                  sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        ])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"id":"example","name":"Example","language":"ja","task":"transcribe","llm_mode":"translate"}"#.utf8).write(to: manifest)
    }

    isolated deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func publishesTheVerifiedAssetAndManifestAndSkipsAnExistingAsset() async throws {
        let manifestDestination = installedManifest
        let downloader = URLSessionModelDownloader { _, partial, _ in
            #expect(!FileManager.default.fileExists(atPath: manifestDestination.path))
            try Data("abc".utf8).write(to: partial)
        }
        try await downloader.install(model, manifest: manifest, in: modelsDirectory) { _ in }
        #expect(try Data(contentsOf: destination) == Data("abc".utf8))
        #expect(ModelCatalog.scan(modelsDirectory).models.map(\.id) == [model.id])

        try FileManager.default.removeItem(at: installedManifest)
        let noTransfer = URLSessionModelDownloader { _, _, _ in
            Issue.record("A completed file should not be downloaded again")
            throw CancellationError()
        }
        try await noTransfer.install(model, manifest: manifest, in: modelsDirectory) { _ in }
        #expect(FileManager.default.fileExists(atPath: installedManifest.path))
    }

    @Test func replacesAnExistingAssetWithTheWrongHash() async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("ab".utf8).write(to: destination)
        let downloader = URLSessionModelDownloader { _, partial, _ in
            try Data("abc".utf8).write(to: partial)
        }
        try await runInstall(downloader)
        #expect(try Data(contentsOf: destination) == Data("abc".utf8))
        #expect(ModelCatalog.scan(modelsDirectory).models.map(\.id) == [model.id])
    }

    @Test func preservesAValidCustomManifestWhileCompletingInstallation() async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let custom = Data(#"{"id":"example","name":"Custom name","language":"en","task":"transcribe","llm_mode":"polish"}"#.utf8)
        try custom.write(to: installedManifest)
        let downloader = URLSessionModelDownloader { _, partial, _ in
            try Data("abc".utf8).write(to: partial)
        }
        try await runInstall(downloader)
        #expect(try Data(contentsOf: destination) == Data("abc".utf8))
        #expect(try Data(contentsOf: installedManifest) == custom)
    }

    @Test func replacesAnInvalidManifestWithTheCanonicalManifest() async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("invalid JSON".utf8).write(to: installedManifest)
        let manifestDestination = installedManifest
        let downloader = URLSessionModelDownloader { _, partial, _ in
            #expect(try Data(contentsOf: manifestDestination) == Data("invalid JSON".utf8))
            try Data("abc".utf8).write(to: partial)
        }
        try await runInstall(downloader)
        #expect(try Data(contentsOf: installedManifest) == Data(contentsOf: manifest))
        #expect(ModelCatalog.scan(modelsDirectory).models.map(\.id) == [model.id])
    }

    @Test func replacesAManifestForADifferentModel() async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"id":"other","name":"Other model","language":"ja","task":"transcribe","llm_mode":"translate"}"#.utf8)
            .write(to: installedManifest)
        let downloader = URLSessionModelDownloader { _, partial, _ in
            try Data("abc".utf8).write(to: partial)
        }
        try await runInstall(downloader)
        #expect(try Data(contentsOf: installedManifest) == Data(contentsOf: manifest))
    }

    @Test func aWrongHashLeavesNoPartialFileOrDiscoverableModel() async throws {
        let downloader = URLSessionModelDownloader { _, partial, _ in
            try Data("bad".utf8).write(to: partial)
        }
        await #expect(throws: URLSessionModelDownloader.InstallError.self) {
            try await self.runInstall(downloader)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path).isEmpty)
        #expect(ModelCatalog.scan(modelsDirectory).models.isEmpty)
    }

    private func runInstall(_ downloader: URLSessionModelDownloader) async throws {
        try await downloader.install(model, manifest: manifest, in: modelsDirectory) { _ in }
    }
}
