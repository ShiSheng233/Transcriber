import Foundation

/// The models installed in a models folder: every subfolder with a `model.json`.
public struct ModelCatalog: Sendable {
    public static let configurationFileName = "model.json"

    public struct Problem: Hashable, Sendable {
        public let configurationURL: URL
        public let message: String
    }

    public let models: [RecognitionModel]
    /// The models folder itself, or configurations that could not be loaded.
    public let problems: [Problem]

    public func model(withID id: String) -> RecognitionModel? {
        models.first { $0.id == id }
    }

    public static func loadModel(in folder: URL) throws -> RecognitionModel {
        let file = folder.appendingPathComponent(configurationFileName).resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Expected a regular file"))
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let configuration = try decoder.decode(ModelConfiguration.self, from: Data(contentsOf: file))
        try configuration.validate()
        return try configuration.model(in: folder)
    }

    public static func scan(_ modelsDirectory: URL, missingDirectoryIsEmpty: Bool = false) -> ModelCatalog {
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(
                at: modelsDirectory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
            )
        } catch let error as CocoaError where missingDirectoryIsEmpty
            && (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile) {
            return ModelCatalog(models: [], problems: [])
        } catch {
            return ModelCatalog(models: [], problems: [Problem(configurationURL: modelsDirectory, message: error.localizedDescription)])
        }
        var modelIDs: Set<String> = []
        var models: [RecognitionModel] = []
        var problems: [Problem] = []

        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let configurationURL = folder.appendingPathComponent(configurationFileName)
            do {
                let entry = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard entry.isDirectory == true || entry.isSymbolicLink == true else { continue }
                let model = try loadModel(in: folder)
                // Both the toolbar and CLI select by id. Keep the first valid
                // folder in scan order, as model(withID:) always has.
                guard modelIDs.insert(model.id).inserted else {
                    problems.append(Problem(configurationURL: configurationURL, message: "Duplicate model id: \(model.id)"))
                    continue
                }
                models.append(model)
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                continue  // not a model folder (e.g. vad/)
            } catch DecodingError.dataCorrupted(let context), DecodingError.keyNotFound(_, let context),
                    DecodingError.valueNotFound(_, let context), DecodingError.typeMismatch(_, let context) {
                problems.append(Problem(configurationURL: configurationURL, message: context.debugDescription))
            } catch {
                problems.append(Problem(configurationURL: configurationURL, message: error.localizedDescription))
            }
        }
        return ModelCatalog(models: models, problems: problems)
    }
}

private extension ModelConfiguration {
    /// Validate before constructing AudioTime values or passing ranges to the
    /// decoder. A bad model.json must not stop other models from loading.
    func validate() throws {
        func require(_ valid: Bool, _ message: String) throws {
            if !valid {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: message))
            }
        }
        try require(!id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing model id")
        try require(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing model name")
        try require(!language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing model language")

        let maxMilliseconds = AudioTime(samples: Int.max).milliseconds
        let durations = [vad?.minSpeechDurationMs, vad?.minSilenceDurationMs, vad?.speechPadMs,
                         segmentation?.groupGapMs, segmentation?.groupMaxMs, segmentation?.leadingSilenceMs,
                         merge?.maxGapMs, merge?.maxDurationMs]
        for case let duration? in durations {
            try require((0...maxMilliseconds).contains(duration), "Invalid duration in milliseconds")
        }
        if let seconds = vad?.maxSpeechDurationS {
            try require(seconds > 0 && seconds < AudioTime(samples: Int.max).seconds, "Invalid max_speech_duration_s")
        }
        if let tokens = decoding?.maxNewTokens {
            try require(tokens > 0, "max_new_tokens must be positive")
        }
        guard files?.qwen3Asr == nil, files?.cohereTranscribe2 == nil else { return }
        if let temperatures = decoding?.temperatures {
            try require(!temperatures.isEmpty, "Expected at least one temperature")
        }
        if let bestOf = decoding?.bestOf {
            try require(bestOf > 0, "best_of must be positive")
        }
        if let timestamp = decoding?.maxInitialTimestamp {
            try require(timestamp >= 0 && timestamp < AudioTime(samples: Int.max).seconds, "Invalid max_initial_timestamp")
        }
        if let seconds = chunking?.targetChunkDurationS {
            try require(seconds >= AudioTime(samples: 1).seconds, "Chunk duration must span at least one sample")
        }
        if let factor = chunking?.splitWindowFactor {
            // Searching before the chunk start can pick the same pause forever.
            try require((0...1).contains(factor), "split_window_factor must be between zero and one")
        }
    }
}
