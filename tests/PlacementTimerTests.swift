import Foundation

@main
struct PlacementTimerTests {
    static func main() {
        testModelVisibilityRetry()
        var tracking = HorizontalTrackingWindow()
        precondition(tracking.nextDelay(at: 1) == nil, "Steady watching must not start a burst")
        tracking.arm(at: 10)
        precondition(tracking.nextDelay(at: 10.032) == 0.064)
        tracking.arm(at: 10.05)
        precondition(tracking.nextDelay(at: 10.1) == 0.064)
        tracking.arm(at: 10.15)
        precondition(tracking.nextDelay(at: 10.17) == 0.064)
        precondition(tracking.nextDelay(at: 10.2) == nil,
                     "More layout events must not replenish a burst's three extra reads")
        tracking.arm(at: 11)
        precondition(tracking.nextDelay(at: 11.25) == nil,
                     "Do not schedule beyond the original 300ms tracking window")
        tracking.arm(at: 12)
        tracking.cancel()
        tracking.arm(at: 12.02)
        precondition(tracking.nextDelay(at: 12.03) == nil,
                     "A busy/unavailable/covered result must stop this burst")
        tracking.arm(at: 12.4)
        precondition(tracking.nextDelay(at: 12.42) == 0.064,
                     "A later separately validated resize may begin a new bounded burst")

        var fired = 0
        var cancelledFired = 0
        var releasedFired = 0
        let cancelled = PrecisePlacementTimer(after: 0.001) { cancelledFired += 1 }
        cancelled.cancel()
        cancelled.cancel()
        do { _ = PrecisePlacementTimer(after: 0.001) { releasedFired += 1 } }
        var first: PrecisePlacementTimer?
        var second: PrecisePlacementTimer?
        first = PrecisePlacementTimer(after: 0.01) {
            first = nil
            fired += 1
            second = PrecisePlacementTimer(after: 0.01) { fired += 1 }
        }
        let deadline = Date().addingTimeInterval(3)
        while fired < 2 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(fired == 2 && cancelledFired == 0 && releasedFired == 0)
        precondition(first == nil && second != nil)
        second?.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        precondition(fired == 2, "A one-shot timer must not fire a second time")
        print("Placement timer tests passed")
    }

    private static func testModelVisibilityRetry() {
        // Replay the last unconfirmed pass from the 606 ms disappearance.
        // Recovery normally waited 240 ms after this pass.
        let unconfirmedAt = 100.0
        let midpoint = ModelVisibilityRetry.plan(backoff: 0.24, now: unconfirmedAt,
                                                 followUpAt: nil)!
        precondition(abs(midpoint.delay - 0.12) < 0.000001)
        // The fresh check can take time. If still ambiguous, preserve the
        // original 240 ms deadline rather than waiting another full backoff.
        let midpointFinished = unconfirmedAt + midpoint.delay + 0.023
        let followUp = ModelVisibilityRetry.plan(backoff: 0.25, now: midpointFinished,
                                                 followUpAt: midpoint.followUpAt)!
        precondition(abs(midpointFinished + followUp.delay - (unconfirmedAt + 0.24)) < 0.000001)
        precondition(followUp.followUpAt == nil)
        precondition(ModelVisibilityRetry.plan(backoff: 0.25, now: 101, followUpAt: nil) == nil,
                     "A persistently ambiguous hit returns to the existing backoff")
    }
}
