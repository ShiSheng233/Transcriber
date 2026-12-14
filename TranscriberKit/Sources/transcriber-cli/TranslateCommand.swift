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

    @Argument(help: "Subtitle files.")
    var inputs: [String]

    func run() async throws {
        let refiner = SubtitleRefiner(client: try endpoint.makeClient(), configuration: .init(model: llmModel))
        for input in inputs {
            let url = URL(fileURLWithPath: input)
            let original = try SubtitleParser.parse(fileAt: url)
            print("\(url.lastPathComponent): \(original.count) subtitles")
            let result = try await refiner.refine(original, job: .translateSubtitles(targetLanguage: language)) { batch in
                if !batch.isPreview { print("  batch \(batch.completed)/\(batch.total)") }
            }
            let unanswered = original.count - result.answeredLines.count - result.droppedLines.count
            if unanswered > 0 {
                print("  warning: \(unanswered) of \(original.count) lines kept their original text (\(result.firstFailure ?? "incomplete reply"))")
            }
            let translated = result.segments
            let outputURL = url.deletingLastPathComponent().appendingPathComponent("\(url.deletingPathExtension().lastPathComponent).\(language).srt")
            let originals = bilingual ? original.map(\.text) : []
            try SubtitleRenderer.render(translated, as: .srt, originals: originals).write(to: outputURL, atomically: true, encoding: .utf8)
            print("  wrote \(outputURL.path)")
        }
    }
}
