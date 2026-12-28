import Testing
@testable import JobQueue

struct QwenGroupDecodingTests {
    private static let loop = "そうです。そうです。そうです。そうです。そうです。"

    @Test(arguments: ["今日は天気がいいですね。", "はい、はい、分かりました。", "待って待って待って待って、危ない！", ""])
    func nonLoopingTextIsKeptWithoutRetry(_ text: String) throws {
        var penalties: [Float] = []
        let result = try QwenGroupDecoding.transcribe(dropsRepetitionLoops: true) { penalty in
            penalties.append(penalty)
            return text
        }

        #expect(result == text)
        #expect(penalties == [1])
    }

    @Test(arguments: [false, true])
    func aRetryThatEscapesTheLoopIsKept(_ dropsRepetitionLoops: Bool) throws {
        let recovered = "そうです。明日の朝に会いましょう。"
        var penalties: [Float] = []
        let result = try QwenGroupDecoding.transcribe(dropsRepetitionLoops: dropsRepetitionLoops) { penalty in
            penalties.append(penalty)
            return penalty == 1 ? Self.loop : recovered
        }

        #expect(result == recovered)
        #expect(penalties == [1, 1.1])
    }

    @Test(arguments: [false, true])
    func aRetryThatStillLoopsIsDroppedOnlyWhenEnabled(_ dropsRepetitionLoops: Bool) throws {
        let retry = String(repeating: "聞こえる？", count: 6) + "聞こ"
        var penalties: [Float] = []
        let result = try QwenGroupDecoding.transcribe(dropsRepetitionLoops: dropsRepetitionLoops) { penalty in
            penalties.append(penalty)
            return penalty == 1 ? Self.loop : retry
        }

        #expect(result == (dropsRepetitionLoops ? nil : retry))
        #expect(penalties == [1, 1.1])
    }

    @Test func cancellationAfterTheFirstPassPreventsRetry() async {
        await Task {
            var penalties: [Float] = []
            #expect(throws: CancellationError.self) {
                try QwenGroupDecoding.transcribe(dropsRepetitionLoops: true) { penalty in
                    penalties.append(penalty)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return Self.loop
                }
            }
            #expect(penalties == [1])
        }.value
    }
}
