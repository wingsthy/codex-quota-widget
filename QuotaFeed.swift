import Darwin
import Foundation
import OSLog

// Limit pending diagnostics and keep system logging off the quota pipe reader
// and main thread. Request scheduling never depends on diagnostic delivery.
final class QuotaDiagnosticLog {
    private let queue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.quota-diagnostics", qos: .utility)
    private let slots: DispatchSemaphore
    private let lock = NSLock()
    private var dropped = 0
    private let write: (String) -> Void
    private var routine = RoutineLogPolicy()
    private var requestStart: String?
    private var requestStartLogged = false

    init(capacity: Int = 64, write: ((String) -> Void)? = nil) {
        precondition(capacity > 0)
        slots = DispatchSemaphore(value: capacity)
        let log = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "quota")
        self.write = write ?? { message in log.notice("\(message)") }
    }

    func record(_ message: String, routineKind: RoutineLogPolicy.Kind? = nil) {
        guard slots.wait(timeout: .now()) == .success else {
            lock.lock(); dropped += 1; lock.unlock()
            return
        }
        queue.async {
            defer { self.slots.signal() }
            self.lock.lock()
            let lost = self.dropped
            self.dropped = 0
            self.lock.unlock()
            if lost > 0 { self.write("Quota diagnostics dropped: count=\(lost)") }
            func number(_ field: String) -> Double? {
                message.range(of: " \(field)=").flatMap {
                    Double(message[$0.upperBound...].prefix(while: { $0 != " " }))
                }
            }
            var kind = routineKind
            let isStart = message.hasPrefix("Quota trace: event=request-start ")
            if isStart {
                self.requestStart = message
                self.requestStartLogged = false
                if message.contains(" in_flight=1 ") { kind = .quotaStart }
            } else if message.hasPrefix("Quota trace: event=request-end ") {
                let duration = number("duration_ms") ?? .infinity
                if message.contains(" outcome=ok"), duration < 1000 {
                    kind = .quotaEnd
                } else if !self.routine.verbose, !self.requestStartLogged, let start = self.requestStart {
                    // Keep the corresponding start when a reply fails or is slow.
                    self.write(start)
                }
                self.requestStart = nil
            }
            let lines = self.routine.lines(message, kind: kind, at: ProcessInfo.processInfo.systemUptime,
                                           sampleMS: number("at_ms"), durationMS: number("duration_ms"),
                                           inFlight: number("in_flight"))
            if isStart { self.requestStartLogged = lines.contains(message) }
            for line in lines {
                self.write(line)
            }
        }
    }
}

// Presentation only: keep the original time on a verified transient failure.
// Neither a failed read nor a repaint can renew the last reading.
struct QuotaReading {
    enum Display {
        case available(QuotaSnapshot, cached: Bool)
        case waiting
        case unavailable
    }
    private(set) var snapshot: QuotaSnapshot?
    private var receivedAt: TimeInterval = 0
    private var failed = false

    mutating func update(_ value: QuotaFeed.Update, uptime: TimeInterval) {
        switch value {
        case .snapshot(let current):
            snapshot = current
            receivedAt = uptime
            failed = false
        case .failure(let retainPrevious):
            failed = true
            if !retainPrevious { snapshot = nil }
        }
    }

    mutating func display(now: TimeInterval, uptime: TimeInterval) -> Display {
        guard let snapshot else { return failed ? .unavailable : .waiting }
        if !failed {
            return now - snapshot.fetched_at <= 90 ? .available(snapshot, cached: false) : .waiting
        }
        // The first window drives the bar; never substitute another bucket
        // when that window expires. Drop expired detail windows as well.
        let validWindows = snapshot.windows.filter {
            $0.remaining_percent != nil && ($0.resets_at ?? 0) > now
        }
        guard now >= snapshot.fetched_at, now - snapshot.fetched_at < 600,
              uptime - receivedAt < 600, let first = snapshot.windows.first,
              first == validWindows.first else {
            self.snapshot = nil
            return .unavailable
        }
        let last = QuotaSnapshot(status: snapshot.status, fetched_at: snapshot.fetched_at, windows: validWindows)
        return .available(last, cached: true)
    }
}

// All lifecycle state and callbacks belong to the main queue. Only the local
// pipe read loop runs in the background. The reader emits sanitized quota data.
final class QuotaFeed {
    enum Update {
        case snapshot(QuotaSnapshot)
        case failure(retainPrevious: Bool)
    }

    enum Record {
        case diagnostic(String?)
        case snapshot(QuotaSnapshot?)
    }

    static func decodeRecord(_ line: Data) -> Record {
        let payload = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        if payload?["type"] as? String == "quota_diagnostic" {
            return .diagnostic(payload.flatMap(diagnosticMessage))
        }
        return .snapshot(try? JSONDecoder().decode(QuotaSnapshot.self, from: line))
    }

    private static func diagnosticMessage(_ payload: [String: Any]) -> String? {
        let events = ["reader-start", "reader-stop", "activity-applied", "refresh-applied",
                      "connection-start", "connection-ready", "connection-closed",
                      "request-start", "request-end", "retry-scheduled", "timeout-source", "timeout-recovered"]
        guard let event = payload["event"] as? String, events.contains(event),
              let active = payload["active"] as? Bool,
              let inFlight = payload["in_flight"] as? Int, inFlight >= 0,
              let at = payload["at_ms"] as? Double, at.isFinite, at >= 0,
              let clock = payload["clock"] as? String,
              ["uptime-raw-ms", "process-monotonic-ms"].contains(clock) else { return nil }
        var fields = ["event=\(event)", "clock=\(clock)", "active=\(active)"]
        let numbers = ["at_ms", "sequence", "reader_pid", "request_id", "in_flight", "duration_ms",
                       "response_ms", "cleanup_ms", "next_read_ms", "next_connect_ms", "server_pid",
                       "controls_received", "coalesced_refreshes", "consecutive_timeouts", "source_records",
                       "episode_ms", "select_ms", "select_calls", "send_ms", "stdout_bytes", "messages",
                       "unmatched_replies", "thread_cpu_ms", "deadline_late_ms"]
        for name in numbers {
            if let number = payload[name] as? NSNumber {
                guard number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
                fields.append("\(name)=\(number.stringValue)")
            }
        }
        for name in ["pending_refresh", "changed", "deferred", "reset_details_excluded", "retain_previous", "server_running"] {
            if let flag = payload[name] as? Bool { fields.append("\(name)=\(flag)") }
        }
        let labels = ["reason": ["startup", "periodic", "refresh", "foreground", "notification", "retry"],
                      "stage": ["initialize", "read", "idle"],
                      "outcome": ["ok", "timeout", "connection-failed", "connection-closed", "rpc-error",
                                  "transient-rpc-error", "auth-unavailable",
                                  "missing-windows", "invalid-response", "launch-failed", "stopped"]]
        for name in ["reason", "stage", "outcome"] {
            if let label = payload[name] as? String, labels[name]?.contains(label) == true {
                fields.append("\(name)=\(label)")
            }
        }
        if let hint = payload["source_hint"] as? String,
           ["unmatched-reply", "stdout-without-reply", "no-stdout-reply"].contains(hint) {
            fields.append("source_hint=\(hint)")
        }
        return "Quota trace: " + fields.joined(separator: " ")
    }

    private let onUpdate: (Update) -> Void
    private let log = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "quota")
    private let diagnostics = QuotaDiagnosticLog()
    private var process: Process?
    private var input: FileHandle?
    private var epoch = UUID()
    private var enabled = false
    private var active = true
    private var restart: DispatchWorkItem?
    private var launchedAt: TimeInterval?
    private var lastLoggedWindows: [QuotaWindow]?

    static func retryDelay(active: Bool, launchedAt: TimeInterval?, now: TimeInterval) -> TimeInterval {
        guard let launchedAt else { return 0 }
        return max(0, launchedAt + (active ? 5 : 60) - now)
    }

    static func decodeFailure(_ line: Data) -> (reason: String, retainPrevious: Bool) {
        guard let payload = try? JSONDecoder().decode(FailurePayload.self, from: line),
              payload.status == "unavailable" else { return ("invalid-response", false) }
        let reasons = ["读取额度超时": "timeout", "Codex 连接失败": "connection-failed",
                       "Codex 已停止响应": "connection-closed", "Codex 未返回额度数据": "rpc-error",
                       "Codex 额度接口暂时不可用": "transient-rpc-error", "Codex 登录不可用": "auth-unavailable",
                       "额度数据不可用": "missing-windows", "额度响应格式异常": "invalid-response",
                       "无法启动 Codex CLI": "launch-failed", "找不到 Codex CLI": "cli-missing"]
        let reason = reasons[payload.message] ?? "invalid-response"
        return (reason, (reason == "timeout" || reason == "transient-rpc-error") && payload.retain_previous == true)
    }

    init(onUpdate: @escaping (Update) -> Void) { self.onUpdate = onUpdate }

    func start(active: Bool) {
        self.active = active
        enabled = true
        recordActivity("start")
        if process == nil { launch() }
    }

    func setActive(_ active: Bool) {
        guard self.active != active else { return }
        self.active = active
        recordActivity("change")
        if enabled && process == nil {
            scheduleReconnect()
        } else {
            send(["active": active, "refresh": active])
        }
    }

    func refresh(forceReconnect: Bool = false) {
        diagnostics.record("Quota control: event=refresh at_ms=\(ProcessInfo.processInfo.systemUptime * 1000) active=\(active) force_reconnect=\(forceReconnect)")
        if process == nil, forceReconnect, enabled {
            scheduleReconnect()
        } else {
            send(["refresh": true])
        }
    }

    func stop() {
        recordActivity("stop")
        enabled = false
        epoch = UUID()
        restart?.cancel()
        restart = nil
        try? input?.close()
        input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    private func recordActivity(_ event: String) {
        diagnostics.record("Quota activity: source=native event=\(event) clock=uptime-raw-ms at_ms=\(ProcessInfo.processInfo.systemUptime * 1000) active=\(active) reader_present=\(process != nil)")
    }

    private func send(_ command: [String: Bool]) {
        guard let input, let process, process.isRunning,
              var data = try? JSONSerialization.data(withJSONObject: command) else { return }
        data.append(10)
        try? input.write(contentsOf: data)
    }

    private func launch() {
        guard enabled, process == nil else { return }
        guard let script = Bundle.main.url(forResource: "quota_reader", withExtension: "py") else {
            onUpdate(.failure(retainPrevious: false))
            return
        }
        // A closed child pipe becomes a recoverable error, not a helper exit.
        signal(SIGPIPE, SIG_IGN)
        launchedAt = ProcessInfo.processInfo.systemUptime
        let child = Process()
        let output = Pipe()
        let commands = Pipe()
        let runtime: PythonRuntime.Launch
        do {
            runtime = try PythonRuntime.resolve(
                resources: script.deletingLastPathComponent(),
                bundled: Bundle.main.object(forInfoDictionaryKey: "QuotaBundledPython") as? Bool == true,
                environment: ProcessInfo.processInfo.environment)
        } catch {
            onUpdate(.failure(retainPrevious: false))
            scheduleReconnect()
            return
        }
        child.executableURL = runtime.executable
        child.arguments = runtime.arguments + [script.path, "--watch"]
        child.environment = runtime.environment
        child.standardInput = commands
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let token = UUID()
        epoch = token
        do {
            try child.run()
        } catch {
            disconnected(token: token)
            return
        }
        process = child
        input = commands.fileHandleForWriting
        send(["active": active])
        log.notice("Quota connection started: foreground_interval=5s, background_interval=60s, request_timeout=4s, foreground_failure_cadence=5s")
        let diagnosticLog = diagnostics
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reader = output.fileHandleForReading
            var buffer = Data()
            while true {
                // This dispatch block lives until the reader exits. Drain
                // Foundation's temporary data and JSON objects before the next
                // blocking read instead of keeping an entire session's worth.
                let shouldContinue = autoreleasepool {
                    let chunk = reader.availableData
                    guard !chunk.isEmpty else { return false }
                    buffer.append(chunk)
                    if buffer.count > 2_000_000 {
                        if child.isRunning { child.terminate() }
                        return false
                    }
                    while let newline = buffer.firstIndex(of: 10) {
                        let line = Data(buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        guard !line.isEmpty else { continue }
                        let record = Self.decodeRecord(line)
                        if case .diagnostic(let message) = record {
                            if let message { diagnosticLog.record(message) }
                            continue
                        }
                        guard case .snapshot(let value) = record else { continue }
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.enabled, self.epoch == token else { return }
                            if let value, value.status == "ok", !value.windows.isEmpty {
                                let percent = value.windows.first?.remaining_percent ?? -1
                                let unchanged = self.lastLoggedWindows == value.windows
                                self.lastLoggedWindows = value.windows
                                self.diagnostics.record("Quota updated: remaining=\(percent), fetched_at=\(value.fetched_at)",
                                                        routineKind: unchanged ? .quotaUnchanged : nil)
                                self.onUpdate(.snapshot(value))
                            } else {
                                let (reason, retainPrevious) = Self.decodeFailure(line)
                                self.lastLoggedWindows = nil
                                self.diagnostics.record("Quota refresh unavailable: reason=\(reason); reader retries on polling cadence")
                                self.onUpdate(.failure(retainPrevious: retainPrevious))
                            }
                        }
                    }
                    return true
                }
                if !shouldContinue { break }
            }
            child.waitUntilExit()
            try? reader.close()
            DispatchQueue.main.async { [weak self] in self?.disconnected(token: token) }
        }
    }

    private func disconnected(token: UUID) {
        guard enabled, epoch == token else { return }
        try? input?.close()
        input = nil
        process = nil
        onUpdate(.failure(retainPrevious: false))
        scheduleReconnect()
    }

    private struct FailurePayload: Decodable {
        let status: String
        let message: String
        let retain_previous: Bool?
    }

    private func scheduleReconnect() {
        guard enabled, process == nil else { return }
        restart?.cancel()
        let delay = Self.retryDelay(active: active, launchedAt: launchedAt,
                                    now: ProcessInfo.processInfo.systemUptime)
        log.notice("Quota connection retry in \(delay)s")
        let work = DispatchWorkItem { [weak self] in
            self?.restart = nil
            self?.launch()
        }
        restart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
