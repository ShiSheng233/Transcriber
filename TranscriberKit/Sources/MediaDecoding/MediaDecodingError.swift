import Foundation

public enum MediaDecodingError: LocalizedError, Equatable {
    case openFailed(URL, FFmpegError)
    case noAudioStream(URL)
    case decoderUnavailable(codecName: String)
    case decoderSetupFailed(FFmpegError)
    case resamplerSetupFailed(FFmpegError)
    case unsafeAudioTimestamp
    case decodingFailed(FFmpegError)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let url, let error): "“\(url.lastPathComponent)” could not be opened; it may be damaged or not a media file (\(error))."
        case .noAudioStream(let url): "“\(url.lastPathComponent)” has no audio to transcribe."
        case .decoderUnavailable(let codecName): "The audio format \(codecName) is not supported."
        case .unsafeAudioTimestamp: "The audio timeline contains a timestamp discontinuity too large to decode safely."
        case .decoderSetupFailed(let error), .resamplerSetupFailed(let error), .decodingFailed(let error): "The audio could not be read (\(error))."
        }
    }
}
