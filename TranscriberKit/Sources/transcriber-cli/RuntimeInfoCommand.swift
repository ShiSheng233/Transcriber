import ArgumentParser
import WhisperMLX

struct RuntimeInfoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "runtime-info",
        abstract: "Print the MLX runtime and Whisper decoder capacity."
    )

    func run() {
        print("runtime: MLX")
        print("device: \(WhisperMLXRuntime.device)")
        if let bytes = WhisperMLXRuntime.recommendedWorkingSetBytes {
            print("Metal recommended working set: \(bytes) bytes")
        }
        print("Whisper decoder slots: \(WhisperMLXBackend.slotCount)")
    }
}
