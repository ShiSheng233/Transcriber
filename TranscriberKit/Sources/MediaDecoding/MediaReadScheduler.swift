import Darwin
import Dispatch
import Foundation
import Synchronization

/// Avoid competing large scans on external disks. The caller may return on
/// cancellation, but the drive belongs to the worker until its syscall exits.
final class MediaReadScheduler: Sendable {
    struct Request: Sendable {
        let read: MediaRead
        let priority: MediaRead.Priority
        let work: @Sendable () -> Void
    }

    private struct Lane {
        var active: Request
        var pending: [Request] = []
    }

    private let lanes = Mutex<[String: Lane]>([:])
    private let workers = DispatchQueue(label: "MediaRead", qos: .utility, attributes: .concurrent)

    /// Local disk slices share one physical drive. For a virtual device or
    /// network mount, use the mounted source as the best available grouping.
    /// Query metadata on a worker: a disconnected volume can block here too.
    static func lane(for url: URL) -> String? {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return nil }
        guard (info.f_flags & UInt32(MNT_LOCAL)) == 0 ||
                (try? url.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal) != true else { return nil }
        let source = withUnsafeBytes(of: &info.f_mntfromname) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return driveKey(source)
    }

    static func driveKey(_ source: String) -> String {
        let prefix = "/dev/disk"
        guard source.hasPrefix(prefix) else { return source }
        let disk = source.dropFirst(prefix.count).prefix(while: \.isNumber)
        return disk.isEmpty ? source : prefix + disk
    }

    func submit(_ request: Request, for url: URL?) {
        workers.async {
            guard !request.read.isCancelled else { return }
            guard let url, let key = Self.lane(for: url) else {
                request.work()
                return
            }
            self.enqueue(request, on: key)
        }
    }

    func enqueue(_ request: Request, on key: String) {
        let shouldStart = lanes.withLock { lanes in
            guard !request.read.isCancelled else { return false }
            guard let active = lanes[key]?.active else {
                lanes[key] = Lane(active: request)
                return true
            }
            if request.priority == .interactive, active.priority == .prefetch {
                active.read.interruptPrefetch()
            }
            lanes[key]?.pending.append(request)
            return false
        }
        if shouldStart { start(request, on: key) }
    }

    func removeWaiting(_ read: MediaRead) {
        lanes.withLock { lanes in
            for key in lanes.keys {
                lanes[key]?.pending.removeAll { $0.read === read }
            }
        }
    }

    private func start(_ request: Request, on key: String) {
        workers.async {
            request.work()
            let next = self.lanes.withLock { lanes -> Request? in
                guard var lane = lanes.removeValue(forKey: key),
                      let index = lane.pending.indices.min(by: {
                          lane.pending[$0].priority.rawValue < lane.pending[$1].priority.rawValue
                      }) else { return nil }
                lane.active = lane.pending.remove(at: index)
                lanes[key] = lane
                return lane.active
            }
            if let next { self.start(next, on: key) }
        }
    }
}
