import Foundation

protocol PlacementScheduledTask: AnyObject {
    func cancel()
}

extension DispatchWorkItem: PlacementScheduledTask {}

// Extra reads only after a freshly validated horizontal resize. Receiving
// more layout events cannot extend or replenish the current bounded burst.
struct HorizontalTrackingWindow {
    private var deadline: TimeInterval = 0
    private var remaining = 0
    mutating func arm(at now: TimeInterval) {
        guard now >= deadline else { return }
        deadline = now + 0.3
        remaining = 3
    }
    mutating func cancel() { remaining = 0 }
    mutating func nextDelay(at now: TimeInterval) -> TimeInterval? {
        let delay: TimeInterval = 0.064
        guard remaining > 0, now + delay <= deadline else { return nil }
        remaining -= 1
        return delay
    }
}

// Used only when the app's hit test returned an ambiguous window-sized
// group. One extra check splits the first long wait, keeping its original end.
struct ModelVisibilityRetry {
    let delay: TimeInterval
    let followUpAt: TimeInterval?

    static func plan(backoff: TimeInterval, now: TimeInterval, followUpAt: TimeInterval?) -> Self? {
        if let followUpAt {
            return Self(delay: max(0, followUpAt - now), followUpAt: nil)
        }
        if backoff <= 0.12 { return Self(delay: backoff, followUpAt: nil) }
        if backoff == 0.24 { return Self(delay: backoff / 2, followUpAt: now + backoff) }
        return nil
    }
}

struct PlacementRecoverySchedule {
    struct Attempt {
        let delay: TimeInterval
        let modelRetry: ModelVisibilityRetry?
        let precise: Bool
        let anchorWatch: Bool

        func schedule(_ action: @escaping () -> Void) -> PlacementScheduledTask {
            if precise { return PrecisePlacementTimer(after: delay, action: action) }
            let work = DispatchWorkItem(block: action)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    private var deadline: TimeInterval = 0
    private var backoff = 0.03
    private var watchingForAnchor = false

    static func scheduleFallback(_ action: @escaping () -> Void) -> Timer {
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in action() }
        timer.tolerance = 0.5
        return timer
    }

    mutating func reset(at now: TimeInterval) {
        deadline = now + 2
        backoff = 0.03
        stopAnchorWatch()
    }

    mutating func stopAnchorWatch() { watchingForAnchor = false }

    func coversFallback(hasPlacementWork: Bool) -> Bool { watchingForAnchor && hasPlacementWork }

    mutating func next(at now: TimeInterval, searching: Bool, controlsMissing: Bool,
                       modelHitUnconfirmed: Bool = false, modelFollowUpAt: TimeInterval? = nil,
                       waitForMissingAnchor: Bool = false) -> Attempt? {
        if now >= deadline && (!searching || waitForMissingAnchor) {
            watchingForAnchor = waitForMissingAnchor
            guard watchingForAnchor else { return nil }
            // A verified editor with no anchor may recover without an AX
            // event. Continue with a spaced check even if the footer search
            // still has work, keeping the fast burst bounded.
            return Attempt(delay: 1.25, modelRetry: nil, precise: false, anchorWatch: true)
        }
        stopAnchorWatch()
        let delay = backoff
        let modelRetry = modelHitUnconfirmed
            ? ModelVisibilityRetry.plan(backoff: delay, now: now, followUpAt: modelFollowUpAt) : nil
        backoff = min(0.25, delay * 2)
        // Keep one pending lookup and avoid timer coalescing on short retries
        // when rebinding a replaced control.
        return Attempt(delay: modelRetry?.delay ?? delay, modelRetry: modelRetry,
                       precise: modelRetry != nil || (controlsMissing && delay <= 0.12), anchorWatch: false)
    }
}

// One queued lookup can cover both an interaction and the fallback timer.
struct PlacementRequestBatch {
    private var periodic: Bool?
    var hasRequest: Bool { periodic != nil }

    mutating func add(periodic: Bool) { self.periodic = self.periodic == true || periodic }

    mutating func takePeriodic() -> Bool {
        defer { periodic = nil }
        return periodic == true
    }
}

// Strict one-shot timer for short interaction deadlines, visible-anchor
// watching and targeted model-visibility retries.
final class PrecisePlacementTimer: PlacementScheduledTask {
    private var source: DispatchSourceTimer?

    init(after delay: TimeInterval, action: @escaping () -> Void) {
        precondition(Thread.isMainThread && delay.isFinite && delay >= 0)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        source = timer
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.source != nil else { return }
            self.cancel()
            action()
        }
        timer.resume()
    }

    func cancel() {
        let timer = source
        source = nil
        timer?.setEventHandler {}
        timer?.cancel()
    }

    deinit { cancel() }
}
