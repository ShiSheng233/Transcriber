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
                let fileManager = FileManager.default
                var engines: [String] = []
                if let weights = model.files.whisperCpp, fileManager.fileExists(atPath: weights.path) { engines.append("whisper.cpp") }
                if let weights = model.files.mlx, fileManager.fileExists(atPath: weights.path) { engines.append("MLX") }
                engineList = engines.isEmpty ? "no weights" : engines.joined(separator: ", ")
            }
            print("\(model.id)\t\(model.displayName) — \(model.summary) [\(engineList)]")
        }
        for problem in catalog.problems {
            print("error: \(problem.configurationURL.path): \(problem.message)")
        }
    }
}
