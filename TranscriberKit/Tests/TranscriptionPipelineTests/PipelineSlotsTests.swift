import Synchronization
import Testing
@testable import TranscriptionPipeline

struct PipelineSlotsTests {
    @Test func twoFilesCannotMultiplyTheChunkLimit() async throws {
        let slots = PipelineSlots(count: 2)
        let activity = Mutex((active: 0, peak: 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await slots.run {
                        activity.withLock {
                            $0.active += 1
                            $0.peak = max($0.peak, $0.active)
                        }
                        defer { activity.withLock { $0.active -= 1 } }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(activity.withLock { $0.peak } == 2)
        #expect(activity.withLock { $0.active } == 0)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAWaiterDoesNotBorrowOrLoseASlot() async throws {
        let slots = PipelineSlots(count: 1)
        try await slots.run {
            let waiter = Task {
                try await slots.run { Issue.record("A cancelled waiter ran") }
            }
            try await Task.sleep(for: .milliseconds(10))
            waiter.cancel()
            await #expect(throws: CancellationError.self) { try await waiter.value }
        }
        #expect(try await slots.run { true })
    }
}
