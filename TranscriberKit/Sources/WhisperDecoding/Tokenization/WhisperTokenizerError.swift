import Foundation

public enum WhisperTokenizerError: LocalizedError, Equatable {
    case unreadableFile(URL)
    case missingSpecialToken(String)
    case unknownByteCharacter(Character)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let url): "The model's tokenizer “\(url.lastPathComponent)” could not be read from \(url.deletingLastPathComponent().path)."
        case .missingSpecialToken(let token): "The model's tokenizer has no \(token) token."
        case .unknownByteCharacter(let character): "The model's tokenizer has an unknown character: \(character)"
        }
    }
}
