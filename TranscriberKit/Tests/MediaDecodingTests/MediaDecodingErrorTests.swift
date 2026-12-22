import Foundation
import MediaDecoding
import Testing

struct MediaDecodingErrorTests {
    /// The queue shows `localizedDescription`: without a message of its own
    /// it read "MediaDecodingError error 0".
    @Test func aDamagedFileIsNamedInTheMessage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-broken.mp4")
        try Data(repeating: 7, count: 4096).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let error = #expect(throws: MediaDecodingError.self) { _ = try MediaDecoder().decodeAudio(at: url) }
        let message = try #require(error).localizedDescription
        #expect(message.contains("broken.mp4"))
        #expect(!message.contains("MediaDecodingError"))
    }
}
