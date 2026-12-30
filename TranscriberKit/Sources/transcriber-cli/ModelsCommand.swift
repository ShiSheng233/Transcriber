import ArgumentParser
import Foundation
import TranscriberCore

struct ModelsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "models",
        abstract: "List the models (folders with a model.json) in a models folder."
    )

    @Option(help: "Directory holding one folder per model.")
    var modelsDirectory: String = "Models"

    func run() throws {
        let catalog = ModelCatalog.scan(URL(fileURLWithPath: modelsDirectory))
        for model in catalog.models {
            let engineList: String
            switch model.decoding {
            case .qwen3ASR(let settings):
                engineList = settings.firstMissingFile == nil ? "Qwen3-ASR (MLX)" : "no weights"
            case .cohereTranscribe2(let settings):
                engineList = settings.firstMissingFile == nil ? "Cohere Transcribe 2 (MLX)" : "no weights"
            case .whisper:
                if model.files.mlx == nil {
                    engineList = "no MLX model directory configured"
                } else if let missing = model.files.firstMissingWhisperFile {
                    engineList = "missing \(missing.lastPathComponent)"
                } else {
                    engineList = "Whisper (MLX)"
                }
            }
            print("\(model.id)\t\(model.displayName) — \(model.summary) [\(engineList)]")
        }
        for problem in catalog.problems {
            print("error: \(problem.configurationURL.path): \(problem.message)")
        }
    }
}
