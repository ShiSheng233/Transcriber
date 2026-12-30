import ArgumentParser
import Foundation
import LLMTranslation
import SubtitleExport

struct TranslateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "translate",
        abstract: "Translate SRT or VTT files with the language model, writing <name>.<language>.srt next to each."
    )

    @OptionGroup var endpoint: LLMEndpointOptions

    @Option(help: "LLM model id.")
    var llmModel: String

    @Option(help: "Target language, as the model should read it.")
    var language: String = "简体中文"

    @Flag(help: "Write the original under each translated line (bilingual subtitles).")
    var bilingual = false

    @Flag(help: "Replace existing output files. By default, use numbered names when a file exists.")
    var overwrite = false

    @Argument(help: "Subtitle files.")
    var inputs: [String]

    func run() async throws {
        let refiner = SubtitleRefiner(client: try endpoint.makeClient(), configuration: .init(model: llmModel))
        let files = inputs.map { URL(fileURLWithPath: $0) }
        var writer = BatchSubtitleWriter(inputs: files, overwrite: overwrite)
        for url in files {
            try Task.checkCancellation()
            let original = try SubtitleParser.parse(fileAt: url)
            print("\(url.lastPathComponent): \(original.count) subtitles")
            let result = try await refiner.refine(original, job: .translateSubtitles(targetLanguage: language)) { batch in
                if !batch.isPreview { print("  batch \(batch.completed)/\(batch.total)") }
            }
            let unanswered = original.count - result.answeredLines.count - result.droppedLines.count
            if unanswered > 0 {
                print("  warning: \(unanswered) of \(original.count) lines kept their original text (\(result.firstFailure ?? "incomplete reply"))")
            }
            try Task.checkCancellation()
            let originals = bilingual ? original.map(\.text) : []
            let outputs = try writer.write(
                result.segments, originals: originals, for: url, to: url.deletingLastPathComponent(), formats: [.srt], language: language
            )
            for output in outputs { print("  wrote \(output.path)") }
        }
    }
}
