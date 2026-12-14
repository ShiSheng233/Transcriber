import Foundation

/// Reads complete objects from the top-level `lines` array. A chunk can end
/// anywhere, including in a quoted string or between two escape characters.
/// Only the final decoded reply is eligible for the cache and export.
struct SubtitleStream {
    private var depth = 0
    private var quoted = false
    private var escaped = false
    private var key = [UInt8]()
    private var inLines = false
    private var object = Data()
    private let decoder = JSONDecoder()

    mutating func append(_ fragment: String, emit: (SubtitlePrompt.Reply.Line) -> Void) {
        for byte in fragment.utf8 {
            if !object.isEmpty { object.append(byte) }
            if quoted {
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { quoted = false }
                else if depth == 1 && key.count <= 5 { key.append(byte) }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                quoted = true
                if depth == 1 { key.removeAll(keepingCapacity: true) }
            case UInt8(ascii: "["):
                if depth == 1 { inLines = key.elementsEqual("lines".utf8) }
                depth += 1
            case UInt8(ascii: "{"):
                if inLines && depth == 2 { object.append(byte) }
                depth += 1
            case UInt8(ascii: "}"):
                depth -= 1
                if inLines && depth == 2 {
                    if let line = try? decoder.decode(SubtitlePrompt.Reply.Line.self, from: object) { emit(line) }
                    object.removeAll(keepingCapacity: true)
                }
            case UInt8(ascii: "]"):
                depth -= 1
                if depth == 1 { inLines = false }
            default: break
            }
        }
    }
}
