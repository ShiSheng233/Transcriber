import Foundation
import SubtitleExport
import Testing
import TranscriberCore
@testable import transcriber_cli

struct BatchSubtitleWriterTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test(arguments: ["Audio.mp3", "audio.mp3"])
    func sameNamedInputsKeepTheirOwnSubtitles(_ secondName: String) throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = folder.appendingPathComponent("\(URL(fileURLWithPath: secondName).deletingPathExtension().lastPathComponent) (2).vtt")
        try "Existing subtitles".write(to: existing, atomically: true, encoding: .utf8)
        let firstInput = folder.appendingPathComponent("first/Audio.mp3")
        let secondInput = folder.appendingPathComponent("second/\(secondName)")
        let firstLine = TimedText(start: .zero, end: AudioTime(seconds: 1), text: "First subtitles")
        let secondLine = TimedText(start: .zero, end: AudioTime(seconds: 1), text: "Second subtitles")
        let formats: [SubtitleFormat] = [.srt, .vtt]
        var writer = BatchSubtitleWriter()

        let first = try writer.write([firstLine], originals: [], for: firstInput, to: folder, formats: formats)
        let second = try writer.write([secondLine], originals: [], for: secondInput, to: folder, formats: formats)

        #expect(first.map(\.lastPathComponent) == ["Audio.srt", "Audio.vtt"])
        let secondStem = secondInput.deletingPathExtension().lastPathComponent
        #expect(second.map(\.lastPathComponent) == ["\(secondStem) (3).srt", "\(secondStem) (3).vtt"])
        for (url, format) in zip(first, formats) {
            #expect(try String(contentsOf: url, encoding: .utf8) == SubtitleRenderer.render([firstLine], as: format))
        }
        for (url, format) in zip(second, formats) {
            #expect(try String(contentsOf: url, encoding: .utf8) == SubtitleRenderer.render([secondLine], as: format))
        }
        #expect(try String(contentsOf: existing, encoding: .utf8) == "Existing subtitles")
    }

    @Test func sameNamedInputsInDifferentOutputFoldersNeedNoSuffix() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var writer = BatchSubtitleWriter()
        for subfolder in ["first", "second"] {
            let directory = folder.appendingPathComponent(subfolder)
            let input = directory.appendingPathComponent("Audio.mp3")
            let outputs = try writer.write([], originals: [], for: input, to: directory, formats: [.srt])
            #expect(outputs == [directory.appendingPathComponent("Audio.srt")])
        }
    }

    @Test func spatialPlacementReachesOnlyASSOutput() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("Audio.wav")
        let cue = TimedText(
            start: .zero, end: AudioTime(seconds: 1), text: "From the left",
            spatialPlacement: SpatialPlacement(startPan: -1, endPan: -1, earChannel: .left)
        )
        var writer = BatchSubtitleWriter()
        let outputs = try writer.write([cue], originals: [], for: input, to: folder, formats: [.ass, .srt], spatialASS: true)

        let ass = try String(contentsOf: #require(outputs.first), encoding: .utf8)
        let srt = try String(contentsOf: #require(outputs.last), encoding: .utf8)
        #expect(ass.contains(",Left,"))
        #expect(srt == SubtitleRenderer.render([cue], as: .srt))
    }

    @Test func noFormatsWriteNoFiles() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("Audio.mp3")
        var writer = BatchSubtitleWriter()

        #expect(try writer.write([], originals: [], for: input, to: folder, formats: []).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func anOutputDirectoryThatIsAFileThrows() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try "Not a directory".write(to: folder, atomically: true, encoding: .utf8)
        let input = folder.appendingPathComponent("Audio.mp3")
        var writer = BatchSubtitleWriter()

        #expect(throws: CocoaError.self) {
            try writer.write([], originals: [], for: input, to: folder, formats: [.srt])
        }
    }
}
