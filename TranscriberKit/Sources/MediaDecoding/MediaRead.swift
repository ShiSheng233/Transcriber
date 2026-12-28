import Darwin
import Dispatch
import libavformat
import Synchronization

package final class MediaRead: Sendable {
    private enum State {
        case pending
        case waiting(@Sendable () -> Void)
        case completed
        case cancelled
    }

    private static let workers = DispatchQueue(label: "MediaRead", qos: .utility, attributes: .concurrent)
    private let state = Mutex<State>(.pending)

    package init() {}

    /// FFmpeg can poll for cancellation, but cannot interrupt a syscall already
    /// stuck in the kernel. Only the worker owns the input and closes it; the
    /// cancelled caller can leave without waiting for the worker to return.
    package static func run<Value: Sendable>(
        _ operation: @escaping @Sendable (MediaRead) throws -> Value
    ) async throws -> Value {
        let read = MediaRead()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                let shouldStart = read.state.withLock { state in
                    if case .cancelled = state { return false }
                    state = .waiting { continuation.resume(throwing: CancellationError()) }
                    return true
                }
                guard shouldStart else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                workers.async {
                    let result = Result {
                        try read.checkCancellation()
                        return try operation(read)
                    }
                    let shouldResume = read.state.withLock { state in
                        guard case .waiting = state else { return false }
                        state = .completed
                        return true
                    }
                    if shouldResume { continuation.resume(with: result) }
                }
            }
        } onCancel: {
            let resume = read.state.withLock { state -> (@Sendable () -> Void)? in
                let previous = state
                state = .cancelled
                if case .waiting(let resume) = previous { return resume }
                return nil
            }
            resume?()
        }
        try Task.checkCancellation()
        return value
    }

    private var isCancelled: Bool {
        Task.isCancelled || state.withLock {
            if case .cancelled = $0 { return true }
            return false
        }
    }

    package func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }

    func openInput(path: String) -> (status: Int32, context: UnsafeMutablePointer<AVFormatContext>?) {
        guard let context = avformat_alloc_context() else { return (-ENOMEM, nil) }
        context.pointee.interrupt_callback = AVIOInterruptCB(callback: { opaque in
            guard let opaque else { return 0 }
            return Unmanaged<MediaRead>.fromOpaque(opaque).takeUnretainedValue().isCancelled ? 1 : 0
        }, opaque: Unmanaged.passUnretained(self).toOpaque())
        var input: UnsafeMutablePointer<AVFormatContext>? = context
        let status = avformat_open_input(&input, path, nil, nil)
        return (status, input)
    }
}
