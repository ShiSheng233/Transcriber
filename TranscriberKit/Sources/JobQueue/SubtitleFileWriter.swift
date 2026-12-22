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

/// Writes `<source name><suffix>.<format>` files, replacing existing ones.
enum SubtitleFileWriter {
    /// Reserve a whole set together so all formats for a job use the same stem.
    /// A normal re-export replaces existing files. Never overwrite another job's
    /// files or an existing file when choosing an alternate name automatically.
    static func destinations(for sourceURL: URL, settings: OutputSettings, nameSuffix: String,
                             reserved: Set<String>) -> [URL] {
        let directory = settings.directory ?? sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent + nameSuffix
        var number = 1
        while true {
            let name = number == 1 ? stem : "\(stem) (\(number))"
            let urls = settings.formats.map { directory.appendingPathComponent("\(name).\($0.fileExtension)") }
            let keys = urls.map(pathKey)
            if reserved.isDisjoint(with: keys), number == 1 || !urls.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                return urls
            }
            number += 1
        }
    }

    static func pathKey(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
    }

    static func export(_ segments: [TimedText], originals: [String?], to urls: [URL]) throws {
        if let directory = urls.first?.deletingLastPathComponent() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try rewrite(segments, originals: originals, to: urls)
    }

    /// Renders `segments` again into files written earlier, each in the
    /// format its extension names.
    static func rewrite(_ segments: [TimedText], originals: [String?] = [], to urls: [URL]) throws {
        for url in urls {
            guard let format = SubtitleFormat.allCases.first(where: { $0.fileExtension == url.pathExtension.lowercased() }) else {
                continue
            }
            try SubtitleRenderer.render(segments, as: format, originals: originals).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Text usable in a file name ("简体中文" stays, "/" and ":" go).
    static func safeNamePart(_ text: String) -> String {
        let cleaned = text.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "translated" : cleaned
    }
}
