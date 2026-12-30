/// Some chat servers put their draft, including example replies, in the same
/// content stream as the answer. Keep a possible tag across deltas and ignore
/// an unfinished reasoning block through the end of the reply.
struct ReasoningFilter {
    private static let opening = "<think>"
    private static let closing = "</think>"

    private var pending = ""
    private var thinking = false
    private var objectDepth = 0
    private var quoted = false
    private var escaped = false

    /// A partial tag outside reasoning is ordinary text at EOF.
    var remainder: String { thinking ? "" : pending }

    mutating func append(_ fragment: String) -> String {
        var visible = ""
        for scalar in fragment.unicodeScalars {
            // Literal tags in subtitle text are dialogue, even across escapes.
            if quoted {
                visible.unicodeScalars.append(scalar)
                if escaped { escaped = false }
                else if scalar == "\\" { escaped = true }
                else if scalar == "\"" { quoted = false }
                continue
            }

            if !pending.isEmpty {
                let tag = thinking ? Self.closing : Self.opening
                let candidate = pending + String(scalar)
                let lower = candidate.lowercased()
                if lower == tag {
                    thinking.toggle()
                    pending = ""
                    continue
                }
                if tag.hasPrefix(lower) {
                    pending = candidate
                    continue
                }
                // The new character may itself start another tag or a JSON string.
                visible += remainder
                pending = ""
            }
            if scalar == "<" {
                pending = "<"
                continue
            }
            guard !thinking else { continue }
            switch scalar {
            case "{": objectDepth += 1
            case "}" where objectDepth > 0: objectDepth -= 1
            case "\"" where objectDepth > 0: quoted = true
            default: break
            }
            visible.unicodeScalars.append(scalar)
        }
        return visible
    }
}
