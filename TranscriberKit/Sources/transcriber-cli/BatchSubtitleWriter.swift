import Foundation
import JobQueue
import SubtitleExport
import TranscriberCore

/// Both commands protect all inputs (including later ones), then reserve each
/// successfully exported set. Even --overwrite cannot clobber this batch.
struct BatchSubtitleWriter {
    private var reservedPaths: Set<String>
    private let overwrite: Bool

    init(inputs: [URL] = [], overwrite: Bool = false) {
        reservedPaths = Set(inputs.map(SubtitleFileWriter.pathKey))
        self.overwrite = overwrite
    }

    mutating func write(
        _ segments: [TimedText], originals: [String?], for input: URL, to directory: URL, formats: [SubtitleFormat],
        spatialASS: Bool = false, language: String? = nil
    ) throws -> [URL] {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        reservedPaths.insert(SubtitleFileWriter.pathKey(input))
        var seen = Set<SubtitleFormat>()
        let settings = OutputSettings(formats: formats.filter { seen.insert($0).inserted }, directory: directory)
        let suffix = language.map { "." + SubtitleFileWriter.safeNamePart($0) } ?? ""
        let urls = SubtitleFileWriter.destinations(
            for: input, settings: settings, nameSuffix: suffix, reserved: reservedPaths, overwrite: overwrite
        )
        try Self.export(segments, originals: originals, to: urls, spatialASS: spatialASS, overwrite: overwrite)
        reservedPaths.formUnion(urls.map(SubtitleFileWriter.pathKey))
        return urls
    }

    /// The shared exporter creates files exclusively and rolls back only the
    /// ones it created. Keep prior files on the same volume until it succeeds.
    private static func export(
        _ segments: [TimedText], originals: [String?], to urls: [URL], spatialASS: Bool, overwrite: Bool
    ) throws {
        let manager = FileManager.default
        var backups: [(original: URL, backup: URL)] = []
        do {
            if overwrite {
                for url in urls where manager.fileExists(atPath: url.path) {
                    let attributes = try manager.attributesOfItem(atPath: url.path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular else {
                        throw BatchWriteError.notAFile(url)
                    }
                    let backup = url.deletingLastPathComponent().appendingPathComponent(".transcriber-\(UUID()).bak")
                    try manager.moveItem(at: url, to: backup)
                    backups.append((url, backup))
                }
            }
            try SubtitleFileWriter.export(segments, originals: originals, to: urls, spatialASS: spatialASS)
        } catch {
            // A concurrent writer may have claimed a name. Leave the backup
            // for manual recovery instead of overwriting the new occupant.
            var unrestored: [URL] = []
            for prior in backups {
                do { try manager.moveItem(at: prior.backup, to: prior.original) }
                catch { unrestored.append(prior.backup) }
            }
            if !unrestored.isEmpty { throw BatchWriteError.restoreFailed(unrestored, error) }
            throw error
        }
        for prior in backups { try? manager.removeItem(at: prior.backup) }
    }

    private enum BatchWriteError: LocalizedError {
        case notAFile(URL)
        case restoreFailed([URL], any Error)

        var errorDescription: String? {
            switch self {
            case .notAFile(let url):
                "Cannot overwrite a directory or special file at \(url.path)."
            case .restoreFailed(let files, let error):
                "\(error.localizedDescription) Previous subtitles were preserved at \(files.map(\.path).joined(separator: ", "))."
            }
        }
    }
}
