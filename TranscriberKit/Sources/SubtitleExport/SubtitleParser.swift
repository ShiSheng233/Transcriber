import Foundation
import TranscriberCore

public enum SubtitleParserError: LocalizedError, Equatable {
    case unsupportedFormat(String)
    case unreadable
    case noCues
    case timeOutOfRange

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let fileExtension): "Subtitles of type .\(fileExtension) cannot be read; use SRT or VTT."
        case .unreadable: "The subtitle file is not UTF-8 or UTF-16 text."
        case .noCues: "The subtitle file contains no subtitles."
        case .timeOutOfRange: "The subtitle file contains times beyond the editor limit of \(AudioTime.maximumSubtitleTime.milliseconds / 3_600_000) hours."
        }
    }
}

/// Reads SRT and WebVTT files into timed lines, for translating existing
/// subtitles. Cue numbers, VTT headers, notes and cue settings are skipped;
/// a cue's lines are kept joined by "\n".
public enum SubtitleParser {
    public static let fileExtensions: Set<String> = ["srt", "vtt"]

    public static func parse(fileAt url: URL) throws -> [TimedText] {
        let fileExtension = url.pathExtension.lowercased()
        guard fileExtensions.contains(fileExtension) else {
            throw SubtitleParserError.unsupportedFormat(fileExtension)
        }
        let text = try readText(fileAt: url)
        // Reject oversized files as a whole so saving cannot silently drop a cue.
        let cues = try parse(text) { try timing($0, limit: .maximumSubtitleTime) }
        guard !cues.isEmpty else {
            throw SubtitleParserError.noCues
        }
        return cues
    }

    public static func readText(fileAt url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: encoding(of: data)) else {
            throw SubtitleParserError.unreadable
        }
        return text
    }

    private static func encoding(of data: Data) -> String.Encoding {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return .utf16
        }
        if data.starts(with: "W\0E\0B\0V\0T\0T\0".utf8) { return .utf16LittleEndian }
        if data.starts(with: "\0W\0E\0B\0V\0T\0T".utf8) { return .utf16BigEndian }
        // Without a BOM, UTF-16 containing ASCII can decode as UTF-8 with
        // embedded NULs. The low bytes of --> identify the byte order.
        if let arrow = data.range(of: Data("-\0-\0>".utf8)) {
            return arrow.lowerBound.isMultiple(of: 2) ? .utf16LittleEndian : .utf16BigEndian
        }
        return .utf8
    }

    /// SRT and VTT share the cue shape: an optional identifier line, a
    /// "start --> end" line, then text up to a blank line.
    public static func parse(_ text: String) -> [TimedText] {
        // In-memory parsing is best effort over the full AudioTime range.
        parse(text) { try? timing($0, limit: AudioTime(samples: .max)) }
    }

    static func webVTTDocument(in text: String) -> WebVTTDocument? {
        WebVTTDocument(lines: lines(in: text)) { try? timing($0, limit: AudioTime(samples: .max)) }
    }

    private static func lines(in text: String) -> [String] {
        text.drop(while: { $0 == "\u{FEFF}" })
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    private static func parse(_ text: String, timing: (String) throws -> (AudioTime, AudioTime)?) rethrows -> [TimedText] {
        let lines = lines(in: text)
        if let document = try WebVTTDocument(lines: lines, timing: timing) {
            return document.cues.map(\.segment).sorted { $0.start < $1.start }
        }
        var cues: [TimedText] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard let (start, end) = try timing(line) else {
                index += 1
                continue
            }
            index += 1
            var textLines: [String] = []
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                textLines.append(lines[index])
                index += 1
            }
            let cueText = textLines.joined(separator: "\n")
            if !cueText.isEmpty, end > start {
                cues.append(TimedText(start: start, end: end, text: cueText))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// "00:01:02,500 --> 00:01:04,000" (SRT) or "01:02.500 --> 01:04.000 align:start" (VTT).
    private static func timing(_ line: String, limit: AudioTime) throws(SubtitleParserError) -> (AudioTime, AudioTime)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2,
              let start = try time(parts[0].trimmingCharacters(in: .whitespaces), limit: limit),
              let endText = parts[1].split(maxSplits: 1, whereSeparator: \.isWhitespace).first,
              let end = try time(String(endText), limit: limit) else {
            return nil
        }
        return (start, end)
    }

    /// "hh:mm:ss,mmm", "hh:mm:ss.mmm" or "mm:ss.mmm".
    private static func time(_ text: String, limit: AudioTime) throws(SubtitleParserError) -> AudioTime? {
        // Restrict each field before conversion. Double also accepts signs,
        // exponents, infinities and NaN, which can trap when converted to Int.
        let millisecondsPerHour = 3_600_000
        guard let fields = text.wholeMatch(of: /(?:([0-9]+):)?([0-9]{1,2}):([0-9]{1,2})(?:[.,]([0-9]+))?/),
              let minutes = Int(fields.2), minutes < 60,
              let seconds = Int(fields.3), seconds < 60 else {
            return nil
        }
        guard let hours = Int(fields.1 ?? "0"), hours <= limit.milliseconds / millisecondsPerHour else {
            throw .timeOutOfRange
        }
        var milliseconds = hours * millisecondsPerHour + (minutes * 60 + seconds) * 1_000
        if let fraction = fields.4 {
            // Keep accepting short fractions and round finer times to the nearest millisecond.
            var digits = fraction.utf8.makeIterator()
            for place in [100, 10, 1] {
                guard let digit = digits.next() else { break }
                milliseconds += Int(digit - UInt8(ascii: "0")) * place
            }
            if let next = digits.next(), next >= UInt8(ascii: "5") {
                milliseconds += 1
            }
        }
        guard milliseconds <= limit.milliseconds else { throw .timeOutOfRange }
        return AudioTime(milliseconds: milliseconds)
    }
}
