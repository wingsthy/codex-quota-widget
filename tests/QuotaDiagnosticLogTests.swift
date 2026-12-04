import Foundation

@main
struct QuotaDiagnosticLogTests {
    static func main() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let delivered = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var messages: [String] = []
        let output = QuotaDiagnosticLog(capacity: 2) { message in
            if message == "hold" { entered.signal(); release.wait() }
            lock.lock(); messages.append(message); lock.unlock()
            if message == "queued" { delivered.signal() }
        }
        DispatchQueue.global().async {
            output.record("hold")
            returned.signal()
        }
        precondition(entered.wait(timeout: .now() + 3) == .success)
        let producerContinued = returned.wait(timeout: .now() + 1) == .success
        if !producerContinued {
            release.signal()
            preconditionFailure("Diagnostic output must not block its producer")
        }
        output.record("queued")
        output.record("dropped")
        release.signal()
        precondition(delivered.wait(timeout: .now() + 3) == .success)
        lock.lock(); let captured = messages; lock.unlock()
        precondition(captured == ["hold", "Quota diagnostics dropped: count=1", "queued"],
                     "Bounded diagnostic output must expose any dropped records")
        let finished = DispatchSemaphore(value: 0)
        var evidence: [String] = []
        let preserved = QuotaDiagnosticLog { line in
            evidence.append(line)
            if line == "done" { finished.signal() }
        }
        preserved.record("Quota trace: event=request-start request_id=1 in_flight=1 next_read_ms=5")
        preserved.record("Quota trace: event=request-end request_id=1 in_flight=0 duration_ms=100 outcome=ok")
        preserved.record("Quota trace: event=request-start request_id=2 in_flight=1 next_read_ms=10")
        preserved.record("Quota trace: event=request-end request_id=2 in_flight=0 duration_ms=4000 outcome=timeout")
        preserved.record("done")
        precondition(finished.wait(timeout: .now() + 3) == .success)
        precondition(evidence.contains { $0.contains("event=request-start request_id=2") },
                     "A failed request must keep its own start even when routine starts are aggregated")
        precondition(evidence.contains { $0.contains("outcome=timeout") })
        precondition(evidence.filter { $0.contains("event=request-start request_id=1") }.count == 1)
        precondition(evidence.filter { $0.contains("event=request-start request_id=2") }.count == 1,
                     "Replayed request evidence must not create duplicate start records")
        let stateDone = DispatchSemaphore(value: 0)
        var states: [String] = []
        let publicLog = DiagnosticLog(subsystem: "test", category: "test", configuration: .init()) { states.append($0) }
        let statusSink = QuotaDiagnosticLog { line in
            publicLog.notice(line)
            if line == "status-done" { stateDone.signal() }
        }
        statusSink.record("Quota updated: remaining=75, fetched_at=1")
        statusSink.record("Quota refresh unavailable: reason=timeout")
        statusSink.record("Quota updated: remaining=75, fetched_at=2")
        statusSink.record("status-done")
        precondition(stateDone.wait(timeout: .now() + 3) == .success)
        precondition(states.count == 3 && states.last?.contains("available") == true,
                     "A single ordered writer must retain available/error/recovered transitions")
        print("Quota diagnostic log tests passed")
    }
}
