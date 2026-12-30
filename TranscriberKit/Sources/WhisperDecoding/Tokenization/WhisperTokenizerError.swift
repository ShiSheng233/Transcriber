import Foundation

public enum WhisperTokenizerError: LocalizedError, Equatable {
    case unreadableFile(URL)
    case missingSpecialToken(String)
    case invalidSpecialTokenOrder
    case invalidVocabulary
    case invalidTimestamps
    case unknownByteCharacter(Character)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let url): "The model's tokenizer “\(url.lastPathComponent)” could not be read from \(url.deletingLastPathComponent().path)."
        case .missingSpecialToken(let token): "The model's tokenizer has no \(token) token."
        case .invalidSpecialTokenOrder: "The Whisper special tokens are out of order."
        case .invalidVocabulary: "The tokenizer has missing, duplicate or out-of-range token IDs."
        case .invalidTimestamps: "The tokenizer's timestamps must start at 0.00 and advance in 20 ms steps."
        case .unknownByteCharacter(let character): "The model's tokenizer has an unknown character: \(character)"
        }
    }
}
