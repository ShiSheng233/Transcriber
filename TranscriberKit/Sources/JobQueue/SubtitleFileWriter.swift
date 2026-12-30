import Foundation
import SubtitleExport
import TranscriberCore

/// Where and in which formats subtitles are written.
public struct OutputSettings: Hashable, Sendable, Codable {
    public var formats: [SubtitleFormat]
    /// `nil` writes next to each source file, like the original.
    public var directory: URL?

    public init(formats: [SubtitleFormat], directory: URL?) {
        self.formats = formats
        self.directory = directory
    }
}

/// Exports new subtitle files or saves edits to a job's existing files.
package enum SubtitleFileWriter {
    /// Reserve a whole set together so all formats for a job use the same stem.
    /// Use a numbered stem if any destination is on disk or reserved by a job.
    package static func destinations(for sourceURL: URL, settings: OutputSettings, nameSuffix: String,
                                     reserved: Set<String>, overwrite: Bool = false) -> [URL] {
        let directory = settings.directory ?? sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent + nameSuffix
        var number = 1
        while true {
            let name = number == 1 ? stem : "\(stem) (\(number))"
            let urls = settings.formats.map { directory.appendingPathComponent("\(name).\($0.fileExtension)") }
            let keys = urls.map(pathKey)
            if reserved.isDisjoint(with: keys), overwrite || !urls.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                return urls
            }
            number += 1
        }
    }

    package static func pathKey(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
    }

    package static func export(_ segments: [TimedText], originals: [String?], to urls: [URL], spatialASS: Bool = false) throws {
        if let directory = urls.first?.deletingLastPathComponent() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var written: [URL] = []
        do {
            for url in urls {
                guard let format = format(of: url) else { continue }
                let text = SubtitleRenderer.render(segments, as: format, originals: originals, spatialASS: spatialASS)
                try Data(text.utf8).write(to: url, options: .withoutOverwriting)
                written.append(url)
            }
        } catch {
            for url in written {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    /// Renders `segments` again into files written earlier, each in the
    /// format its extension names.
    static func rewrite(_ segments: [TimedText], originals: [String?] = [], to urls: [URL]) throws {
        for url in urls {
            guard let format = format(of: url) else { continue }
            let existingVTT = if format == .vtt, FileManager.default.fileExists(atPath: url.path) {
                try SubtitleParser.readText(fileAt: url)
            } else {
                nil as String?
            }
            let text = SubtitleRenderer.render(segments, as: format, originals: originals, preserving: existingVTT)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static func format(of url: URL) -> SubtitleFormat? {
        SubtitleFormat.allCases.first { $0.fileExtension == url.pathExtension.lowercased() }
    }

    /// Text usable in a file name ("简体中文" stays, "/" and ":" go).
    package static func safeNamePart(_ text: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        let cleaned = text.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "translated" : cleaned
    }
}
