import Foundation

/// Decodes Whisper tokens to text from a Hugging Face `tokenizer.json`, like
/// faster-whisper's `Tokenizer.decode`: tokens at or above `<|endoftext|>` are
/// dropped, the rest are turned back into bytes with the GPT-2 byte-level
/// mapping and decoded as UTF-8, invalid sequences becoming U+FFFD.
public struct WhisperTokenizer: Sendable {
    public let specialTokens: WhisperSpecialTokens
    public let vocabularySize: Int
    /// The single space token "Ġ", suppressed as the first token.
    public let spaceToken: Int
    /// The bytes of each regular token, indexed by id (all ids below `<|endoftext|>`).
    private let tokenBytes: [[UInt8]]

    private struct Document: Decodable {
        struct Model: Decodable {
            let vocab: [String: Int]
        }

        struct AddedToken: Decodable {
            let content: String
            let id: Int
        }

        let model: Model
        let addedTokens: [AddedToken]

        enum CodingKeys: String, CodingKey {
            case model
            case addedTokens = "added_tokens"
        }
    }

    public init(contentsOf url: URL) throws(WhisperTokenizerError) {
        guard let data = try? Data(contentsOf: url),
              let document = try? JSONDecoder().decode(Document.self, from: data) else {
            throw .unreadableFile(url)
        }
        let vocabulary = document.model.vocab
        var addedTokens: [String: Int] = [:]
        for entry in document.addedTokens {
            guard !entry.content.isEmpty,
                  addedTokens.updateValue(entry.id, forKey: entry.content) == nil else { throw .invalidVocabulary }
        }

        let specialTokens = try WhisperSpecialTokens(addedTokens: addedTokens)
        // Never size a buffer from an unchecked ID. The regular tokens fill
        // [0, EOT), followed by a dense suffix of special tokens and timestamps.
        let regularCount = specialTokens.endOfText
        guard regularCount <= vocabulary.count else { throw .invalidVocabulary }
        let vocabularySize = regularCount + addedTokens.count
        guard vocabularySize <= Int32.max,
              addedTokens.values.allSatisfy((regularCount..<vocabularySize).contains),
              Set(addedTokens.values).count == addedTokens.count else { throw .invalidVocabulary }

        let timestampBegin = specialTokens.timestampBegin
        guard timestampBegin < vocabularySize else { throw .missingSpecialToken("<|0.00|>") }
        for id in timestampBegin..<vocabularySize {
            let time = Double(id - timestampBegin) * TimestampSegmenter.timePrecision
            guard addedTokens[String(format: "<|%.2f|>", time)] == id else { throw .invalidTimestamps }
        }
        guard let spaceToken = vocabulary["Ġ"] else {
            throw .missingSpecialToken("Ġ")
        }
        let unicodeToByte = ByteLevelAlphabet.unicodeToByte
        var tokenBytes = [[UInt8]](repeating: [], count: regularCount)
        // The standard vocabulary has an empty token just before EOT.
        // Its empty byte array must not be mistaken for an unassigned ID.
        var assigned = [Bool](repeating: false, count: regularCount)
        for (token, id) in vocabulary {
            // ChickenRice also lists EOT in model.vocab. Only an identical
            // token/ID pair may occur in both sections.
            if let addedID = addedTokens[token] {
                guard id == addedID else { throw .invalidVocabulary }
                continue
            }
            guard tokenBytes.indices.contains(id), !assigned[id] else {
                throw .invalidVocabulary
            }
            assigned[id] = true
            var bytes: [UInt8] = []
            for character in token {
                guard let byte = unicodeToByte[character] else {
                    throw .unknownByteCharacter(character)
                }
                bytes.append(byte)
            }
            tokenBytes[id] = bytes
        }
        guard spaceToken < regularCount, !assigned.contains(false) else { throw .invalidVocabulary }

        self.specialTokens = specialTokens
        self.spaceToken = spaceToken
        self.vocabularySize = vocabularySize
        self.tokenBytes = tokenBytes
    }

    public func decode(_ tokens: [Int]) -> String {
        let bytes = tokens.lazy
            .filter { $0 >= 0 && $0 < specialTokens.endOfText }
            .flatMap { tokenBytes[$0] }
        return String(decoding: Array(bytes), as: UTF8.self)
    }
}

/// GPT-2's reversible byte <-> printable character table used by Whisper's vocabulary.
enum ByteLevelAlphabet {
    static let unicodeToByte: [Character: UInt8] = {
        let printable = Array(0x21...0x7E) + Array(0xA1...0xAC) + Array(0xAE...0xFF)
        var table: [Character: UInt8] = [:]
        var nextUnprintable = 0
        for byte in 0...255 {
            let scalarValue: Int
            if printable.contains(byte) {
                scalarValue = byte
            } else {
                scalarValue = 256 + nextUnprintable
                nextUnprintable += 1
            }
            if let scalar = Unicode.Scalar(scalarValue) {
                table[Character(scalar)] = UInt8(byte)
            }
        }
        return table
    }()
}
