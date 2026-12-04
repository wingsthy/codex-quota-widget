import Foundation

@main
struct PlacementDiagnosticsTests {
    static func main() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let delivered = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var records: [String] = []
        let output = PlacementDiagnostics(capacity: 3) { message in
            if message.hasPrefix("hold") {
                entered.signal()
                release.wait()
            }
            lock.lock()
            records.append(message)
            lock.unlock()
            if message.hasPrefix("item-10 ") { delivered.signal() }
        }
        DispatchQueue.global().async {
            output.record("hold")
            returned.signal()
        }
        precondition(entered.wait(timeout: .now() + 3) == .success)
        let returnedWhileBlocked = returned.wait(timeout: .now() + 1) == .success
        if !returnedWhileBlocked {
            release.signal()
            preconditionFailure("A blocked diagnostic sink must not stall the placement caller")
        }

        // Output is still blocked, so all producer calls must complete and the
        // bounded buffer must keep its most recent records without task buildup.
        for i in 1...10 { output.record("item-\(i)") }
        release.signal()
        precondition(delivered.wait(timeout: .now() + 3) == .success)
        lock.lock()
        let snapshot = records
        lock.unlock()
        precondition(snapshot.count == 5, "Keep one in-flight record, one drop summary, and three pending records")
        precondition(snapshot[1].hasPrefix("Placement diagnostics dropped: count=7 capacity=3"))
        precondition(snapshot.suffix(3).enumerated().allSatisfy { index, line in
            line.hasPrefix("item-\(index + 8) ")
        }, "Keep chronological order among retained diagnostics")
        precondition(snapshot.filter { !$0.hasPrefix("Placement diagnostics dropped:") }.allSatisfy {
            $0.contains(" diagnostic_at=") && $0.contains(" source_thread=")
        }, "Deferred output must retain the occurrence time and originating thread")

        let later = DispatchSemaphore(value: 0)
        let afterIdle = PlacementDiagnostics(capacity: 1) { _ in later.signal() }
        afterIdle.record("first")
        precondition(later.wait(timeout: .now() + 3) == .success)
        afterIdle.record("second")
        precondition(later.wait(timeout: .now() + 3) == .success,
                     "An idle diagnostic worker must restart for later records")
        print("Placement diagnostics tests passed")
    }
}
