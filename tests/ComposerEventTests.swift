import Foundation
import ApplicationServices

@main
struct ComposerEventTests {
    static func main() {
        testRendererActivationAfterAppLaunch()
        // A partial history must never be reported as evidence that a queue was idle.
        var history = ComposerQueueHistory(capacity: 2)
        history.append(name: "observe", start: 1, end: 3)
        history.append(name: "lookup", start: 0.5, end: 4)
        let nested = history.snapshot(start: 2, end: 3)
        precondition(nested.complete && nested.spans.count == 2)
        precondition(history.snapshot(start: 4, end: 5).spans.isEmpty,
                     "A task ending at submission is not blocking the new request")
        history.append(name: "subscribe", start: 5, end: 7)
        precondition(!history.snapshot(start: 2, end: 6).complete,
                     "Evicted overlapping history cannot be described as complete")
        let recent = history.snapshot(start: 4, end: 6)
        precondition(recent.complete && recent.spans.count == 1 && recent.spans[0].name == "subscribe")
        history.append(name: "next", start: 8, end: 9)
        precondition(!history.snapshot(start: 3.5, end: 6).complete,
                     "Eviction uses interval end, not start or insertion order")

        // Interaction can delay obsolete cleanup, never fresh registrations.
        var cleanup = ComposerCleanupGate()
        precondition(cleanup.delay(removing: true, now: 2, lastActivity: nil) == 0)
        let firstDelay = cleanup.delay(removing: true, now: 10, lastActivity: 10)
        precondition(abs(firstDelay - 0.12) < 0.000001)
        precondition(cleanup.delay(removing: false, now: 10.01, lastActivity: 10.01) == 0,
                     "New subscriptions must not wait for sidebar animation to settle")
        _ = cleanup.delay(removing: true, now: 11, lastActivity: 11)
        precondition(abs(cleanup.delay(removing: true, now: 11.7, lastActivity: 11.7) - 0.05) < 0.000001)
        precondition(cleanup.delay(removing: true, now: 11.75, lastActivity: 11.75) == 0,
                     "Continuous interaction must not starve obsolete cleanup")
        cleanup.reset()
        precondition(cleanup.delay(removing: true, now: 20, lastActivity: 19) == 0)
        _ = cleanup.delay(removing: true, now: 21, lastActivity: 21)
        precondition(cleanup.delay(removing: true, now: 21.12, lastActivity: 21) == 0,
                     "Quiet input resumes existing cleanup immediately")

        // Registration no longer overrides timeouts on shared AX objects.
        // Queue isolation and concurrent observation coalescing are exercised
        // by ComposerCoordinationTests; plan/retry behavior remains below.
        var burst = ComposerEventBatch()
        for time in 0..<20 { burst.record("layout", at: Double(time)) }
        let arrivals = burst.timestamps.split(separator: ",")
        precondition(burst.count == 20 && arrivals.count == 12 && arrivals.first == "layout@0" &&
                     arrivals.last == "layout@19000", "A coalesced burst must retain its actual start, end and total count")
        precondition(!burst.windowGeometryNotified)
        burst.record("AXResized", at: 20)
        burst.record("AXLayoutChanged", at: 21)
        precondition(burst.windowGeometryNotified && !ComposerEventBatch().windowGeometryNotified)
        var menu = ComposerEventBatch()
        menu.record(kAXMenuOpenedNotification, at: 2)
        precondition(menu.supersedes(sampledAt: 1))
        precondition(menu.menuOpened && !menu.menuClosed)
        menu.record(kAXMenuClosedNotification, at: 3)
        precondition(menu.supersedes(sampledAt: 2))
        precondition(menu.menuOpened && menu.menuClosed)
        var openMenus = ComposerMenuState()
        let rootMenu = AXUIElementCreateApplication(1001)
        let submenu = AXUIElementCreateApplication(1002)
        openMenus.opened(rootMenu)
        openMenus.opened(submenu)
        openMenus.opened(submenu)
        openMenus.opened(rootMenu)
        precondition(openMenus.elements.count == 2)
        openMenus.closed(submenu)
        precondition(openMenus.elements.count == 1 && CFEqual(openMenus.elements[0], rootMenu))
        openMenus.opened(submenu)
        openMenus.closed(rootMenu)
        precondition(openMenus.elements.isEmpty)
        openMenus.opened(rootMenu)
        openMenus.closed(submenu)
        precondition(openMenus.elements.isEmpty)
        typealias Plan = ComposerEventPlan<Int>
        let app = Plan.Subscription(node: 1, notification: "focus")
        let old = Plan.Subscription(node: 2, notification: "layout")
        let new = Plan.Subscription(node: 3, notification: "layout")
        var plan = Plan()
        plan.update([app, old, app])
        precondition(plan.next == .add(app))
        plan.complete(.add(app), outcome: .applied)
        precondition(plan.next == .add(old))
        plan.update([app, new])
        precondition(plan.next == .add(new), "Coalescing must discard an obsolete addition before it runs")
        plan.complete(.add(new), outcome: .applied)
        precondition(plan.next == nil && plan.pendingCount == 0)
        plan.update([app, old])
        precondition(plan.next == .add(old), "Subscribe the current controls before removing previous controls")
        plan.complete(.add(old), outcome: .applied)
        precondition(plan.next == .remove(new))
        plan.complete(.remove(new), outcome: .retryLater)
        precondition(plan.next == nil && plan.pendingCount == 1,
            "A busy target must yield without forgetting pending cleanup or recursively retrying")
        plan.update([app, old])
        precondition(plan.next == .remove(new))
        plan.complete(.remove(new), outcome: .applied)
        precondition(plan.next == nil)

        let unsupported = Plan.Subscription(node: 4, notification: "unsupported")
        plan.update([app, old, unsupported])
        plan.complete(.add(unsupported), outcome: .unsupported)
        plan.update([app, old, unsupported])
        precondition(plan.next == nil, "Unsupported notifications must not be sent repeatedly for a stable control")
        plan.update([app, old])
        plan.update([app, old, unsupported])
        precondition(plan.next == .add(unsupported), "A newly reintroduced control gets a fresh subscription attempt")
        plan.reset()
        plan.update([app])
        precondition(plan.next == .add(app), "A replacement app process must not inherit registered-state claims")

        plan.reset()
        let many = (0..<100).map { Plan.Subscription(node: $0, notification: "layout") }
        plan.update(many)
        var completed = 0
        while let change = plan.next {
            plan.complete(change, outcome: .applied)
            completed += 1
            if completed == 1 {
                precondition(plan.pendingCount == 99,
                    "A placement job must be able to run between any two subscription operations")
            }
        }
        precondition(completed == 100 && plan.pendingCount == 0)
        print("Composer event tests passed")
    }

    private static func testRendererActivationAfterAppLaunch() {
        var elapsed: TimeInterval = 0
        var calls = 0
        for attempt in 0..<5 {
            let outcome = ComposerRendererActivation.perform(attempt: attempt) { name in
                precondition(name == "AXManualAccessibility")
                calls += 1
                // The new app exposes renderer accessibility only after startup.
                return elapsed >= 3 ? .success : .cannotComplete
            }
            guard let delay = outcome.retryAfter else {
                precondition(outcome.result == .success)
                break
            }
            elapsed += delay
        }
        precondition(calls == 4 && elapsed == 3.5,
                     "A busy app at startup must get another activation attempt when ready")

        for failure in [AXError.apiDisabled, .failure, .cannotComplete] {
            var state = ComposerRendererActivation()
            let retry = ComposerRendererActivation.perform(attempt: 0) { _ in failure }
            precondition(retry.retryAfter == 0.5)
            state.completed(failure, retryScheduled: true, at: 0)
            precondition(!state.mayStart(at: 1), "Other observations must not duplicate a scheduled retry")
            state.completed(failure, retryScheduled: false, at: 8)
            precondition(!state.mayStart(at: 12.9) && state.mayStart(at: 13))
            state.completed(.success, retryScheduled: false, at: 13)
            precondition(!state.mayStart(at: 30))
        }
        var attributes: [String] = []
        let unsupported = ComposerRendererActivation.perform(attempt: 0) { name in
            attributes.append(name)
            return name == "AXManualAccessibility" ? .attributeUnsupported : .notImplemented
        }
        precondition(attributes == ["AXManualAccessibility", "AXEnhancedUserInterface"])
        precondition(unsupported.retryAfter == nil, "A permanent error must stop retries")
        let exhausted = ComposerRendererActivation.perform(attempt: 4) { _ in .cannotComplete }
        precondition(exhausted.retryAfter == nil, "A busy app must not get unbounded activation requests")
    }
}
