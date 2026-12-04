import Foundation
import ApplicationServices

@main
struct ComposerCoordinationTests {
    static func main() {
        // A notification that precedes the actual sample does not invalidate it.
        var pending = ComposerEventBatch()
        pending.record(kAXMovedNotification, at: 13801.681)
        precondition(!pending.supersedes(sampledAt: 13801.7))
        precondition(pending.supersedes(sampledAt: 13801.552),
                     "A layout notification after the ring sample must prevent an old visible result")
        precondition(!pending.supersedes(sampledAt: 13801.681), "Use strict chronological ordering")
        var focusOnly = ComposerEventBatch()
        focusOnly.record(kAXFocusedUIElementChangedNotification, at: 20)
        precondition(!focusOnly.supersedes(sampledAt: 10), "Focus alone must not starve placement")
        for name in [kAXMovedNotification, kAXResizedNotification, kAXLayoutChangedNotification,
                     kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification] {
            var changes = ComposerEventBatch()
            changes.record(name, at: 20.0001)
            for i in 0..<30 { changes.record(kAXFocusedUIElementChangedNotification, at: 21 + Double(i)) }
            precondition(changes.supersedes(sampledAt: 20),
                         "Diagnostic truncation and later focus must not erase layout invalidation")
            precondition(!changes.supersedes(sampledAt: 20.0002), "Keep sub-millisecond precision")
        }
        pending = ComposerEventBatch()
        precondition(!pending.supersedes(sampledAt: 0), "A consumed batch cannot invalidate the next request")

        // Model the recorded unsubscribe blocking for an arbitrary duration.
        // Placement must complete while it is still held; this is an ordering
        // assertion, not a tight wall-clock performance threshold.
        let placement = DispatchQueue(label: "test.placement")
        let work = ComposerSubscriptionWork<Int>(placementQueue: placement)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let positioned = DispatchSemaphore(value: 0)
        let latest = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var delivered: [Int] = []
        func consume(_ value: Int) {
            lock.lock(); delivered.append(value); lock.unlock()
            if value == 1 { entered.signal(); release.wait() }
            if value == 3 { latest.signal() }
        }
        work.submit(1, consume: consume)
        precondition(entered.wait(timeout: .now() + 3) == .success)
        work.submit(2, consume: consume)
        work.submit(3, consume: consume)
        placement.async { positioned.signal() }
        let positionRan = positioned.wait(timeout: .now() + 2) == .success
        release.signal()
        precondition(positionRan, "A blocked obsolete subscription must not occupy the placement queue")
        precondition(latest.wait(timeout: .now() + 3) == .success)
        work.queue.async { finished.signal() }
        precondition(finished.wait(timeout: .now() + 3) == .success)
        lock.lock(); let values = delivered; lock.unlock()
        precondition(values == [1, 3], "Replace pending snapshots instead of replaying obsolete controls")
        work.submit(4) { value in
            precondition(value == 4)
            finished.signal()
        }
        precondition(finished.wait(timeout: .now() + 3) == .success,
                     "An idle subscription worker must accept later observations")
        print("Composer coordination tests passed")
    }
}
