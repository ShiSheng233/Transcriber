import Foundation

/// One scheduler owns the encoder and the decoder. While either is running,
/// callers can still join the next batch. Only start the gather timeout once
/// the GPU is available, so a long encode cannot exhaust the next batch's wait.
final class BatchingCoordinator: @unchecked Sendable {
    // The condition guards the scheduler and each ticket's result. Only the
    // caller holding the busy flag may touch the network or the KV cache.
    private final class Ticket {
        let request: DecoderSlotBatch.StepRequest
        var result: [Float]?

        init(_ request: DecoderSlotBatch.StepRequest) {
            self.request = request
        }
    }

    private let condition = NSCondition()
    private let gatherTimeout: TimeInterval
    private let step: ([DecoderSlotBatch.StepRequest]) -> [[Float]]
    private var activeSessionCount = 0
    private var waitingEncoders = 0
    private var busy = false
    private var pending: [Ticket] = []
    private var deadline: Date?

    init(gatherTimeout: TimeInterval = 0.002, step: @escaping ([DecoderSlotBatch.StepRequest]) -> [[Float]]) {
        self.gatherTimeout = gatherTimeout
        self.step = step
    }

    /// Each encoder already holds a slot, so at most three other windows can
    /// be ahead of a pending decoder. Let them join its first forward pass.
    func encode(_ work: () throws -> Void) throws {
        condition.lock()
        waitingEncoders += 1
        while busy { condition.wait() }
        waitingEncoders -= 1
        busy = true
        condition.unlock()

        let result = Result {
            try Task.checkCancellation()
            try work()
        }
        condition.withLock {
            if case .success = result { activeSessionCount += 1 }
            busy = false
            deadline = nil
            condition.broadcast()
        }
        try result.get()
    }

    func sessionEnded() {
        condition.withLock {
            activeSessionCount -= 1
            condition.broadcast()
        }
    }

    func logits(for request: DecoderSlotBatch.StepRequest) -> [Float] {
        let ticket = Ticket(request)
        condition.lock()
        defer { condition.unlock() }
        pending.append(ticket)
        while true {
            if let result = ticket.result { return result }
            if busy || waitingEncoders > 0 {
                condition.wait()
                continue
            }
            if pending.count < activeSessionCount {
                let until = deadline ?? Date().addingTimeInterval(gatherTimeout)
                if Date() < until {
                    deadline = until
                    condition.wait(until: until)
                    continue
                }
            }
            runStep()
        }
    }

    /// Called with the condition locked and the device free. The last
    /// arriving caller can run the batch without waking a separate worker.
    private func runStep() {
        let tickets = pending
        pending = []
        busy = true
        deadline = nil
        condition.unlock()

        let results = step(tickets.map(\.request))

        condition.lock()
        for (ticket, logits) in zip(tickets, results) { ticket.result = logits }
        busy = false
        condition.broadcast()
    }
}
