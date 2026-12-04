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
