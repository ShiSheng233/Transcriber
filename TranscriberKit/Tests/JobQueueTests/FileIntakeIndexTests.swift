import Foundation
import Testing
@testable import JobQueue

struct FileIntakeIndexTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    @discardableResult
    private func file(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        return url
    }

    @Test func scansEachDirectoryOnceAcrossOverlappingDrops() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let names = (1...100).map { "clip\($0).mp4" }
        for name in names.reversed() { try file(name) }
        let nested = try file("nested/clip1.mp4")
        try file("nested/clip1.vtt")
        try file("nested/clip1.SRT")
        try file("nested/clip1.简体中文.srt")
        try file(".hidden.mp4")
        try file(".hidden/movie.wav")
        let first = root.appendingPathComponent("clip30.mp4")
        var scans: [String: Int] = [:]
        let intake = try FileIntake(scanning: [first, root, nested.deletingLastPathComponent(), first, root]) { folder in
            scans[folder.standardizedFileURL.path, default: 0] += 1
            return FileIntake.entries(in: folder)
        }
        #expect(scans.count == 2)
        #expect(scans.values.allSatisfy { $0 == 1 })
        #expect(intake.mediaToTranscribe.map(\.lastPathComponent) == ["clip30.mp4"] + names.filter { $0 != "clip30.mp4" })
        #expect(intake.mediaWithSubtitles.map(\.subtitleURL.lastPathComponent) == ["clip1.SRT"])
        #expect(intake.subtitleFiles.map(\.subtitleURL.lastPathComponent) == ["clip1.vtt"])
        #expect(intake.subtitleFiles.first?.mediaURL?.standardizedFileURL == nested.standardizedFileURL)
    }

    @Test func explicitlySelectedTranslationSurvivesFolderFiltering() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try file("scene.srt")
        let translated = try file("scene.简体中文.vtt")
        let intake = FileIntake([root, translated, translated])
        #expect(intake.subtitleFiles.map(\.subtitleURL.lastPathComponent) == ["scene.srt", "scene.简体中文.vtt"])
    }

    @Test func cancellationDuringListingStopsTheScan() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try file("movie.mp4")
        let folder = root
        let scan = Task.detached {
            try FileIntake(scanning: [folder]) { directory in
                withUnsafeCurrentTask { $0?.cancel() }
                return FileIntake.entries(in: directory)
            }
        }
        await #expect(throws: CancellationError.self) { try await scan.value }
    }
}
