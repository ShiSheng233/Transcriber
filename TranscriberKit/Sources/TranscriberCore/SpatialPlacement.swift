public struct SpatialPlacement: Hashable, Sendable, Codable {
    public enum EarChannel: String, Hashable, Sendable, Codable {
        case left, right, center, dual
    }

    public static let movementThreshold = 0.35

    public var startPan: Double
    public var endPan: Double
    public var earChannel: EarChannel

    public init(startPan: Double, endPan: Double, earChannel: EarChannel) {
        self.startPan = startPan
        self.endPan = endPan
        self.earChannel = earChannel
    }

    public var isMoving: Bool { abs(endPan - startPan) >= Self.movementThreshold }

    public func interpolatedPan(atProgress progress: Double) -> Double {
        let fraction = min(max(progress, 0), 1)
        return startPan + fraction * (endPan - startPan)
    }
}
