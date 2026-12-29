import Foundation

@main
struct PlacementTimerTests {
    static func main() {
        testCardAndTransientLoss()
        testMovingQuestionRecovery()
        testModelVisibilityRetry()
        testRecoverySchedule()
        testMissingAnchorWatch()
        testSilentEditorWatch()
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

    private static func testCardAndTransientLoss() {
        var burst = HorizontalTrackingWindow()
        burst.arm(at: 1, question: true)
        for t in [1.0, 1.07, 1.14] {
            guard let delay = burst.nextDelay(at: t), delay <= 0.032 else {
                fputs("Moving question card missed its short follow-up.\n", stderr)
                exit(EXIT_FAILURE)
            }
            burst.arm(at: t, question: true)
        }
        precondition(burst.nextDelay(at: 1.2) == nil)
        burst.arm(at: 2)
        precondition(burst.nextDelay(at: 2) == 0.064, "Native watch inherited card timing")
        for model in [false, true] {
            var recovery = PlacementRecoverySchedule()
            recovery.reset(at: 10)
            let first = recovery.next(at: 10, searching: false, controlsMissing: false,
                                      modelHitUnconfirmed: model, transientLoss: true)
            guard let first, first.precise, first.delay <= 0.016 else {
                fputs("An interrupted or unconfirmed visible anchor missed its first follow-up.\n", stderr)
                exit(EXIT_FAILURE)
            }
            precondition(recovery.next(at: 10.02, searching: false, controlsMissing: false,
                                       modelHitUnconfirmed: model, transientLoss: true)?.delay == 0.06)
            precondition(recovery.next(at: 12, searching: false, controlsMissing: false,
                                       transientLoss: true) == nil)
        }
    }

    private static func testMovingQuestionRecovery() {
        // Reproduce the nine read durations from a drag. Only the eight
        // waits are simulated. A new read never starts before its predecessor.
        let reads = [28, 35, 31, 31, 27, 44, 35, 24, 22]
        for moving in [false, true] {
            var recovery = PlacementRecoverySchedule()
            var now = 10.0
            recovery.reset(at: now, movingQuestion: moving)
            var waits = [Int]()
            for ms in reads.dropFirst() {
                guard let attempt = recovery.next(at: now, searching: true, controlsMissing: true,
                                                  questionHitUnconfirmed: true) else { exit(EXIT_FAILURE) }
                if moving { precondition(attempt.precise && !attempt.anchorWatch && attempt.modelRetry == nil) }
                waits.append(Int((attempt.delay * 1000).rounded()))
                now += attempt.delay + Double(ms) / 1000
            }
            let elapsed = waits.reduce(0, +) + reads.reduce(0, +)
            print("Moving question \(moving): waits_ms=\(waits), replay_ms=\(elapsed)")
            precondition(moving ? elapsed < 1000 : elapsed == 1727)
            precondition(recovery.next(at: now, searching: true, controlsMissing: true,
                                       questionHitUnconfirmed: true)?.delay == 0.25)
            precondition(recovery.next(at: 12, searching: false, controlsMissing: true,
                                       questionHitUnconfirmed: true) == nil)
        }

        var recovery = PlacementRecoverySchedule()
        recovery.reset(at: 10, movingQuestion: true)
        precondition(recovery.next(at: 10, searching: false, controlsMissing: true,
                                   questionHitUnconfirmed: true)?.delay == 0.016)
        // A sidebar, different anchor or interrupted read ends the burst.
        precondition(recovery.next(at: 10.02, searching: false, controlsMissing: false)?.delay == 0.06)
        precondition(recovery.next(at: 10.10, searching: false, controlsMissing: true,
                                   questionHitUnconfirmed: true)?.delay == 0.12)
        recovery.reset(at: 20, movingQuestion: true)
        precondition(recovery.next(at: 20.89, searching: false, controlsMissing: true,
                                   questionHitUnconfirmed: true)?.delay == 0.03)
        recovery.reset(at: 30, movingQuestion: true)
        precondition(recovery.next(at: 30, searching: false, controlsMissing: true,
                                   modelHitUnconfirmed: true, questionHitUnconfirmed: true)?.modelRetry?.delay == 0.03)
        recovery.reset(at: 40)
        precondition(recovery.next(at: 40, searching: false, controlsMissing: true,
                                   questionHitUnconfirmed: true)?.delay == 0.03)
        // A probe after the previous deadline must get a fresh recovery.
        // A retry itself must never reset that deadline or refill the burst.
        for reason in ["probe32", "reflow-watch"] {
            recovery.beginAfterLoss(at: 50, reason: reason, questionProbe: true, movingQuestion: true)
            precondition(recovery.next(at: 50, searching: false, controlsMissing: true,
                                       questionHitUnconfirmed: true)?.delay == 0.016)
            recovery.beginAfterLoss(at: 50.02, reason: "recovery", questionProbe: false, movingQuestion: true)
            precondition(recovery.next(at: 50.02, searching: false, controlsMissing: true,
                                       questionHitUnconfirmed: true)?.delay == 0.032)
            recovery.beginAfterLoss(at: 52, reason: "anchor-watch", questionProbe: false, movingQuestion: true)
            precondition(recovery.next(at: 52, searching: false, controlsMissing: true) == nil)
        }
        recovery.beginAfterLoss(at: 55, reason: "position-watch", questionProbe: false, movingQuestion: false)
        precondition(recovery.next(at: 55, searching: false, controlsMissing: true)?.delay == 0.03)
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

    private static func testSilentEditorWatch() {
        var recovery = PlacementRecoverySchedule()
        recovery.reset(at: 5)
        func next(_ time: Double, eligible: Bool = true) -> PlacementRecoverySchedule.Attempt? {
            recovery.next(at: time, searching: false, controlsMissing: true, waitForMissingEditor: eligible)
        }
        precondition(next(5)?.delay == 0.03)
        precondition(next(7)?.delay == 1.25)
        let partial = recovery.next(at: 8, searching: true, controlsMissing: true, waitForMissingEditor: true)
        precondition(partial?.delay == 0.25 && partial?.anchorWatch == true)
        precondition(recovery.coversFallback(hasPlacementWork: true))
        precondition(next(8.25, eligible: false) == nil)
        precondition(!recovery.coversFallback(hasPlacementWork: true))
        precondition(next(22)?.anchorWatch == true)
        precondition(next(23) == nil)
        precondition(!recovery.coversFallback(hasPlacementWork: true))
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
