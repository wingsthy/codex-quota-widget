import Foundation
import Darwin
import OSLog

// Diagnostic state only. Never used to decide placement or visibility.
struct MainActivityHistory {
    struct Span {
        let name: String
        let start: TimeInterval
        let end: TimeInterval
        let cpuMS: Double
        func overlap(start: TimeInterval, end: TimeInterval) -> TimeInterval {
            max(0, min(self.end, end) - max(self.start, start))
        }
    }
    let capacity: Int
    private var spans: [Span] = []
    init(capacity: Int) { precondition(capacity > 0); self.capacity = capacity }
    mutating func append(name: String, start: TimeInterval, end: TimeInterval, cpuMS: Double) {
        spans.append(Span(name: name, start: start, end: end, cpuMS: cpuMS))
        if spans.count > capacity { spans.removeFirst(spans.count - capacity) }
    }
    func overlapping(start: TimeInterval, end: TimeInterval) -> [Span] {
        spans.filter { $0.overlap(start: start, end: end) > 0 }
    }
}

// async may start executing on main before it returns on the placement queue.
final class MainDeliveryStamp {
    private let lock = NSLock()
    private var value: TimeInterval?
    func recordReturn(at: TimeInterval) { lock.lock(); value = at; lock.unlock() }
    var returnedAt: TimeInterval? { lock.lock(); defer { lock.unlock() }; return value }
}

final class MainActivityDiagnostics {
    private let log = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "placement")
    private let outputQueue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.diagnostics", qos: .utility)
    private var history = MainActivityHistory(capacity: 256)
    private var loopHistory = MainActivityHistory(capacity: 128)
    private var observer: CFRunLoopObserver?
    private var lastLoop: (name: String, at: TimeInterval, cpu: UInt64)?
    private struct ScheduleTotals {
        var count = 0
        var sum: Double = 0
        var minimum = Double.infinity
        var maximum: Double = 0
    }
    private var scheduleTotals: [String: ScheduleTotals] = [:]
    private var scheduleSummaryAt: [String: TimeInterval] = [:]
    private var scheduleDetailAt: [String: TimeInterval] = [:]
    private var reportedPlacementSubmission = false

    func placementSubmission(prepared: TimeInterval, submit: TimeInterval, returned: TimeInterval?,
                             started: TimeInterval, priorWork: String) {
        precondition(Thread.isMainThread)
        guard !reportedPlacementSubmission || started - prepared >= 0.016 else { return }
        reportedPlacementSubmission = true
        outputQueue.async { [log] in
            let returnedText = returned.map { String(Int($0 * 1000)) } ?? "not-yet-returned"
            let afterReturn = returned.map { started >= $0 ? String(format: "%.3f", (started - $0) * 1000) : "started-before-return" } ?? "unknown"
            log.notice("Placement submission detail: prepared=\(Int(prepared * 1000)) submit=\(Int(submit * 1000)) dispatch_return=\(returnedText) started=\(Int(started * 1000)) pre_submit_ms=\((submit - prepared) * 1000) submit_to_start_ms=\((started - submit) * 1000) after_return_ms=\(afterReturn) prior_work=\(priorWork); submit precedes async, intervals may overlap")
        }
    }

    func reportSchedule(reason: String, created: TimeInterval, due: TimeInterval,
                        fired: TimeInterval, queued: TimeInterval) {
        let late = (fired - due) * 1000
        let entry = (queued - fired) * 1000
        var totals = scheduleTotals[reason, default: ScheduleTotals()]
        totals.count += 1
        totals.sum += late
        totals.minimum = min(totals.minimum, late)
        totals.maximum = max(totals.maximum, late)
        scheduleTotals[reason] = totals
        if totals.count == 1 || fired - scheduleSummaryAt[reason, default: 0] >= 30 {
            scheduleSummaryAt[reason] = fired
            outputQueue.async { [log, totals] in
                log.notice("Placement schedule totals: reason=\(reason) count=\(totals.count) late_min_ms=\(totals.minimum) late_avg_ms=\(totals.sum / Double(totals.count)) late_max_ms=\(totals.maximum)")
            }
        }
        guard late >= 16 || entry >= 16 || reason == "probe32" || reason == "reflow-watch" else { return }
        if reason == "position-watch", entry < 16,
           fired - scheduleDetailAt[reason, default: 0] < 5 { return }
        scheduleDetailAt[reason] = fired
        outputQueue.async { [log] in
            log.notice("Placement schedule detail: reason=\(reason) created=\(Int(created * 1000)) due=\(Int(due * 1000)) fired=\(Int(fired * 1000)) queued=\(Int(queued * 1000)) timer_late_ms=\(late) entry_ms=\(entry)")
        }
    }

    func reportForegroundIdentity(reads: Int, reuses: Int, unavailable: Int) {
        outputQueue.async { [log] in
            log.notice("Foreground identity totals: bundle_reads=\(reads) instance_reuses=\(reuses) unavailable=\(unavailable); frontmost application and placement PID checks remain live")
        }
    }

    func start() {
        precondition(Thread.isMainThread)
        guard observer == nil else { return }
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 0) { [weak self] _, activity in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            if let last = self.lastLoop {
                self.loopHistory.append(name: last.name, start: last.at, end: now,
                    cpuMS: Double(cpu &- last.cpu) / 1_000_000)
            }
            self.lastLoop = ("runloop-\(activity.rawValue)", now, cpu)
        }
        if let observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    func measure<T>(_ name: String, _ body: () -> T) -> T {
        precondition(Thread.isMainThread)
        let start = ProcessInfo.processInfo.systemUptime
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer {
            let end = ProcessInfo.processInfo.systemUptime
            let used = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpu) / 1_000_000
            history.append(name: name, start: start, end: end, cpuMS: used)
            if name.hasPrefix("foreground."), end - start >= 0.016 {
                outputQueue.async { [log] in
                    log.notice("Foreground read detail: part=\(name) start=\(Int(start * 1000)) end=\(Int(end * 1000)) wall_ms=\((end - start) * 1000) cpu_ms=\(used)")
                }
            }
        }
        return body()
    }

    func delivery(ready: TimeInterval, submit: TimeInterval, returned: TimeInterval?, delivered: TimeInterval) {
        precondition(Thread.isMainThread)
        guard delivered - ready >= 0.016 else { return }
        let returnedText = returned.map { String(Int($0 * 1000)) } ?? "not-yet-returned"
        var loops = loopHistory
        if let last = lastLoop {
            loops.append(name: last.name, start: last.at, end: delivered,
                cpuMS: Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- last.cpu) / 1_000_000)
        }
        let activities = Array(history.overlapping(start: ready, end: delivered).suffix(8))
        let loopSpans = Array(loops.overlapping(start: ready, end: delivered).suffix(6))
        outputQueue.async { [log] in
            log.notice("Main handoff detail: ready=\(Int(ready * 1000)) submit=\(Int(submit * 1000)) dispatch_return=\(returnedText) delivered=\(Int(delivered * 1000)); submit is before async call, not a queue insertion timestamp")
            for span in activities {
                log.notice("Main handoff activity: name=\(span.name) start=\(Int(span.start * 1000)) end=\(Int(span.end * 1000)) overlap_ms=\(span.overlap(start: ready, end: delivered) * 1000) span_cpu_ms=\(span.cpuMS)")
            }
            for span in loopSpans {
                log.notice("Main handoff runloop: phase=\(span.name) start=\(Int(span.start * 1000)) end=\(Int(span.end * 1000)) overlap_ms=\(span.overlap(start: ready, end: delivered) * 1000) span_cpu_ms=\(span.cpuMS); spans may nest, CPU covers full span")
            }
        }
    }
}
