import Foundation
import SubtitleExport
import TranscriberCore

struct BatchSubtitleWriter {
    private var reservedPaths: Set<String> = []

    mutating func write(
        _ segments: [TimedText], originals: [String?], for input: URL, to directory: URL, formats: [SubtitleFormat],
        spatialASS: Bool = false
    ) throws -> [URL] {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let resolvedDirectory = directory.resolvingSymlinksInPath().standardizedFileURL
        let stem = input.deletingPathExtension().lastPathComponent
        var number = 1
        while true {
            let name = number == 1 ? stem : "\(stem) (\(number))"
            let filenames = formats.map { "\(name).\($0.fileExtension)" }
            let paths = filenames.map {
                resolvedDirectory.appendingPathComponent($0).path.folding(options: .caseInsensitive, locale: nil)
            }
            let outputs = filenames.map { directory.appendingPathComponent($0) }
            if reservedPaths.isDisjoint(with: paths),
               number == 1 || !outputs.contains(where: { fileManager.fileExists(atPath: $0.path) }) {
                reservedPaths.formUnion(paths)
                for (format, output) in zip(formats, outputs) {
                    try SubtitleRenderer.render(segments, as: format, originals: originals, spatialASS: spatialASS)
                        .write(to: output, atomically: true, encoding: .utf8)
                }
                return outputs
            }
            number += 1
        }
    }
}
