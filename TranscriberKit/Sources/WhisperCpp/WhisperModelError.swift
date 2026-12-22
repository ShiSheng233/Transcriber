import Foundation

public enum WhisperModelError: LocalizedError, Equatable {
    case fileNotFound(URL)
    case loadFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url): "The model file “\(url.lastPathComponent)” was not found in \(url.deletingLastPathComponent().path)."
        case .loadFailed(let url): "The model file “\(url.lastPathComponent)” could not be loaded; it may be damaged or there is not enough memory."
        }
    }
}
