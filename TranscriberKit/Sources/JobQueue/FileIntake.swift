import Foundation
import SubtitleExport

/// Sorts added files into what the queue should do with them.
///
/// - A subtitle file (SRT, VTT) is opened for editing; a media file with the
///   same name next to it is used for the preview.
/// - A media file is transcribed, unless a subtitle file with the same name
///   sits next to it: then the user decides (edit or translate those
///   subtitles, or transcribe again).
/// - Folders are searched; there, translations the app wrote earlier
///   ("movie.简体中文.srt" next to "movie.mp4") are skipped.
public struct FileIntake: Equatable, Sendable {
    public struct MediaWithSubtitles: Equatable, Sendable {
        public let mediaURL: URL
        public let subtitleURL: URL
    }

    public struct SubtitleFile: Equatable, Sendable {
        public let subtitleURL: URL
        public let mediaURL: URL?

        public init(subtitleURL: URL, mediaURL: URL?) {
            self.subtitleURL = subtitleURL
            self.mediaURL = mediaURL
        }
    }

    public static let mediaExtensions: Set<String> = [
        "mp3", "wav", "flac", "m4a", "aac", "ogg", "opus", "wma", "mp4", "mkv", "avi", "mov", "webm", "flv", "wmv", "ts",
    ]

    public var mediaToTranscribe: [URL] = []
    public var mediaWithSubtitles: [MediaWithSubtitles] = []
    public var subtitleFiles: [SubtitleFile] = []

    public var isEmpty: Bool {
        mediaToTranscribe.isEmpty && mediaWithSubtitles.isEmpty && subtitleFiles.isEmpty
    }

    public init(_ urls: [URL]) {
        // A cancelled scan never hands the caller a partially classified batch.
        self = (try? Self(scanning: urls, enumerate: Self.entries)) ?? Self()
    }

    private init() {}

    init(scanning urls: [URL], enumerate: (URL) -> FileManager.DirectoryEnumerator?) throws {
        var indexes: [String: DirectoryIndex] = [:]
        func index(for folder: URL) throws -> DirectoryIndex {
            let key = folder.standardizedFileURL.path
            if let index = indexes[key] { return index }
            let index = try DirectoryIndex(enumerate(folder))
            indexes[key] = index
            return index
        }

        var media: [URL] = []
        var subtitles: [URL] = []
        var searched = Set<String>()
        var seen = Set<URL>()
        for url in urls {
            try Task.checkCancellation()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }

            var files: [URL] = []
            if isDirectory.boolValue {
                var folders = [url]
                while let folder = folders.popLast() {
                    try Task.checkCancellation()
                    guard searched.insert(folder.standardizedFileURL.path).inserted else { continue }
                    let listing = try index(for: folder)
                    folders += listing.subfolders
                    for file in listing.visibleFiles {
                        try Task.checkCancellation()
                        if !listing.isEarlierTranslation(file) { files.append(file) }
                    }
                }
                // Natural ordering spans the entire dropped tree, independently
                // of directory enumeration order. Keep separate drops in order.
                try files.sort {
                    try Task.checkCancellation()
                    return $0.path.localizedStandardCompare($1.path) == .orderedAscending
                }
            } else {
                // Explicitly selected translations are always eligible.
                files = [url]
            }
            for file in files {
                try Task.checkCancellation()
                guard seen.insert(file.standardizedFileURL).inserted else { continue }
                let ext = file.pathExtension.lowercased()
                if Self.mediaExtensions.contains(ext) { media.append(file) }
                if SubtitleParser.fileExtensions.contains(ext) { subtitles.append(file) }
            }
        }

        var claimedSubtitles = Set<URL>()
        for file in media {
            try Task.checkCancellation()
            let folder = file.deletingLastPathComponent()
            let stem = file.deletingPathExtension().lastPathComponent
            if let name = try index(for: folder).subtitleNames[stem] {
                // A listing may spell /var as /private/var. Preserve the caller's path.
                let subtitle = folder.appendingPathComponent(name, isDirectory: false)
                mediaWithSubtitles.append(MediaWithSubtitles(mediaURL: file, subtitleURL: subtitle))
                claimedSubtitles.insert(subtitle.standardizedFileURL)
            } else {
                mediaToTranscribe.append(file)
            }
        }
        for file in subtitles {
            try Task.checkCancellation()
            guard !claimedSubtitles.contains(file.standardizedFileURL) else { continue }
            let folder = file.deletingLastPathComponent()
            let stem = file.deletingPathExtension().lastPathComponent
            let media = try index(for: folder).mediaNames[stem].map { folder.appendingPathComponent($0, isDirectory: false) }
            subtitleFiles.append(SubtitleFile(subtitleURL: file, mediaURL: media))
        }
    }

    private static let entryKeys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isHiddenKey, .isSymbolicLinkKey]

    static func entries(in folder: URL) -> FileManager.DirectoryEnumerator? {
        FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(entryKeys), options: [.skipsSubdirectoryDescendants]
        )
    }

    /// A shallow listing doubles as a sibling lookup for direct drops and
    /// recursive searches. A hidden sibling can still accompany an explicit file.
    private struct DirectoryIndex {
        var subfolders: [URL] = []
        var visibleFiles: [URL] = []
        var mediaNames: [String: String] = [:]
        var subtitleNames: [String: String] = [:]

        init(_ entries: FileManager.DirectoryEnumerator?) throws {
            guard let entries else { return }
            for case let file as URL in entries {
                try Task.checkCancellation()
                guard let values = try? file.resourceValues(forKeys: FileIntake.entryKeys) else { continue }
                let name = file.lastPathComponent
                let visible = values.isHidden != true && !name.hasPrefix(".")
                if values.isDirectory == true {
                    if visible && values.isSymbolicLink != true { subfolders.append(file) }
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let ext = file.pathExtension.lowercased()
                let stem = file.deletingPathExtension().lastPathComponent
                // The original sibling lookup chose the lexicographically first filename.
                if FileIntake.mediaExtensions.contains(ext) {
                    mediaNames[stem] = min(mediaNames[stem] ?? name, name)
                } else if SubtitleParser.fileExtensions.contains(ext) {
                    subtitleNames[stem] = min(subtitleNames[stem] ?? name, name)
                } else {
                    continue
                }
                if visible { visibleFiles.append(file) }
            }
        }

        /// "movie.简体中文.srt" when "movie.srt" or a "movie" media file is beside it.
        func isEarlierTranslation(_ file: URL) -> Bool {
            guard SubtitleParser.fileExtensions.contains(file.pathExtension.lowercased()) else { return false }
            // URL.pathExtension does not accept "简体中文" as an extension.
            let stem = file.deletingPathExtension().lastPathComponent
            guard let dot = stem.lastIndex(of: "."), dot != stem.startIndex else { return false }
            let base = String(stem[..<dot])
            return subtitleNames[base] != nil || mediaNames[base] != nil
        }
    }
}
