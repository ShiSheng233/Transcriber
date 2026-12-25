/// A video track's frames, for timing lines to the picture as Aegisub does:
/// when each frame appears and which frames are keyframes. Times count from
/// the start of the file, the timeline a player shows subtitles on.
///
/// A line is on screen for the frames shown at or after its start and before
/// its end (Aegisub's `agi::vfr::START` and `END`), so "the frame a start
/// shows on" is the first frame at or after it.
public struct VideoFrames: Hashable, Sendable {
    /// When each frame appears, ascending and without repeats: the frames'
    /// own timestamps, so a variable frame rate needs nothing special.
    public let frameTimes: [AudioTime]
    /// Indices into `frameTimes`, ascending.
    public let keyframes: [Int]
    /// Beyond either edge the spacing is sampleSpan / (frameCount - 1).
    /// Keep the ratio exact. Extrapolating a representable subtitle time
    /// can put the next frame just outside the range of an Int.
    private let sampleSpan: Int128

    /// Boundaries are placed on the coarsest of these grids that has a point
    /// between the two frames: ASS and LRC write centiseconds, SRT and VTT
    /// milliseconds, and every format truncates, so a time on the grid is
    /// written exactly and still lands on the frame meant.
    private static let boundaryGrids = [AudioTime(milliseconds: 10), AudioTime(milliseconds: 1)]

    /// Sorts the timestamps and drops repeats; a keyframe time that is not a
    /// frame time is ignored. `nil` for fewer than two frames: a still
    /// picture, such as an audio file's cover art, has no frame rate.
    public init?(frameTimes: [AudioTime], keyframeTimes: [AudioTime]) {
        var sorted: [AudioTime] = []
        for time in frameTimes.sorted() where time != sorted.last {
            sorted.append(time)
        }
        guard let first = sorted.first, let last = sorted.last, sorted.count >= 2 else {
            return nil
        }
        self.frameTimes = sorted
        sampleSpan = Int128(last.samples) - Int128(first.samples)
        let indices = Set(keyframeTimes).compactMap { time -> Int? in
            let index = Self.firstIndex(atOrAfter: time, in: sorted)
            return index < sorted.count && sorted[index] == time ? index : nil
        }
        keyframes = indices.sorted()
    }

    public var frameCount: Int {
        frameTimes.count
    }

    public var keyframeTimes: [AudioTime] {
        keyframes.map { frameTimes[$0] }
    }

    /// When frame `index` appears; past either end, the frames go on at the
    /// average rate (as Aegisub extrapolates).
    public func time(ofFrame index: Int) -> AudioTime {
        if frameTimes.indices.contains(index) {
            return frameTimes[index]
        }
        let (edge, offset) = index < 0 ? (frameTimes[0], index) : (frameTimes[frameCount - 1], index - (frameCount - 1))
        let intervals = Int128(frameCount - 1)
        let half = intervals / 2
        let samples = (Int128(offset) * sampleSpan + (offset < 0 ? -half : half)) / intervals
        return AudioTime(samples: Int(clamping: Int128(edge.samples) + samples))
    }

    /// The `AudioTime` of a frame appearing at `seconds`: the nearest sample,
    /// with halves rounded up so a frame never starts half a sample or more
    /// after its time. The tolerance, in samples, keeps floating-point noise
    /// from rounding a half down.
    public static func time(ofFrameAppearingAt seconds: Double) -> AudioTime {
        let tolerance = 0.000_001
        return AudioTime(samples: Int((seconds * Double(AudioTime.sampleRate) + 0.5 + tolerance).rounded(.down)))
    }

    /// Aegisub `FrameAtTime(time, START)`: the first frame shown at or after
    /// `time`, the one a line starting then appears on.
    public func firstFrame(shownFrom time: AudioTime) -> Int {
        let index = Self.firstIndex(atOrAfter: time, in: frameTimes)
        guard index == 0 || index == frameCount else {
            return index
        }
        // Truncating the inverse ratio is at most one frame off: adjacent
        // frames are separated by at least one sample, even after rounding.
        let edge = index == 0 ? 0 : frameCount - 1
        let distance = Int128(time.samples) - Int128(frameTimes[edge].samples)
        let frame = Int(clamping: Int128(edge) + distance * Int128(frameCount - 1) / sampleSpan)
        if frame > Int.min, self.time(ofFrame: frame - 1) >= time {
            return frame - 1
        }
        if frame < Int.max, self.time(ofFrame: frame) < time {
            return frame + 1
        }
        return frame
    }

    /// Aegisub `FrameAtTime(time, END)`: the last frame shown before `time`,
    /// the last one a line ending then is on.
    public func lastFrame(shownBefore time: AudioTime) -> Int {
        Int(clamping: Int128(firstFrame(shownFrom: time)) - 1)
    }

    /// Aegisub `FrameAtTime(time, EXACT)`: the frame on screen at `time`,
    /// the last one that has appeared by then. Stays within the video: the
    /// first frame before it starts, the last one after it ends.
    public func frame(shownAt time: AudioTime) -> Int {
        let index = Self.firstIndex(atOrAfter: time, in: frameTimes)
        if index < frameCount, frameTimes[index] == time {
            return index
        }
        return max(index - 1, 0)
    }

    /// The first keyframe later than `frame`; `nil` when there is none.
    public func keyframe(after frame: Int) -> Int? {
        keyframes.first { $0 > frame }
    }

    /// The last keyframe earlier than `frame`; `nil` when there is none.
    public func keyframe(before frame: Int) -> Int? {
        keyframes.last { $0 < frame }
    }

    /// Aegisub `TimeAtFrame(frame, START)`: a start that shows first on
    /// `frame`, halfway from the frame before (on a grid a format writes
    /// exactly), so a player's rounding cannot move it a frame.
    public func startTime(ofFrame index: Int) -> AudioTime {
        let current = time(ofFrame: index)
        guard current > .zero else { return .zero }
        let previous = time(ofFrame: index - 1)
        let middle = max(0, (Int128(previous.samples) + Int128(current.samples)) / 2)
        for grid in Self.boundaryGrids {
            let step = Int128(grid.samples)
            let boundary = (middle + step / 2) / step * step
            if boundary > previous.samples, boundary <= current.samples {
                return AudioTime(samples: Int(boundary))
            }
        }
        // With consecutive sample timestamps the midpoint rounds down to
        // the previous frame. Only the current sample is in (previous, current].
        return middle > previous.samples ? AudioTime(samples: Int(middle)) : current
    }

    /// Aegisub `TimeAtFrame(frame, END)`: an end whose last frame is `frame`.
    public func endTime(ofFrame index: Int) -> AudioTime {
        startTime(ofFrame: Int(clamping: Int128(index) + 1))
    }

    /// A start or end at `time` moved onto the frame boundary that keeps it
    /// on the same frames: the boundary before the first frame shown at or
    /// after it. Aligning twice changes nothing.
    public func alignedTime(_ time: AudioTime) -> AudioTime {
        startTime(ofFrame: firstFrame(shownFrom: time))
    }

    /// Aegisub's `get_closest_kf`: the keyframe nearest `frame`, the earlier
    /// on a tie, counting the last frame as one (as Aegisub's timing
    /// post-processor does, so ends can snap to the end of the video).
    public func closestKeyframe(to frame: Int) -> Int {
        let candidates = keyframes.last == frameCount - 1 ? keyframes : keyframes + [frameCount - 1]
        var low = 0
        var high = candidates.count
        while low < high {
            let middle = (low + high) / 2
            if candidates[middle] <= frame { low = middle + 1 } else { high = middle }
        }
        // candidates[low] is the first keyframe after `frame`.
        guard low < candidates.count else {
            return candidates[candidates.count - 1]
        }
        return low == 0 || candidates[low] - frame < frame - candidates[low - 1] ? candidates[low] : candidates[low - 1]
    }

    private static func firstIndex(atOrAfter time: AudioTime, in times: [AudioTime]) -> Int {
        var low = 0
        var high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
