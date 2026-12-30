import ArgumentParser
import Foundation
import TranscriberCore

/// The diagnostics also accept a converted MLX directory outside a catalog.
struct WhisperModelPath {
    let directory: URL
    let tokenizer: URL?
    let decoding: DecodingSettings?

    init(_ path: String) throws {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ValidationError("Whisper model not found at \(url.path)")
        }
        guard isDirectory.boolValue || url.lastPathComponent == "model.safetensors" else {
            throw ValidationError("Expected a Whisper model folder, an MLX directory or model.safetensors")
        }
        let folder = isDirectory.boolValue ? url : url.deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent()
        let model: RecognitionModel?
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(ModelCatalog.configurationFileName).path) {
            model = try ModelCatalog.loadModel(in: folder)
        } else if let candidate = try? ModelCatalog.loadModel(in: parent),
                  candidate.files.mlx?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path {
            // A direct path inside the model should honor the same per-model overrides.
            model = candidate
        } else {
            model = nil
        }
        if let model {
            guard case .whisper(let settings) = model.decoding, let weights = model.files.mlx else {
                throw ValidationError("No MLX Whisper weights configured in \(model.directory.path)/model.json")
            }
            directory = weights
            tokenizer = model.files.tokenizer
            decoding = settings
        } else {
            directory = folder
            decoding = nil
            tokenizer = [folder, parent].map { $0.appendingPathComponent("tokenizer.json") }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }
        for name in ["config.json", "model.safetensors"] {
            let file = directory.appendingPathComponent(name)
            guard (try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw ValidationError("Missing MLX Whisper file at \(file.path)")
            }
        }
    }
}
