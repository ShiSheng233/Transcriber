import Foundation

nonisolated struct DownloadableModel: Identifiable, Sendable {
    struct File: Sendable {
        let url: URL
        let path: String
        let bytes: Int64
        let sha256: String
    }

    let id: String
    let title: String
    let summary: String
    let files: [File]

    var downloadBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    private static let vad = file(
        source: "TransWithAI/Whisper-Vad-EncDec-ASMR-onnx/resolve/6ac29e2cbf2f4f8e9b639861766a8639dd666e9c",
        name: "model.onnx", path: "vad/whisper-vad-asmr.onnx", bytes: 119_137_398,
        sha256: "cd47513515766d57f740e3094440dbbca9ab87e026b9cf21540d7ad588c0e047"
    )

    static let catalog = [
        model(
            id: "cohere-transcribe-2.0-bf16",
            title: String(localized: "Cohere Transcribe 2.0"),
            summary: String(localized: "General-purpose transcription in 14 languages."),
            source: "mlx-community/cohere-transcribe-2.0-bf16/resolve/238024eb52ebbcdda2d2aa90dc5c6bc8f178106b",
            subfolder: "cohere-transcribe-2",
            assets: [
                ("config.json", 2_219, "f989e33a0a032cf1a0b7a8dceedfb9d11cda1c574fe18aa2f166b4ad399b9f64"),
                ("processor_config.json", 1_187, "c6b8badb39b4621af0348edf9c2fca088ff178d8b6e664933c5023ced493b773"),
                ("tokenizer_config.json", 4_238, "9acb489676f6933e83f121cb0974d1f055b283dca5b7bf7c99cc647c7942abc3"),
                ("tokenizer.json", 1_816_684, "e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5"),
                ("model.safetensors", 4_337_240_906, "3aea0f0a85df41caa8b7d44f9d684fa350a1cf2c6aac21327c8976c26561c0b3"),
            ]
        ),
        model(
            id: "qwen3-asr-1.7b-ja-anime-galgame",
            title: String(localized: "Qwen3-ASR 1.7B JA Anime Galgame"),
            summary: String(localized: "Japanese transcription for anime and game dialogue."),
            source: "jaykwok/Qwen3-ASR-1.7B-JA-Anime-Galgame/resolve/6db0efecd56d4a7e0003190a6bd4cac056d0f390",
            subfolder: "qwen3-asr",
            assets: [
                ("config.json", 6_194, "2e74a751548b8ad7d7526d29365ad8144c345d8b412b1152d25dc6698452712f"),
                ("tokenizer_config.json", 12_487, "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"),
                ("tokenizer.json", 11_429_499, "0499602714160467f2d68b910651d6216020689f1e016be87a2d0019ee3baeab"),
                ("model.safetensors", 4_076_191_640, "11e6833181be3107ad4384464ba656d3f2c8b773806fe6b7fc615e3eb01bd661"),
            ]
        ),
    ]

    private static func model(
        id: String, title: String, summary: String, source: String, subfolder: String,
        assets: [(name: String, bytes: Int64, sha256: String)]
    ) -> Self {
        let files = assets.map {
            file(source: source, name: $0.name, path: "\(id)/\(subfolder)/\($0.name)", bytes: $0.bytes, sha256: $0.sha256)
        }
        return Self(id: id, title: title, summary: summary, files: files + [vad])
    }

    private static func file(source: String, name: String, path: String, bytes: Int64, sha256: String) -> File {
        guard let host = URL(string: "https://huggingface.co") else {
            preconditionFailure("Invalid Hugging Face base URL")
        }
        return File(url: host.appending(path: source).appendingPathComponent(name), path: path, bytes: bytes, sha256: sha256)
    }
}
