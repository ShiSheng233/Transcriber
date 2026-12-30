import Foundation

/// A fresh identity for both the queue and the preview caches. In particular,
/// replacing a file can preserve its path, size and modification date.
package struct MediaFileVersion: Hashable, Sendable {
    package let identity: String

    package init?(of url: URL) {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let volume = (attributes[.systemNumber] as? NSNumber)?.stringValue ?? ""
        let file = (attributes[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
        identity = [path, volume, file, size.stringValue, String(modified.timeIntervalSinceReferenceDate)].joined(separator: "\n")
    }
}
