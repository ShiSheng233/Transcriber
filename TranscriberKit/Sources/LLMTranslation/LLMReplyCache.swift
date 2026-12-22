import CryptoKit
import Foundation

/// Complete language-model replies on disk, so a run that was stopped, failed
/// part way or is started again does not pay for batches it already has.
///
/// A reply is found by endpoint, model, temperature, instructions and lines
/// with their context, as text and times (a line moved in time may now read
/// differently). Not by what depends on earlier replies (the running
/// summaries, the context lines' answers), so a resumed run reuses a batch
/// even if an earlier one came back different.
public struct LLMReplyCache: Sendable {
    /// Replies older than this are deleted when the cache is opened.
    public static let defaultLifetime: Duration = .seconds(14 * 24 * 60 * 60)

    private let directory: URL

    /// Creates the folder if needed and deletes expired replies.
    public init(directory: URL, lifetime: Duration = Self.defaultLifetime) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.deleteReplies(in: directory, olderThan: Date.now.addingTimeInterval(-Double(lifetime.components.seconds)))
    }

    /// The folder the app uses: its own folder in the user's Caches, which
    /// the Homebrew cask's zap removes.
    public static var standardDirectory: URL {
        URL.cachesDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Transcriber", isDirectory: true)
            .appendingPathComponent("LLMReplies", isDirectory: true)
    }

    struct Key: Encodable {
        let endpoint: URL?
        let temperature: Double
        let model: String
        let instructions: String
        let request: String
    }

    func reply(for key: Key) -> Data? {
        guard let file = fileURL(for: key) else { return nil }
        return try? Data(contentsOf: file)
    }

    func store(_ reply: Data, for key: Key) {
        guard let file = fileURL(for: key) else { return }
        try? reply.write(to: file, options: .atomic)
    }

    private func fileURL(for key: Key) -> URL? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let encoded = try? encoder.encode(key) else { return nil }
        let digest = SHA256.hash(data: encoded)
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    private static func deleteReplies(in directory: URL, olderThan cutoff: Date) {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        for file in files where file.pathExtension == "json" {
            let name = file.deletingPathExtension().lastPathComponent
            guard name.utf8.count == SHA256Digest.byteCount * 2, name.allSatisfy(\.isHexDigit),
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            if let modified = values.contentModificationDate, modified < cutoff {
                try? fileManager.removeItem(at: file)
            }
        }
    }
}
