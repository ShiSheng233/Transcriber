import Foundation

public enum WhisperModelError: Error, Equatable {
    case fileNotFound(URL)
    case loadFailed(URL)
}
