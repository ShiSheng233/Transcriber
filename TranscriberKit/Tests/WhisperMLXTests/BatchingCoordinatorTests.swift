import Dispatch
import Foundation
import Synchronization
import Testing
@testable import WhisperMLX

@Suite(.timeLimit(.minutes(1)))
struct BatchingCoordinatorTests {
    @Test func arrivalsDuringAnEncodeUseOneStepAndKeepTheirOwnLogits() async throws {
        let batches = Mutex<[[Int]]>([])
        let coordinator = BatchingCoordinator(gatherTimeout: 0.05) { requests in
            batches.withLock { $0.append(requests.map(\.slot)) }
            return requests.map { [Float($0.token)] }
        }
        try coordinator.encode {}
        try coordinator.encode {}
        let (events, sender) = AsyncStream<String>.makeStream()
        var iterator = events.makeAsyncIterator()
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try coordinator.encode {
                    sender.yield("encoding")
                    _ = release.wait(timeout: .now() + 5)
                }
            } catch { Issue.record(error) }
            coordinator.sessionEnded()
            sender.yield("encoded")
        }
        #expect(await iterator.next() == "encoding")
        for slot in 0..<2 {
            DispatchQueue.global().async {
                sender.yield("started")
                let result = coordinator.logits(for: .init(slot: slot, token: 10 + slot, position: 0))
                #expect(result == [Float(10 + slot)])
                coordinator.sessionEnded()
                sender.yield("done")
            }
        }
        #expect(await iterator.next() == "started")
        #expect(await iterator.next() == "started")
        try await Task.sleep(for: .milliseconds(65))
        #expect(batches.withLock { $0.isEmpty })
        release.signal()
        var finished: [String] = []
        for _ in 0..<3 { finished.append(try #require(await iterator.next())) }
        #expect(finished.sorted() == ["done", "done", "encoded"])
        #expect(batches.withLock { $0.map { $0.sorted() } } == [[0, 1]])
    }

    @Test func failedEncodeDoesNotBlockTheRemainingSession() throws {
        let coordinator = BatchingCoordinator(gatherTimeout: 0) { requests in
            requests.map { [Float($0.position)] }
        }
        try coordinator.encode {}
        #expect(throws: CancellationError.self) {
            try coordinator.encode { throw CancellationError() }
        }
        #expect(coordinator.logits(for: .init(slot: 0, token: 2, position: 1)) == [1])
        coordinator.sessionEnded()
    }
}
