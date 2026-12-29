import ApplicationServices
import Foundation
import OSLog

// The worker owns observer mutations. Pending observations are latest-only;
// do not accumulate old chat control sets while one AX operation is waiting.
final class ComposerSubscriptionWork<Value> {
    let placementQueue: DispatchQueue
    let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: (Value, (Value) -> Void)?
    private var scheduled = false

    init(placementQueue: DispatchQueue) {
        self.placementQueue = placementQueue
        self.queue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.subscriptions", qos: .userInitiated)
    }

    func submit(_ value: Value, consume: @escaping (Value) -> Void) {
        lock.lock()
        pending = (value, consume)
        let start = !scheduled
        scheduled = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        lock.lock()
        let next = pending
        pending = nil
        lock.unlock()
        if let (value, consume) = next { consume(value) }
        lock.lock()
        let more = pending != nil
        if !more { scheduled = false }
        lock.unlock()
        if more { queue.async { self.drain() } }
    }
}

// Diagnostic intervals only, owned by the existing serial placement queue.
// Nested work is retained as evidence and must not be added together.
struct ComposerQueueHistory {
    struct Span {
        let name: String
        let start: TimeInterval
        let end: TimeInterval
    }
    let capacity: Int
    private var spans: [Span] = []
    private var discardedThrough: TimeInterval = 0
    init(capacity: Int) { precondition(capacity > 0); self.capacity = capacity }
    mutating func append(name: String, start: TimeInterval, end: TimeInterval) {
        spans.append(Span(name: name, start: start, end: end))
        if spans.count > capacity {
            discardedThrough = max(discardedThrough, spans.removeFirst().end)
        }
    }
    func snapshot(start: TimeInterval, end: TimeInterval) -> (complete: Bool, spans: [Span]) {
        (start >= discardedThrough, spans.filter { min($0.end, end) > max($0.start, start) })
    }
}

// Only obsolete subscription removal may wait for interaction to settle.
// Never postpones new subscriptions or changes locator/recovery scheduling.
struct ComposerCleanupGate {
    private var pendingSince: TimeInterval?
    mutating func reset() { pendingSince = nil }
    mutating func delay(removing: Bool, now: TimeInterval, lastActivity: TimeInterval?) -> TimeInterval {
        guard removing, let lastActivity, lastActivity + 0.12 > now else {
            reset()
            return 0
        }
        if pendingSince == nil { pendingSince = now }
        return max(0, min(lastActivity + 0.12, pendingSince! + 0.75) - now)
    }
}

// Collected on the main run loop. Keep the first callbacks and the latest
// one if a notification storm arrives while the placement queue is busy.
struct ComposerEventBatch {
    private var entries: [(String, Int)] = []
    private(set) var count = 0
    private(set) var latestLayoutAt: TimeInterval?
    private(set) var windowGeometryNotified = false
    private(set) var menuOpened = false
    private(set) var menuClosed = false
    mutating func record(_ name: String, at time: TimeInterval) {
        let entry = (name, Int(time * 1000))
        count += 1
        if entries.count < 12 { entries.append(entry) }
        else { entries[11] = entry }
        if name == kAXMovedNotification || name == kAXResizedNotification { windowGeometryNotified = true }
        if name == kAXMenuOpenedNotification { menuOpened = true }
        if name == kAXMenuClosedNotification { menuClosed = true }
        switch name {
        case kAXMovedNotification, kAXResizedNotification, kAXLayoutChangedNotification,
             kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification,
             kAXMenuOpenedNotification, kAXMenuClosedNotification:
            latestLayoutAt = max(latestLayoutAt ?? time, time)
        default: break
        }
    }
    var timestamps: String { entries.map { "\($0.0)@\($0.1)" }.joined(separator: ",") }
    func supersedes(sampledAt: TimeInterval) -> Bool {
        latestLayoutAt.map { $0 > sampledAt } ?? false
    }
}

struct ComposerMenuState {
    private(set) var elements: [AXUIElement] = []

    mutating func opened(_ element: AXUIElement) {
        guard !elements.contains(where: { CFEqual(element, $0) }) else { return }
        elements.append(element)
        if elements.count > 8 { elements.removeFirst() }
    }

    mutating func closed(_ element: AXUIElement) {
        guard let index = elements.firstIndex(where: { CFEqual(element, $0) }) else {
            // Some clients report the application when the menu tree closes.
            reset()
            return
        }
        elements.removeSubrange(index...)
    }

    mutating func reset() { elements.removeAll(keepingCapacity: true) }
}

struct ComposerEventPlan<Node: Hashable> {
    struct Subscription: Hashable {
        let node: Node
        let notification: String
    }
    enum Change: Equatable { case add(Subscription), remove(Subscription) }
    enum Outcome { case applied, unsupported, retryLater }
    private var desired: [Subscription] = []
    private var desiredSet = Set<Subscription>()
    private var active = Set<Subscription>()
    private var unsupported = Set<Subscription>()
    private var blocked = false

    mutating func reset() {
        desired = []
        desiredSet = []
        active = []
        unsupported = []
        blocked = false
    }

    mutating func update(_ subscriptions: [Subscription]) {
        var seen = Set<Subscription>()
        desired = subscriptions.filter { seen.insert($0).inserted }
        desiredSet = seen
        unsupported.formIntersection(seen)
        blocked = false
    }

    var next: Change? {
        guard !blocked else { return nil }
        if let missing = desired.first(where: { !active.contains($0) && !unsupported.contains($0) }) {
            return .add(missing)
        }
        return active.first(where: { !desiredSet.contains($0) }).map(Change.remove)
    }

    var pendingCount: Int {
        desired.filter { !active.contains($0) && !unsupported.contains($0) }.count +
            active.filter { !desiredSet.contains($0) }.count
    }

    mutating func complete(_ change: Change, outcome: Outcome) {
        guard outcome != .retryLater else { blocked = true; return }
        switch change {
        case .add(let subscription):
            if outcome == .applied { active.insert(subscription) }
            else { unsupported.insert(subscription) }
        case .remove(let subscription): active.remove(subscription)
        }
    }
}

struct ComposerRendererActivation {
    private var eligibleAt: TimeInterval? = 0

    func mayStart(at now: TimeInterval) -> Bool { eligibleAt.map { now >= $0 } ?? false }

    mutating func completed(_ result: AXError, retryScheduled: Bool, at now: TimeInterval) {
        // A scheduled retry owns the next attempt. After a transient failure exhausts
        // its burst, a future observation may begin another after a quiet interval.
        switch result {
        case .cannotComplete, .apiDisabled, .failure:
            eligibleAt = retryScheduled ? nil : now + 5
        default: eligibleAt = nil
        }
    }

    private static let retryDelays: [TimeInterval] = [0.5, 1, 2, 4]

    static func perform(attempt: Int, set: (String) -> AXError)
        -> (result: AXError, retryAfter: TimeInterval?) {
        let manual = set("AXManualAccessibility")
        let result = manual == .attributeUnsupported ? set("AXEnhancedUserInterface") : manual
        guard [.cannotComplete, .apiDisabled, .failure].contains(result), retryDelays.indices.contains(attempt) else {
            return (result, nil)
        }
        return (result, retryDelays[attempt])
    }
}

// Observer state and AX registration calls belong to their own serial worker.
// A slow removal cannot occupy the placement queue. The main run-loop callback
// only signals changes; no editor contents are read.
final class ComposerEvents {
    private struct ElementKey: Hashable {
        let element: AXUIElement
        static func == (left: Self, right: Self) -> Bool { CFEqual(left.element, right.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }
    private typealias Plan = ComposerEventPlan<ElementKey>
    private var observer: AXObserver?
    private var pid: pid_t?
    private var activationRetry: DispatchWorkItem?
    private var activation = ComposerRendererActivation()
    private let submissionLock = NSLock()
    // A newer observation may replace a pending
    // suspend, but it must still tear down the observer from the previous grant.
    private var accessGeneration: UInt = 0
    private var observedGeneration: UInt?
    private let onActivated: (pid_t) -> Void
    private var plan = Plan()
    private struct Observation {
        let pid: pid_t?
        let elements: [AXUIElement]
    }
    private let work: ComposerSubscriptionWork<Observation>
    private var queue: DispatchQueue { work.queue }
    private var queueHistory = ComposerQueueHistory(capacity: 128)
    private var cleanupGate = ComposerCleanupGate()
    private var cleanupWork: DispatchWorkItem?
    private var cleanupGeneration = 0
    private var cleanupDeferrals = 0
    private var cleanupNoticeAt: TimeInterval = 0
    private let activityLock = NSLock()
    private var lastActivity: TimeInterval?
    private var subscriptionWorkScheduled = false
    private var subscriptionGeneration = 0
    private var registrationsSinceNotice = 0
    private var notificationsSeen = Set<String>()
    private let onChange: (String, TimeInterval, AXUIElement) -> Void
    private let log = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "placement")
    private let notifications = [
        kAXMainWindowChangedNotification, kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification,
        kAXWindowCreatedNotification, kAXMovedNotification, kAXResizedNotification,
        kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification,
        kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
    ]

    init(queue: DispatchQueue, onActivated: @escaping (pid_t) -> Void = { _ in }, onChange: @escaping (String, TimeInterval, AXUIElement) -> Void) {
        self.work = ComposerSubscriptionWork(placementQueue: queue)
        self.onActivated = onActivated
        self.onChange = onChange
        log.notice("Event worker: subscriptions isolated from placement; shared elements keep process-default timeout")
    }

    private func recordActivity(at time: TimeInterval) {
        activityLock.lock()
        lastActivity = time
        activityLock.unlock()
    }

    private func cleanupDelay(for change: Plan.Change) -> TimeInterval {
        activityLock.lock()
        let activity = lastActivity
        activityLock.unlock()
        let removing: Bool
        if case .remove = change { removing = true } else { removing = false }
        return cleanupGate.delay(removing: removing, now: ProcessInfo.processInfo.systemUptime,
                                 lastActivity: activity)
    }

    private func cancelDeferredCleanup() {
        cleanupGeneration &+= 1
        cleanupWork?.cancel()
        cleanupWork = nil
    }

    func recordQueueWork(_ name: String, start: TimeInterval, end: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(work.placementQueue))
        queueHistory.append(name: name, start: start, end: end)
    }

    func queueWorkSummary(start: TimeInterval, end: TimeInterval) -> String {
        dispatchPrecondition(condition: .onQueue(work.placementQueue))
        let snapshot = queueHistory.snapshot(start: start, end: end)
        let spans = snapshot.spans.suffix(8).map {
            "\($0.name)@\(Int($0.start * 1000))-\(Int($0.end * 1000))"
        }.joined(separator: ",")
        return "history_complete=\(snapshot.complete) overlap_count=\(snapshot.spans.count) spans=[\(spans)]"
    }

    func observe(pid: pid_t, elements newElements: [AXUIElement]) {
        submissionLock.lock()
        defer { submissionLock.unlock() }
        let generation = accessGeneration
        work.submit(Observation(pid: pid, elements: newElements)) { [weak self] observation in
            guard let self, let pid = observation.pid else { return }
            self.applyObservation(pid: pid, elements: observation.elements, generation: generation)
        }
    }

    func suspend() {
        submissionLock.lock()
        defer { submissionLock.unlock() }
        accessGeneration &+= 1
        work.submit(Observation(pid: nil, elements: [])) { [weak self] _ in self?.stop() }
    }

    private func applyObservation(pid: pid_t, elements newElements: [AXUIElement], generation: UInt) {
        dispatchPrecondition(condition: .onQueue(queue))
        let startedAt = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            if elapsed >= 45 {
                log.notice("Event subscription work: elapsed_ms=\(elapsed) worker=subscriptions")
            }
        }
        if self.pid != pid || observedGeneration != generation {
            stop()
            var created: AXObserver?
            let result = AXObserverCreate(pid, { _, element, notification, context in
                guard let context else { return }
                let monitor = Unmanaged<ComposerEvents>.fromOpaque(context).takeUnretainedValue()
                let received = ProcessInfo.processInfo.systemUptime
                monitor.recordActivity(at: received)
                let name = notification as String
                if monitor.notificationsSeen.insert(name).inserted {
                    monitor.log.notice("Received accessibility event: \(name)")
                }
                monitor.onChange(name, received, element)
            }, &created)
            guard result == .success, let created else {
                log.error("Accessibility event subscription failed: \(result.rawValue)")
                return
            }
            self.pid = pid
            observedGeneration = generation
            observer = created
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        }
        guard observer != nil else { return }
        if activation.mayStart(at: startedAt) { activateRendererAccessibility(pid: pid, attempt: 0) }
        let app = AXUIElementCreateApplication(pid)
        var requested = [app]
        for element in newElements where !requested.contains(where: { CFEqual($0, element) }) {
            requested.append(element)
        }
        let menuEvents = [kAXMenuOpenedNotification, kAXMenuClosedNotification].map {
            Plan.Subscription(node: ElementKey(element: app), notification: $0)
        }
        plan.update(requested.flatMap { element in
            notifications.map { Plan.Subscription(node: ElementKey(element: element), notification: $0) }
        } + menuEvents)
        scheduleSubscriptionStep()
    }

    private func activateRendererAccessibility(pid: pid_t, attempt: Int) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard self.pid == pid else { return }
        // During startup the native window can exist before the renderer can
        // reply. Retry only an interrupted request, on the subscription worker.
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let outcome = ComposerRendererActivation.perform(attempt: attempt) { name in
            AXUIElementSetAttributeValue(app, name as CFString, kCFBooleanTrue)
        }
        let retryMilliseconds = Int((outcome.retryAfter ?? 0) * 1000)
        log.notice("Electron accessibility activation result: \(outcome.result.rawValue) pid=\(pid) attempt=\(attempt + 1) retry_ms=\(retryMilliseconds)")
        activation.completed(outcome.result, retryScheduled: outcome.retryAfter != nil, at: ProcessInfo.processInfo.systemUptime)
        if outcome.result == .success {
            DispatchQueue.main.async { [weak self] in self?.onActivated(pid) }
        }
        guard let delay = outcome.retryAfter else { return }
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.pid == pid else { return }
            self.activationRetry = nil
            self.activateRendererAccessibility(pid: pid, attempt: attempt + 1)
        }
        activationRetry = retry
        queue.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    private func scheduleSubscriptionStep() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard observer != nil, !subscriptionWorkScheduled else { return }
        guard let next = plan.next else {
            cancelDeferredCleanup()
            cleanupGate.reset()
            return
        }
        let delay = cleanupDelay(for: next)
        if delay > 0 {
            guard cleanupWork == nil else { return }
            cleanupDeferrals += 1
            let now = ProcessInfo.processInfo.systemUptime
            if now - cleanupNoticeAt >= 5 {
                cleanupNoticeAt = now
                log.notice("Event cleanup yield: delay_ms=\(Int(delay * 1000)) deferred_steps=\(self.cleanupDeferrals) pending=\(self.plan.pendingCount); fresh subscriptions remain immediate")
            }
            let generation = cleanupGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.cleanupGeneration == generation else { return }
                self.cleanupWork = nil
                self.scheduleSubscriptionStep()
            }
            cleanupWork = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
            return
        }
        // A fresh addition cancels a delayed cleanup and takes the original path.
        cancelDeferredCleanup()
        subscriptionWorkScheduled = true
        let generation = subscriptionGeneration
        queue.async { [weak self] in
            guard let self, self.subscriptionGeneration == generation else { return }
            self.subscriptionWorkScheduled = false
            self.updateOneSubscription()
            self.scheduleSubscriptionStep()
        }
    }

    private func updateOneSubscription() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let observer, let change = plan.next else { return }
        // Recheck at execution: interaction may arrive after this task was queued.
        guard cleanupDelay(for: change) == 0 else { return }
        cleanupGate.reset()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let adding: Bool
        let subscription: Plan.Subscription
        switch change {
        case .add(let item):
            adding = true
            subscription = item
        case .remove(let item):
            adding = false
            subscription = item
        }
        // The locator can read these same AX objects concurrently. Never
        // change their per-object timeout here; keep the existing process
        // default instead of leaking a temporary override into a lookup.
        let result = adding
            ? AXObserverAddNotification(observer, subscription.node.element,
                subscription.notification as CFString, Unmanaged.passUnretained(self).toOpaque())
            : AXObserverRemoveNotification(observer, subscription.node.element,
                subscription.notification as CFString)
        let outcome: Plan.Outcome
        if result == .success || (adding && result == .notificationAlreadyRegistered) ||
            (!adding && (result == .notificationNotRegistered || result == .invalidUIElement)) {
            outcome = .applied
            if adding && result == .success { registrationsSinceNotice += 1 }
        } else if result == .notificationUnsupported {
            outcome = .unsupported
        } else {
            // A later locate() updates the desired set and retries. Do not spin
            // or claim a timed-out subscription was successfully installed.
            outcome = .retryLater
        }
        plan.complete(change, outcome: outcome)
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        if elapsed >= 16 {
            log.notice("Event subscription step: elapsed_ms=\(elapsed), adding=\(adding), result=\(result.rawValue), pending=\(self.plan.pendingCount) worker=subscriptions start=\(Int(startedAt * 1000)) end=\(Int(ProcessInfo.processInfo.systemUptime * 1000))")
        }
        if plan.next == nil, registrationsSinceNotice > 0 {
            log.notice("Accessibility event monitor active, new registrations: \(self.registrationsSinceNotice), pending=\(self.plan.pendingCount)")
            registrationsSinceNotice = 0
        }
    }

    private func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        activationRetry?.cancel()
        activationRetry = nil
        activation = ComposerRendererActivation()
        observedGeneration = nil
        cancelDeferredCleanup()
        cleanupGate.reset()
        subscriptionGeneration &+= 1
        subscriptionWorkScheduled = false
        plan.reset()
        registrationsSinceNotice = 0
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        pid = nil
    }
}
