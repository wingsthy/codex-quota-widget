import Foundation

@main
struct PlacementTimerTests {
    static func main() {
        testModelVisibilityRetry()
        testRecoverySchedule()
        testMissingAnchorWatch()
        testRequestCoalescing()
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

    private static func testRequestCoalescing() {
        var requests = PlacementRequestBatch()
        precondition(!requests.hasRequest)
        requests.add(periodic: false)
        requests.add(periodic: true)
        requests.add(periodic: false)
        precondition(requests.hasRequest && requests.takePeriodic(),
                     "Coalescing a watchdog request with UI work must preserve its source")
        precondition(!requests.hasRequest && !requests.takePeriodic())
        requests.add(periodic: false)
        precondition(requests.hasRequest && !requests.takePeriodic())
        precondition(!requests.hasRequest, "The following lookup must not inherit the previous source")
    }

    private static func testRecoverySchedule() {
        var recovery = PlacementRecoverySchedule()
        recovery.reset(at: 10)
        for (offset, delay, precise) in [(0.0, 0.03, true), (0.03, 0.06, true), (0.09, 0.12, true),
                                         (0.21, 0.24, false), (0.45, 0.25, false), (1.9, 0.25, false)] {
            let attempt = recovery.next(at: 10 + offset, searching: false, controlsMissing: true)
            precondition(attempt?.delay == delay && attempt?.precise == precise)
        }
        precondition(recovery.next(at: 12, searching: false, controlsMissing: true) == nil)
        precondition(recovery.next(at: 12, searching: true, controlsMissing: false)?.delay == 0.25)
        recovery.reset(at: 13)
        let retry = recovery.next(at: 13, searching: false, controlsMissing: false, modelHitUnconfirmed: true)
        precondition(retry?.modelRetry?.delay == 0.03)
        precondition(retry?.precise == true)
    }

    private static func testMissingAnchorWatch() {
        var recovery = PlacementRecoverySchedule()
        recovery.reset(at: 20)
        let quickRetry = recovery.next(at: 20, searching: false, controlsMissing: true, waitForMissingAnchor: true)
        precondition(quickRetry?.delay == 0.03 && quickRetry?.anchorWatch == false)
        let ongoingSearch = recovery.next(at: 22, searching: true, controlsMissing: true, waitForMissingAnchor: true)
        guard ongoingSearch?.delay == 1.25, ongoingSearch?.anchorWatch == true else {
            fputs("A verified editor with a missing anchor must leave fast retry even while a search remains queued.\n", stderr)
            exit(EXIT_FAILURE)
        }
        let lateRetry = recovery.next(at: 22, searching: false, controlsMissing: true, waitForMissingAnchor: true)
        precondition(lateRetry?.delay == 1.25 && lateRetry?.anchorWatch == true)
        precondition(recovery.coversFallback(hasPlacementWork: true))
        precondition(!recovery.coversFallback(hasPlacementWork: false), "The five-second fallback still runs if its replacement is gone")
        let repeatRetry = recovery.next(at: 23.25, searching: false, controlsMissing: true, waitForMissingAnchor: true)
        precondition(repeatRetry?.delay == 1.25 && repeatRetry?.anchorWatch == true)
        precondition(recovery.next(at: 24.5, searching: false, controlsMissing: false) == nil,
                     "A covered composer or an incomplete read must end the anchor watch")
        precondition(!recovery.coversFallback(hasPlacementWork: true))

        _ = recovery.next(at: 30, searching: false, controlsMissing: true, waitForMissingAnchor: true)
        recovery.reset(at: 30.1)
        precondition(!recovery.coversFallback(hasPlacementWork: true))
        precondition(recovery.next(at: 30.1, searching: false, controlsMissing: true)?.delay == 0.03,
                     "A new layout event must retain the existing short retry path")
        _ = recovery.next(at: 33, searching: false, controlsMissing: true, waitForMissingAnchor: true)
        recovery.stopAnchorWatch()
        precondition(!recovery.coversFallback(hasPlacementWork: true), "A restored anchor must return to ordinary tracking")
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
