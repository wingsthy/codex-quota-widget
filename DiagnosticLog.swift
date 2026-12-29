import Foundation
import Combine
import OSLog
import CoreFoundation

struct DiagnosticConfiguration {
    let debugDeadline: TimeInterval?
    let placementRecoveryDeadline: TimeInterval?
    let summaryInterval: TimeInterval

    init(values: [String: Any] = [:], uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        func number(_ key: String) -> Double? {
            guard let value = values[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite else { return nil }
            return value.doubleValue
        }
        let debug = values["level"] as? String == "debug" || values["verbose"] as? Bool == true
        let minutes = number("debugMinutes") ?? 30
        debugDeadline = debug ? uptime + min(60, max(1, minutes)) * 60 : nil
        let recoveryMinutes = number("placementRecoveryMinutes") ?? 0
        placementRecoveryDeadline = recoveryMinutes > 0 ? uptime + min(60, max(1, recoveryMinutes)) * 60 : nil
        let interval = number("summarySeconds") ?? 300
        summaryInterval = min(3600, max(300, interval))
    }

    func debugEnabled(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        debugDeadline.map { uptime < $0 } ?? false
    }

    static let current: DiagnosticConfiguration = {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Codex Quota Overlay/diagnostics.json")
        guard let size = try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 4096,
              let file = try? FileHandle(forReadingFrom: path) else { return .init() }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 4097), data.count <= 4096,
              let values = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .init() }
        return .init(values: values)
    }()
}

// Owned by the main queue. Placement lookups receive an immutable session.
final class PlacementRecoveryCapture: ObservableObject {
    struct Session: Equatable {
        let deadline: TimeInterval
        private let id = UUID()
    }

    @Published private(set) var session: Session?
    private var expiration: DispatchWorkItem?

    init(deadline: TimeInterval? = nil) {
        if let deadline, deadline > ProcessInfo.processInfo.systemUptime {
            begin(until: deadline)
        }
    }

    deinit { expiration?.cancel() }

    func activeSession(at uptime: TimeInterval) -> Session? {
        guard let session, uptime < session.deadline else { return nil }
        return session
    }

    func start() {
        let now = ProcessInfo.processInfo.systemUptime
        guard activeSession(at: now) == nil else { return }
        begin(until: now + 15 * 60)
    }

    func stop() {
        expiration?.cancel()
        expiration = nil
        session = nil
    }

    private func begin(until deadline: TimeInterval) {
        let capture = Session(deadline: deadline)
        session = capture
        scheduleExpiration(of: capture)
    }

    private func scheduleExpiration(of capture: Session) {
        expiration?.cancel()
        let remaining = max(0, capture.deadline - ProcessInfo.processInfo.systemUptime)
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.session == capture else { return }
            if self.activeSession(at: ProcessInfo.processInfo.systemUptime) == nil {
                self.stop()
            } else {
                self.scheduleExpiration(of: capture)
            }
        }
        expiration = item
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: item)
    }
}

enum PlacementRejection: String, CaseIterable {
    case axInterrupted = "ax-interrupted"
    case editorMissing = "editor-missing"
    case anchorMissing = "anchor-missing"
    case pairMismatch = "pair-mismatch"
    case modelHitUnavailable = "model-hit-unavailable"
    case modelHitMismatch = "model-hit-mismatch"
    case modelHitUnconfirmed = "model-hit-unconfirmed"
    case noFreeGap = "no-free-gap"
    case sidebarCovered = "sidebar-covered"
    case menuCovered = "menu-covered"
}

// Main-thread summary only. The existing UI tick and validated lookups drive
// this monitor; it neither probes AX nor changes the placement retry schedule.
struct PlacementEditorScan {
    let candidates: Int
    let accepted: Int
    let secondary: Bool
}

struct PlacementGapMonitor {
    private var lastScan: PlacementEditorScan?
    private var start: TimeInterval?
    private var reported = false
    private var misses = 0
    private var retries = 0
    private var longest = 0
    private var rejection: PlacementRejection?

    var isTracking: Bool { start != nil }
    mutating func reset() { self = Self() }

    mutating func miss(at now: TimeInterval, reason: PlacementRejection?, retry: Bool, durationMS: Int,
                       scan: PlacementEditorScan? = nil) {
        if reason == .sidebarCovered || reason == .menuCovered || reason == .noFreeGap {
            reset()
            return
        }
        if start == nil { start = now }
        if let scan { lastScan = scan }
        misses += 1
        if retry { retries += 1 }
        longest = max(longest, durationMS)
        rejection = reason
    }

    mutating func check(at now: TimeInterval, realigned: Bool = false) -> String? {
        defer { if realigned { reset() } }
        guard let start, now - start > 2, !reported || realigned else { return nil }
        reported = true
        let reason = rejection.map { " reason=\($0.rawValue)" } ?? ""
        let state = realigned ? "realigned" : "missing"
        let evidence = lastScan.map {
            " editor_seen=\($0.candidates) editor_valid=\($0.accepted) secondary_seen=\($0.secondary ? 1 : 0)"
        } ?? ""
        return "Placement gap: state=\(state) episode_ms=\(Int((now - start) * 1000)) count=\(misses) attempt=\(retries) duration_max_ms=\(longest)\(reason)\(evidence)"
    }
}

// Strict public event vocabulary. Raw messages never enter default logs.
enum PublicDiagnosticEvent {
    private static let placementRejections = PlacementRejection.allCases.map(\.rawValue)

    static func from(_ message: String) -> [String: String]? {
        func value(_ key: String) -> String? {
            guard let range = message.range(of: key + "=") else { return nil }
            return String(message[range.upperBound...].prefix(while: { $0.isLetter || $0.isNumber || "-._".contains($0) }))
        }
        func fields(_ event: String, numbers: [String] = [], flags: [String] = []) -> [String: String] {
            var result = ["type": "quota-overlay-event", "event": event]
            for key in numbers {
                if let text = value(key), let n = Double(text), n.isFinite, n >= 0, n <= 1e12 {
                    result[key] = text
                }
            }
            for key in flags { if let text = value(key), ["true", "false"].contains(text) { result[key] = text } }
            return result
        }
        func state(_ event: String, _ text: String, allowed: [String]) -> [String: String]? {
            guard allowed.contains(text) else { return nil }
            return ["type": "quota-overlay-event", "event": event, "state": text]
        }
        if message.hasPrefix("Accessibility authorization at launch: ") {
            return state("permission", String(message.dropFirst("Accessibility authorization at launch: ".count)), allowed: ["true", "false"])
        }
        if message.hasPrefix("Overlay instance: ") {
            return state("overlay-instance", String(message.dropFirst("Overlay instance: ".count)), allowed: ["duplicate-blocked", "lock-unavailable"])
        }
        if message.hasPrefix("Quota connection started:") {
            return fields("quota-started", numbers: ["foreground_interval_s", "background_interval_s", "request_timeout_s", "first_read_timeout_s"])
        }
        if message.hasPrefix("Quota activity:") {
            return state("activity", value("active") ?? "unknown", allowed: ["true", "false"])
        }
        if message == "Quota restart cache restored" {
            return state("quota-status", "restored", allowed: ["restored"])
        }
        if message.hasPrefix("Quota updated:") { return state("quota-status", "available", allowed: ["available"]) }
        if message.hasPrefix("Quota refresh unavailable:") {
            return state("quota-status", value("reason") ?? "unknown", allowed: ["timeout", "connection-failed", "connection-closed", "rpc-error", "transient-rpc-error", "rate-limited", "auth-unavailable", "missing-windows", "invalid-response", "launch-failed", "cli-missing"])
        }
        if message.hasPrefix("Quota trace: event=retry-scheduled "), let outcome = value("outcome"),
           ["timeout", "rate-limited"].contains(outcome) {
            var record = fields("quota-backoff", numbers: ["backoff_ms"])
            guard record["backoff_ms"] != nil else { return nil }
            record["state"] = outcome
            return record
        }
        if message.hasPrefix("Overlay placement: ") {
            return state("placement", String(message.dropFirst("Overlay placement: ".count)), allowed: ["aligned", "obstructed", "indicatorUnavailable", "mainIndicatorUnavailable", "waitingForPermission", "windowUnavailable", "permissionRequired", "notRunning"])
        }
        if message.hasPrefix("Overlay placement reason: ") {
            return state("placement-reason", String(message.dropFirst("Overlay placement reason: ".count)),
                allowed: placementRejections)
        }
        if message.hasPrefix("Main composer covered: ") {
            return ["retained-position", "sidebar-at-model", "sidebar-only-search", "sidebar-at-overlay", "sidebar-at-question-card"]
                .contains(String(message.dropFirst("Main composer covered: ".count)))
                ? state("placement-reason", "sidebar-covered", allowed: ["sidebar-covered"]) : nil
        }
        if message.hasPrefix("Overlay presentation:") { return fields("presentation", flags: ["ordered", "on_screen"]) }
        if message.hasPrefix("Placement window:") {
            guard let reason = value("state"), var event = state("placement-window", reason,
                allowed: ["translated", "unconfirmed"]) else { return nil }
            if reason == "translated" {
                for key in ["dx", "dy"] {
                    if let text = value(key), let delta = Double(text), let n = Int(exactly: delta),
                       (-32768...32768).contains(n) { event[key] = String(n) }
                }
            }
            return event
        }
        if message.hasPrefix("Placement drift:") {
            guard let reason = value("state"), var event = state("placement-drift", reason,
                allowed: ["editor-moved", "model-moved", "ring-moved", "retained-mismatch", "pair-mismatch", "recheck-missing"]) else { return nil }
            for key in ["anchor_x", "anchor_y", "live_x", "live_y", "bar_x", "bar_y"] {
                if let text = value(key), let n = Int(text), (-32768...32768).contains(n) {
                    event[key] = String(n)
                }
            }
            return event
        }
        if message.hasPrefix("Placement gap:") {
            guard let phase = value("state"), ["missing", "realigned"].contains(phase) else { return nil }
            var event = fields("placement-gap", numbers: ["episode_ms", "count", "attempt", "duration_max_ms",
                                                        "editor_seen", "editor_valid", "secondary_seen"])
            event["state"] = phase
            if let reason = value("reason"), placementRejections.contains(reason) { event["reason"] = reason }
            return event
        }
        if message.hasPrefix("Placement recovery:") {
            guard let phase = value("phase"), ["scheduled", "fired", "cancelled", "skipped", "stopped", "result"].contains(phase) else { return nil }
            var event = fields("placement-recovery", numbers: ["episode", "attempt", "episode_ms", "delay_ms", "late_ms", "queue_ms", "read_ms", "handoff_ms", "count", "gap_points", "gap_hits", "menu_candidates", "menu_bounds"],
                               flags: ["editor", "fresh_anchor", "interrupted", "sidebar", "searching", "ordered", "periodic", "menu_opened", "menu_closed"])
            event["state"] = phase
            if phase == "result" {
                // Local correlation with WindowServer observations. These fields are omitted from exported reports.
                let numbers = ["lookup_at_ms", "result_at_ms", "window_generation"]
                let flags = ["sidebar_hit", "card_motion", "card_editor_found"]
                let observation = fields("placement-recovery", numbers: numbers, flags: flags)
                for key in numbers + flags { event[key] = observation[key] }
            }
            let allowed = [
                "trigger": ["request", "ax", "periodic", "recovery", "position-watch", "reflow-watch", "probe32", "anchor-watch", "manual-placement"],
                "menu_probe": ["toolbar", "content", "retained", "event"],
                "anchor": ["native-ring", "model-button", "none"],
                "question": ["footer-empty", "footer-partial", "actions-unverified", "container-missing", "container-depth", "container-height", "container-bounds",
                             "scan-limited", "hit-ancestor", "controls-missing", "hit-missing", "hit-mismatch", "sidebar", "clearance",
                             "confirmed-live", "confirmed-discovered", "confirmed-system"],
                "outcome": ["aligned", "retained", "windowUnavailable", "indicatorUnavailable", "mainIndicatorUnavailable", "obstructed", "modelVisibilityUnconfirmed"],
                "reason": ["new-request", "not-frontmost", "permission", "in-flight", "different-pid", "result-invalidated", "superseded", "deadline", "display-mode"] + placementRejections
            ]
            for (key, values) in allowed {
                if let text = value(key), values.contains(text) { event[key] = text }
            }
            return event
        }
        if message.hasPrefix("Overlay attachment:") {
            let mode = message.dropFirst("Overlay attachment: ".count).prefix(while: { $0 != "," })
            return state("attachment", String(mode),
                         allowed: ["native-ring", "model-button", "question-card", "question-card-without-footer"])
        }
        if message.hasPrefix("Background visibility: state=") {
            return state("background", value("state") ?? "unknown", allowed: ["visible", "visible-screen-overlay-verified", "covered", "screen-overlay-unconfirmed", "fallback-layout-or-space-change", "fallback-exposure-budget", "fallback-query-budget", "fallback-anchor-unconfirmed", "fallback-no-foreground-lease", "fallback-stale-check", "fallback-ordering-unconfirmed", "fallback-screen-overlay-occluded", "fallback-offscreen", "fallback-windowMissing", "fallback-geometryChanged", "fallback-unavailable", "fallback-app-unavailable", "fallback-state-changed", "fallback-ambiguous", "fallback-ordering"])
        }
        if message.hasPrefix("Routine log summary:") {
            guard let kind = value("kind"), ["quotaStart", "quotaEnd", "quotaUnchanged", "placementAligned", "placementWork", "placementIdentity"].contains(kind) else { return nil }
            var result = fields("routine-summary", numbers: ["count", "elapsed_ms", "gap_min_ms", "gap_max_ms", "duration_max_ms", "in_flight_max"])
            result["kind"] = kind
            return result
        }
        if message.hasPrefix("Quota trace: event=timeout-source ") {
            var result = fields("timeout-source", numbers: ["consecutive_timeouts", "source_records", "select_ms", "select_calls", "send_ms", "stdout_bytes", "messages", "unmatched_replies", "thread_cpu_ms", "deadline_late_ms"], flags: ["server_running"])
            if let hint = value("source_hint"), ["no-stdout-reply", "stdout-without-reply", "unmatched-reply"].contains(hint) { result["source_hint"] = hint }
            if let stage = value("stage"), ["read", "initialize", "idle"].contains(stage) { result["stage"] = stage }
            return result
        }
        if message.hasPrefix("Quota trace: event=timeout-recovered ") { return fields("timeout-recovered", numbers: ["consecutive_timeouts", "source_records", "episode_ms"]) }
        let slow: [(String, String)] = [("Placement slow pass:", "lookup-slow"), ("Placement main detail:", "presentation-slow"), ("Anchor read detail:", "anchor-slow"), ("Overlay draw slow:", "draw-slow")]
        if let event = slow.first(where: { message.hasPrefix($0.0) })?.1 {
            return fields(event, numbers: ["elapsed_ms", "max_call_ms", "wall_ms", "cpu_ms", "read_wall_ms", "non_read_wall_ms"])
        }
        if message.hasPrefix("Quota diagnostics dropped:") || message.hasPrefix("Placement diagnostics dropped:") { return fields("diagnostics-dropped", numbers: ["count", "capacity"]) }
        if message.hasPrefix("Appearance updated,") { return fields("appearance-updated") }
        return nil
    }
}

// No extra timers, system queries or worker queues. Fixed event vocabulary
// bounds repeat suppression; unrelated locator/recovery state is never read.
final class DiagnosticLog {
    private let logger: Logger
    private let configuration: DiagnosticConfiguration
    private let write: ((String) -> Void)?
    private let lock = NSLock()
    private var repeats: [String: (state: String, at: TimeInterval, count: Int)] = [:]

    init(subsystem: String, category: String, configuration: DiagnosticConfiguration = .current,
         write: ((String) -> Void)? = nil) {
        logger = Logger(subsystem: subsystem, category: category)
        self.configuration = configuration
        self.write = write
    }

    func notice(_ message: @autoclosure () -> String) { emit(message(), error: false) }
    func error(_ message: @autoclosure () -> String) { emit(message(), error: true) }

    private func emit(_ message: String, error: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if configuration.debugEnabled(at: now) {
            logger.notice("Debug detail: \(message, privacy: .public)")
        }
        var event = PublicDiagnosticEvent.from(message)
        if event == nil, error { event = ["type": "quota-overlay-event", "event": "operation-error"] }
        guard var event else { return }
        let state = event["state"] ?? event["source_hint"] ?? ""
        let kind = event["event"]!
        let key = kind + ":" + (kind == "placement-reason" || kind == "placement-drift" ? state : event["kind"] ?? "")
        lock.lock()
        if let previous = repeats[key], previous.state == state, now - previous.at < configuration.summaryInterval,
           !["routine-summary", "timeout-source", "timeout-recovered", "quota-backoff", "presentation", "permission", "diagnostics-dropped", "placement-recovery", "placement-gap"].contains(kind) {
            repeats[key] = (state, previous.at, previous.count + 1)
            lock.unlock()
            return
        }
        if let previous = repeats[key], previous.state == state, previous.count > 0 { event["repeated"] = String(previous.count) }
        repeats[key] = (state, now, 0)
        lock.unlock()
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        if let write { write(text) }
        else if error { logger.error("\(text, privacy: .public)") }
        else { logger.notice("\(text, privacy: .public)") }
    }
}
