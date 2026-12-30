import CryptoKit
import Foundation
import MediaDecoding

/// The memory and disk caches use the same version, including the identity
/// of the file at the path. An atomic replacement can preserve size and mtime.
enum MediaCacheFiles {
    enum ReadError: Error {
        case sourceChanged
    }

    private static func url(for version: MediaFileVersion, in directory: URL, fileExtension: String) -> URL {
        let digest = SHA256.hash(data: Data(version.identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest).appendingPathExtension(fileExtension)
    }

    /// The app's own folder in the user's Caches.
    static func standardDirectory(named name: String) -> URL {
        URL.cachesDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Transcriber", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    /// Creates the folder if needed and deletes the files with these
    /// extensions not used for `lifetime`.
    static func prepare(_ directory: URL, fileExtensions: Set<String>, lifetime: Duration) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cutoff = Date.now.addingTimeInterval(-Double(lifetime.components.seconds))
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files where fileExtensions.contains(file.pathExtension) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// A cache file's contents, touched on use so files in use do not expire.
    static func read<Value>(
        for mediaURL: URL, version: MediaFileVersion, in directory: URL, fileExtension: String,
        decode: (Data) -> Value?
    ) -> Value? {
        let file = url(for: version, in: directory, fileExtension: fileExtension)
        guard let data = try? Data(contentsOf: file), let value = decode(data),
              MediaFileVersion(of: mediaURL) == version else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
        return value
    }

    /// Publish only for the version that was analyzed. In particular, never
    /// derive a new destination from the file now occupying the same path.
    static func store(
        _ data: Data, for mediaURL: URL, version: MediaFileVersion, in directory: URL, fileExtension: String
    ) {
        guard MediaFileVersion(of: mediaURL) == version else { return }
        let file = url(for: version, in: directory, fileExtension: fileExtension)
        try? data.write(to: file, options: .atomic)
    }
}
