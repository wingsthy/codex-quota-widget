import Foundation
import OSLog
import CoreFoundation

struct DiagnosticConfiguration {
    let debugDeadline: TimeInterval?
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

// Strict public event vocabulary. Raw messages never enter default logs.
enum PublicDiagnosticEvent {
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
        if message.hasPrefix("Quota connection started:") { return fields("quota-started") }
        if message.hasPrefix("Quota activity:") {
            return state("activity", value("active") ?? "unknown", allowed: ["true", "false"])
        }
        if message.hasPrefix("Quota updated:") { return state("quota-status", "available", allowed: ["available"]) }
        if message.hasPrefix("Quota refresh unavailable:") {
            return state("quota-status", value("reason") ?? "unknown", allowed: ["timeout", "connection-failed", "connection-closed", "rpc-error", "transient-rpc-error", "auth-unavailable", "missing-windows", "invalid-response", "launch-failed", "cli-missing"])
        }
        if message.hasPrefix("Overlay placement: ") {
            return state("placement", String(message.dropFirst("Overlay placement: ".count)), allowed: ["aligned", "obstructed", "indicatorUnavailable", "mainIndicatorUnavailable", "waitingForPermission", "windowUnavailable", "permissionRequired", "notRunning"])
        }
        if message.hasPrefix("Overlay placement reason: ") {
            return state("placement-reason", String(message.dropFirst("Overlay placement reason: ".count)),
                allowed: ["ax-interrupted", "editor-missing", "anchor-missing", "pair-mismatch",
                          "model-hit-unavailable", "model-hit-mismatch", "model-hit-unconfirmed", "no-free-gap"])
        }
        if message.hasPrefix("Main composer covered: ") {
            return ["retained-position", "sidebar-at-model", "sidebar-only-search", "sidebar-at-overlay"]
                .contains(String(message.dropFirst("Main composer covered: ".count)))
                ? state("placement-reason", "sidebar-covered", allowed: ["sidebar-covered"]) : nil
        }
        if message.hasPrefix("Overlay presentation:") { return fields("presentation", flags: ["ordered", "on_screen"]) }
        if message.hasPrefix("Overlay attachment:") {
            let mode = message.dropFirst("Overlay attachment: ".count).prefix(while: { $0 != "," })
            return state("attachment", String(mode), allowed: ["native-ring", "model-button", "question-card"])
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
        let key = kind + ":" + (kind == "placement-reason" ? state : event["kind"] ?? "")
        lock.lock()
        if let previous = repeats[key], previous.state == state, now - previous.at < configuration.summaryInterval,
           !["routine-summary", "timeout-source", "timeout-recovered", "presentation", "permission", "diagnostics-dropped"].contains(event["event"]!) {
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
