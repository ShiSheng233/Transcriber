import Foundation

/// A FIFO concurrency budget shared across files. Each pipeline has its
/// own chunk budget. The queue uses another one for interactive and batch
/// translation, so opening an editor cannot multiply the request count.
package actor PipelineSlots {
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    package init(count: Int) {
        available = max(1, count)
    }

    package nonisolated func run<Result: Sendable>(_ work: () async throws -> Result) async throws -> Result {
        try await acquire()
        do {
            // A release may have handed us the slot just before cancellation.
            try Task.checkCancellation()
            let result = try await work()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if available > 0 {
            available -= 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters.append((id, continuation))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
    }

    private func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
