import MLX

/// Query the same Metal device as MLX without loading a speech model.
package enum WhisperMLXRuntime {
    package static var device: String {
        let info = GPU.deviceInfo()
        return info.maxBufferSize > 0 ? "Metal (\(info.architecture))" : "Metal unavailable"
    }

    package static var recommendedWorkingSetBytes: Int? {
        GPU.maxRecommendedWorkingSetBytes()
    }
}
