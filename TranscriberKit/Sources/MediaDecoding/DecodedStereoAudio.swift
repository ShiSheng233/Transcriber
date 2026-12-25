public struct DecodedStereoAudio: Sendable {
    public let left: [Float]
    public let right: [Float]
    public let isStereo: Bool
}
