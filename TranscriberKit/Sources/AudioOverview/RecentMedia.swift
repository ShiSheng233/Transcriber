import MediaDecoding

/// A small, bounded cache of analysis results. Files with no stable
/// identity (for instance, streams) are never remembered.
struct RecentMedia<Value> {
    private let capacity: Int
    private var values: [MediaFileVersion: Value] = [:]
    private var recent: [MediaFileVersion] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func value(for version: MediaFileVersion?) -> Value? {
        guard let version, let value = values[version] else { return nil }
        touch(version)
        return value
    }

    mutating func remember(_ value: Value, for version: MediaFileVersion?) {
        guard let version else { return }
        values[version] = value
        touch(version)
        if recent.count > capacity {
            values[recent.removeFirst()] = nil
        }
    }

    private mutating func touch(_ version: MediaFileVersion) {
        recent.removeAll { $0 == version }
        recent.append(version)
    }
}
