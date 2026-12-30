import Foundation
import Testing
@testable import WhisperDecoding

/// Expected values come from faster-whisper's Tokenizer on each model's
/// tokenizer.json (Tools/parity/make_tokenizer_fixture.py).
struct WhisperTokenizerTests {
    /// A shortened Whisper vocabulary, including the empty byte token
    /// immediately before EOT and two positions in the timestamp suffix.
    private static let miniature = #"""
    {
      "model":{"vocab":{"Ġ":0,"A":1,"":2}},
      "added_tokens":[
        {"content":"<|endoftext|>","id":3},
        {"content":"<|startoftranscript|>","id":4},
        {"content":"<|ja|>","id":5},
        {"content":"<|translate|>","id":6},
        {"content":"<|transcribe|>","id":7},
        {"content":"<|startoflm|>","id":8},
        {"content":"<|startofprev|>","id":9},
        {"content":"<|nospeech|>","id":10},
        {"content":"<|notimestamps|>","id":11},
        {"content":"<|0.00|>","id":12},
        {"content":"<|0.02|>","id":13}
      ]
    }
    """#

    private func read(_ json: String) throws -> WhisperTokenizer {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(json.utf8).write(to: url)
        return try WhisperTokenizer(contentsOf: url)
    }

    @Test func acceptsTheSameEOTInBothSections() throws {
        let duplicate = Self.miniature.replacingOccurrences(of: #""A":1"#, with: #""A":1,"<|endoftext|>":3"#)
        for document in [Self.miniature, duplicate] {
            let tokenizer = try read(document)
            #expect(tokenizer.vocabularySize == 14)
            #expect(tokenizer.specialTokens.language("ja") == 5)
            #expect(tokenizer.decode([0, 1, 2, 3]) == " A")
        }
    }

    @Test func rejectsMalformedTokenIDsBeforeSizingOrIndexingBuffers() {
        let invalidEntries = [
            (#""A":1"#, #""A":-1"#),                       // negative regular ID
            (#""A":1"#, #""A":0"#),                        // duplicate regular ID
            (#""A":1"#, #""A":3"#),                        // exceeds regular vocabulary
            (#""A":1,"#, ""),                              // missing regular ID
            (#""A":1"#, #""A":true"#),                     // JSON booleans are not IDs
            (#""A":1"#, #""A":1,"<|endoftext|>":2"#),     // conflicting EOT
            (#""id":3"#, #""id":-1"#),
            (#""id":3"#, "\"id\":\(Int.max)"),
            (#""id":4"#, #""id":7"#),                      // reversed language range
            (#""id":5"#, #""id":6"#),                      // duplicate special ID
            (#""id":5"#, #""id":-1"#),
            (#""id":10"#, #""id":11"#),                    // conflicting suppression IDs
            (#""id":11"#, "\"id\":\(Int.max)"),             // timestampBegin overflow
            (#""id":13"#, "\"id\":\(Int.max)"),             // vocabularySize overflow
            ("<|ja|>", "<|translate|>"),                   // repeated name
            ("<|startofprev|>", "<|other|>"),              // missing required token
            ("<|0.00|>", "<|0.04|>"),                      // invalid first timestamp
            ("<|0.02|>", "<|0.06|>"),                      // gap in timestamps
        ]
        for (original, replacement) in invalidEntries {
            let json = Self.miniature.replacingOccurrences(of: original, with: replacement)
            #expect(throws: WhisperTokenizerError.self) { try read(json) }
        }
    }

    @Test(arguments: try TokenizerFixture.load().models)
    func specialTokensMatchFasterWhisper(_ model: TokenizerFixture.Model) throws {
        let tokens = try Self.tokenizer(for: model).specialTokens
        let expected = model.specials
        #expect(tokens.startOfTranscript == expected.sot)
        #expect(tokens.endOfText == expected.eot)
        #expect(tokens.language("ja") == expected.japanese)
        #expect(tokens.translate == expected.translate)
        #expect(tokens.transcribe == expected.transcribe)
        #expect(tokens.startOfPrevious == expected.sotPrev)
        #expect(tokens.startOfLanguageModel == expected.sotLm)
        #expect(tokens.noSpeech == expected.noSpeech)
        #expect(tokens.noTimestamps == expected.noTimestamps)
        #expect(tokens.timestampBegin == expected.timestampBegin)
    }

    @Test(arguments: try TokenizerFixture.load().models)
    func suppressedTokensMatchFasterWhisper(_ model: TokenizerFixture.Model) throws {
        let tokenizer = try Self.tokenizer(for: model)
        #expect(SuppressedTokens.nonSpeech == model.nonSpeechTokens)
        #expect(SuppressedTokens.fasterWhisperDefault(for: tokenizer.specialTokens) == model.suppressedTokens)
    }

    @Test(arguments: try TokenizerFixture.load().models)
    func decodesLikeTokenizers(_ model: TokenizerFixture.Model) throws {
        let tokenizer = try Self.tokenizer(for: model)
        for testCase in model.decodeCases {
            #expect(tokenizer.decode(testCase.tokens) == testCase.text, "\(testCase.tokens)")
        }
    }

    private static func tokenizer(for model: TokenizerFixture.Model) throws -> WhisperTokenizer {
        let url = try #require(Bundle.module.url(
            forResource: "\(model.name).tokenizer", withExtension: "json", subdirectory: "Fixtures"
        ))
        return try WhisperTokenizer(contentsOf: url)
    }
}

struct TokenizerFixture: Decodable {
    struct Model: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let specials: Specials
        let nonSpeechTokens: [Int]
        let suppressedTokens: [Int]
        let decodeCases: [DecodeCase]

        var testDescription: String { name }
    }

    struct Specials: Decodable, Sendable {
        let sot, eot, japanese, translate, transcribe, sotPrev, sotLm, noSpeech, noTimestamps, timestampBegin: Int
    }

    struct DecodeCase: Decodable, Sendable {
        let tokens: [Int]
        let text: String
    }

    let models: [Model]

    static func load() throws -> TokenizerFixture {
        let url = try #require(Bundle.module.url(forResource: "tokenizer-cases", withExtension: "json", subdirectory: "Fixtures"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(TokenizerFixture.self, from: Data(contentsOf: url))
    }
}
