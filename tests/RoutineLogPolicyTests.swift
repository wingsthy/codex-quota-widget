import Foundation

@main
struct RoutineLogPolicyTests {
    static func main() {
        var policy = RoutineLogPolicy(verbose: false, interval: 60)
        precondition(policy.lines("start", kind: .quotaStart, at: 100) == ["start"])
        for i in 1..<60 {
            precondition(policy.lines("request-\(i)", kind: .quotaStart, at: 100 + Double(i)).isEmpty)
        }
        let summary = policy.lines("last-request", kind: .quotaStart, at: 160)
        precondition(summary.count == 1 && summary[0].contains("count=60") && summary[0].contains("last-request"))
        precondition(policy.lines("error", kind: nil, at: 161) == ["error"], "Never aggregate failures")
        precondition(policy.lines("recovery", kind: nil, at: 161) == ["recovery"])
        precondition(policy.lines("new category", kind: .placementAligned, at: 161) == ["new category"])
        var metrics = RoutineLogPolicy(verbose: false, interval: 60)
        _ = metrics.lines("first", kind: .quotaStart, at: 0, sampleMS: 1000, inFlight: 1)
        for i in 1...12 {
            let result = metrics.lines("next", kind: .quotaStart, at: Double(i * 5),
                                       sampleMS: Double(1000 + i * 5000), durationMS: 250, inFlight: 1)
            if i == 12 {
                precondition(result[0].contains("gap_min_ms=5000.0 gap_max_ms=5000.0"))
                precondition(result[0].contains("duration_max_ms=250.0 in_flight_max=1.0"))
            } else { precondition(result.isEmpty) }
        }
        var verbose = RoutineLogPolicy(verbose: true)
        for i in 0..<100 { precondition(verbose.lines("detail", kind: .quotaEnd, at: Double(i)) == ["detail"]) }
        print("Routine log policy tests passed")
    }
}
