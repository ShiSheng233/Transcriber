import Dispatch
import Synchronization
import Testing
@testable import MediaDecoding

struct MediaReadSchedulerTests {
    @Test func groupsSlicesButKeepsSeparateDrivesIndependent() {
        #expect(MediaReadScheduler.driveKey("/dev/disk6s2") == "/dev/disk6")
        #expect(MediaReadScheduler.driveKey("/dev/disk6s1s1") == "/dev/disk6")
        #expect(MediaReadScheduler.driveKey("/dev/disk61s2") == "/dev/disk61")
        #expect(MediaReadScheduler.driveKey("//server/share") == "//server/share")
    }

    @Test(.timeLimit(.minutes(1))) func foregroundReadWaitsForActualWorkerExitAndPrecedesBackgroundScans() async throws {
        let scheduler = MediaReadScheduler()
        let active = MediaRead()
        let release = DispatchSemaphore(value: 0)
        let order = Mutex<[String]>([])
        let (events, sender) = AsyncStream<String>.makeStream()
        var iterator = events.makeAsyncIterator()
        scheduler.enqueue(.init(read: active, priority: .prefetch) {
            sender.yield("started")
            _ = release.wait(timeout: .now() + 5)
            order.withLock { $0.append("exited") }
        }, on: "A")
        #expect(await iterator.next() == "started")
        func enqueue(_ name: String, _ disk: String, _ priority: MediaRead.Priority) {
            scheduler.enqueue(.init(read: MediaRead(), priority: priority) {
                order.withLock { $0.append(name) }
                sender.yield(name)
            }, on: disk)
        }
        enqueue("frames", "A", .analysis)
        enqueue("selected", "A", .interactive)
        enqueue("other", "B", .current)
        #expect(await iterator.next() == "other")
        #expect(active.isCancelled)
        release.signal()
        #expect(await iterator.next() == "selected")
        #expect(await iterator.next() == "frames")
        #expect(order.withLock { $0 } == ["other", "exited", "selected", "frames"])
    }
}
