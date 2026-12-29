import Darwin
import Foundation
import Network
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
    private static let freshLifetime: TimeInterval = 90
    private static let cacheLifetime: TimeInterval = 600

    private struct Period: Hashable {
        let bucket: String
        let minutes: Int?

        init(_ window: QuotaWindow) {
            bucket = window.bucket
            minutes = window.window_minutes
        }
    }

    enum Display {
        case available(QuotaSnapshot, cached: Bool)
        case waiting
        case checkingAccount
        case unavailable
    }
    private(set) var snapshot: QuotaSnapshot?
    private var receivedAt: TimeInterval = 0
    private var latestPresentedAt: TimeInterval?
    private var latestObservedResets: [Period: TimeInterval] = [:]
    private var retryUptime: TimeInterval?
    private var checkingAccount = false
    private var restored = false
    private var isCached: Bool { restored || failure != nil }
    private(set) var failure: QuotaFeed.FailureReason?

    mutating func update(_ value: QuotaFeed.Update, uptime: TimeInterval) {
        switch value {
        case .restored(let current):
            if let snapshot, snapshot.fetched_at >= current.fetched_at { return }
            update(.snapshot(current), uptime: uptime)
            restored = true
        case .snapshot(let current):
            restored = false
            rememberObservedResets()
            snapshot = current.replacingWindows(current.windows.map { window in
                guard let reset = window.resetDate?.timeIntervalSince1970,
                      let latest = latestObservedResets[Period(window)], reset <= latest else { return window }
                return window.markingResetDue()
            })
            receivedAt = uptime
            latestPresentedAt = nil
            failure = nil
            retryUptime = nil
            checkingAccount = false
        case .retryDelay(let delay):
            if failure == .timeout { retryUptime = uptime + delay }
        case .failure(let retainPrevious, let reason, let retryDelay):
            failure = reason
            retryUptime = retryDelay.map { uptime + $0 }
            checkingAccount = false
            if reason == .login || reason == .apiKey {
                latestObservedResets.removeAll()
                discardSnapshot(keepingObservedResets: false)
            } else if !retainPrevious {
                discardSnapshot()
            }
        case .accountChanged(let loggedOut):
            discardSnapshot(keepingObservedResets: false)
            latestObservedResets.removeAll()
            failure = loggedOut ? .login : nil
            checkingAccount = !loggedOut
            if loggedOut { retryUptime = nil }
        }
    }

    private mutating func rememberObservedResets() {
        // Keep the most recent confirmed reset for each window in this login
        // epoch. Older responses must neither revive nor move it backwards.
        guard let latestPresentedAt, let snapshot else { return }
        for window in snapshot.windows {
            if let reset = window.resetDate?.timeIntervalSince1970, reset <= latestPresentedAt {
                let period = Period(window)
                latestObservedResets[period] = max(latestObservedResets[period, default: reset], reset)
            }
        }
    }

    private mutating func discardSnapshot(keepingObservedResets: Bool = true) {
        if keepingObservedResets { rememberObservedResets() }
        snapshot = nil
        restored = false
        latestPresentedAt = nil
    }

    func estimatedRetry(at now: Date, uptime: TimeInterval) -> Date? {
        guard let retryUptime, retryUptime > uptime else { return nil }
        return now.addingTimeInterval(retryUptime - uptime)
    }

    private func remainingLifetime(of current: QuotaSnapshot, now: TimeInterval, uptime: TimeInterval) -> TimeInterval {
        guard now >= current.fetched_at else { return 0 }
        let lifetime = isCached ? Self.cacheLifetime : Self.freshLifetime
        return lifetime - max(now - current.fetched_at, uptime - receivedAt)
    }

    func nextPresentationChange(at now: Date, uptime: TimeInterval) -> Date? {
        guard let snapshot else { return nil }
        let remaining = remainingLifetime(of: snapshot, now: now.timeIntervalSince1970, uptime: uptime)
        guard remaining > 0 else { return nil }
        let expires = now.addingTimeInterval(remaining)
        let presentedThrough = Date(timeIntervalSince1970: max(now.timeIntervalSince1970, latestPresentedAt ?? 0))
        let nextReset = snapshot.windows.compactMap { window -> Date? in
            let state = window.displayState(at: presentedThrough)
            return state.resetDue ? nil : state.resetDate
        }.min()
        let nextBudget = !isCached ? snapshot.windows.compactMap { window -> Date? in
            guard let reset = window.resetDate, reset > presentedThrough else { return nil }
            return QuotaDailyBudget.nextTransition(for: window, at: now)
        }.min() : nil
        return min(nextReset ?? expires, nextBudget ?? expires, expires)
    }

    mutating func launchReading(at now: Date, uptime: TimeInterval) -> QuotaLaunchStatus.Reading {
        if failure != nil { return .unavailable }
        guard case .available(let current, cached: false) = display(now: now.timeIntervalSince1970, uptime: uptime),
              current.hasUsableWindow(at: now) else { return .checking }
        return .available
    }

    mutating func display(now: TimeInterval, uptime: TimeInterval) -> Display {
        if checkingAccount { return .checkingAccount }
        guard let snapshot else { return failure == nil ? .waiting : .unavailable }
        guard remainingLifetime(of: snapshot, now: now, uptime: uptime) > 0 else {
            // A fresh value can still qualify for a later verified failure.
            if !isCached { return .waiting }
            discardSnapshot()
            return .unavailable
        }
        // A clock correction cannot revive a reset already shown in this snapshot.
        let presentedThrough = max(now, latestPresentedAt ?? now)
        latestPresentedAt = presentedThrough
        let cached = isCached
        if !cached && presentedThrough == now { return .available(snapshot, cached: false) }
        let windows = snapshot.windows.map { window -> QuotaWindow in
            if let reset = window.resetDate?.timeIntervalSince1970 {
                return reset > now && reset <= presentedThrough ? window.markingResetDue() : window
            }
            // A cached window without a reset time cannot establish validity.
            guard cached else { return window }
            return QuotaWindow(bucket: window.bucket, label: window.label, window_minutes: window.window_minutes,
                               remaining_percent: nil, resets_at: nil)
        }
        if !cached { return .available(snapshot.replacingWindows(windows), cached: false) }
        let last = QuotaSnapshot(status: snapshot.status, fetched_at: snapshot.fetched_at,
                                 windows: windows, plan_type: snapshot.plan_type)
        return .available(last, cached: true)
    }
}

// All lifecycle state and callbacks belong to the main queue. Only the local
// pipe read loop runs in the background. The reader emits sanitized quota data.
final class QuotaFeed {
    enum Source {
        case desktop, standalone, custom, unspecified

        init(environment: [String: String]) {
            switch environment[CodexCLIConfiguration.sourceKey] {
            case "desktop": self = .desktop
            case "standalone": self = .standalone
            case "custom": self = .custom
            default: self = .unspecified
            }
        }

        func label(in language: QuotaLanguage) -> String {
            switch self {
            case .desktop: return language.text("客户端内置 CLI", "Bundled Codex CLI")
            case .standalone: return language.text("独立 CLI", "Standalone Codex CLI")
            case .custom: return language.text("自选 CLI", "Selected Codex CLI")
            case .unspecified: return "Codex CLI"
            }
        }
    }

    private(set) var source = Source.unspecified
    private var hasRepairedSource = false

    enum FailureReason: String {
        case login = "auth-unavailable"
        case apiKey = "api-key"
        case cliMissing = "cli-missing"
        case cliLaunch = "launch-failed"
        case timeout
        case rateLimited = "rate-limited"
        case unavailable

        var presentation: (label: String, detail: String)? { presentation(in: .chinese) }

        func presentation(in language: QuotaLanguage) -> (label: String, detail: String)? {
            switch self {
            case .apiKey: return ("API Key", language.text("当前使用 API Key 登录，无法读取 ChatGPT 套餐额度。", "API key sign-in does not provide ChatGPT plan quota."))
            case .login: return (language.text("登录不可用", "Sign-in required"),
                                language.text("请确认已选的 Codex CLI 使用 ChatGPT 登录，然后重新读取额度。",
                                              "Sign in to the selected Codex CLI with ChatGPT, then refresh quota."))
            case .cliMissing, .cliLaunch:
                return (language.text("CLI 不可用", "CLI unavailable"),
                        language.text("请选择一个可以运行的 Codex CLI。", "Choose a working Codex CLI."))
            case .timeout: return (language.text("读取超时", "Request timed out"),
                                  language.text("额度请求超时，正在自动重试。", "The quota request timed out and will retry automatically."))
            case .rateLimited: return (language.text("查询限流", "Rate limited"),
                                      language.text("额度接口返回限流，稍后自动重试。", "The quota service is rate limiting requests. It will retry later."))
            case .unavailable: return nil
            }
        }
    }

    enum Update {
        case retryDelay(TimeInterval)
        case restored(QuotaSnapshot)
        case snapshot(QuotaSnapshot)
        case failure(retainPrevious: Bool, reason: FailureReason = .unavailable, retryDelay: TimeInterval? = nil)
        case accountChanged(loggedOut: Bool)
    }

    enum ManualRefreshResult: Equatable {
        case updated
        case creditDetails([QuotaResetCredit]?)
        case cooldown
        case deferred
        case retryAfter(TimeInterval)
        case reconnecting
        case failed(FailureReason)
    }

    struct PendingManualRefresh {
        let id = UUID()
        let creditDetails: Bool
        let completion: (ManualRefreshResult) -> Void
        private var quotaObserver: ((ManualRefreshResult) -> Void)?

        init(creditDetails: Bool, completion: @escaping (ManualRefreshResult) -> Void) {
            self.creditDetails = creditDetails
            self.completion = completion
        }

        // A detail read includes the quota snapshot. One button press can observe
        // its result without sending another command or taking over its request ID.
        mutating func joinQuotaRead(_ observer: @escaping (ManualRefreshResult) -> Void) -> Bool {
            guard creditDetails, quotaObserver == nil else { return false }
            quotaObserver = observer
            return true
        }

        func finish(_ result: ManualRefreshResult) {
            completion(result)
            if case .creditDetails = result { quotaObserver?(.updated) }
            else { quotaObserver?(result) }
        }
    }

    enum Record {
        case retryDelay(TimeInterval)
        case restored(QuotaSnapshot)
        case diagnostic(String?)
        case snapshot(QuotaSnapshot?)
        case manualRefresh(UUID, ManualRefreshResult)
        case accountChanged(loggedOut: Bool)
        case usageIdentity(requestID: Int, accountKey: String?)
    }

    static func decodeRecord(_ line: Data) -> Record {
        let payload = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        if payload?["type"] as? String == "quota_restored" {
            guard let value = try? JSONDecoder().decode(QuotaSnapshot.self, from: line),
                  value.status == "ok", !value.windows.isEmpty else { return .diagnostic(nil) }
            return .restored(value)
        }
        if payload?["type"] as? String == "quota_diagnostic" {
            return .diagnostic(payload.flatMap(diagnosticMessage))
        }
        if payload?["type"] as? String == "quota_retry_delay" {
            guard let value = payload?["retry_in_seconds"] as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID(),
                  (0...300).contains(value.doubleValue) else { return .diagnostic(nil) }
            return .retryDelay(value.doubleValue)
        }
        if payload?["type"] as? String == "quota_account_changed" {
            guard let loggedOut = payload?["logged_out"] as? Bool else { return .diagnostic(nil) }
            return .accountChanged(loggedOut: loggedOut)
        }
        if payload?["type"] as? String == "quota_usage_identity" {
            guard let id = payload?["request_id"] as? Int, id > 0 else { return .diagnostic(nil) }
            let key = QuotaSnapshot.validUsageAccount(payload?["account_key"] as? String)
            return .usageIdentity(requestID: id, accountKey: key)
        }
        if payload?["type"] as? String == "quota_refresh_feedback" {
            guard let id = (payload?["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let outcome = payload?["outcome"] as? String else { return .diagnostic(nil) }
            switch outcome {
            case "ok": return .manualRefresh(id, .updated)
            case "credit-details":
                struct CreditReply: Decodable { let credits: [QuotaResetCredit]? }
                let dates = (try? JSONDecoder().decode(CreditReply.self, from: line))?.credits
                return .manualRefresh(id, .creditDetails(dates))
            case "cooldown": return .manualRefresh(id, .cooldown)
            case "deferred": return .manualRefresh(id, .deferred)
            case "retry-scheduled":
                guard let delay = payload?["retry_in_seconds"] as? Double, delay.isFinite, delay >= 0 else {
                    return .manualRefresh(id, .deferred)
                }
                return .manualRefresh(id, .retryAfter(delay))
            default: return .manualRefresh(id, .failed(FailureReason(rawValue: outcome) ?? .unavailable))
            }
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
                       "unmatched_replies", "thread_cpu_ms", "deadline_late_ms", "backoff_ms"]
        for name in numbers {
            if let number = payload[name] as? NSNumber {
                guard number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
                fields.append("\(name)=\(number.stringValue)")
            }
        }
        for name in ["pending_refresh", "changed", "deferred", "reset_details_excluded", "retain_previous", "server_running"] {
            if let flag = payload[name] as? Bool { fields.append("\(name)=\(flag)") }
        }
        let labels = ["reason": ["startup", "periodic", "refresh", "foreground", "notification", "retry", "path-change"],
                      "stage": ["initialize", "read", "idle"],
                      "outcome": ["ok", "timeout", "connection-failed", "connection-closed", "rpc-error",
                                  "transient-rpc-error", "rate-limited", "auth-unavailable",
                                  "missing-windows", "invalid-response", "launch-failed", "stopped", "account-changed"]]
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
    private var resolvingDesktop = false
    private var failedDesktopExecutable: CodexCLIConfiguration.FailedDesktopExecutable?
    private typealias DesktopRecovery = (candidate: CodexCLIConfiguration.VerifiedDesktopCLI,
                                         previous: [String: String], failed: CodexCLIConfiguration.FailedDesktopExecutable?)
    private var desktopRecovery: DesktopRecovery?
    private var desktopRetryAt: TimeInterval?
    private var waitingForDesktop = false
    private var input: FileHandle?
    private var epoch = UUID()
    private var enabled = false
    private var active = true
    private var restart: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    private var retryPath = RetryPath()
    private var pathSettling: DispatchWorkItem?
    private var manualRefresh: PendingManualRefresh?
    private var launchedAt: TimeInterval?
    private var usageSalt: String?
    var onUsageIdentity: ((Int, String?) -> Void)?
    private var lastLoggedWindows: [QuotaWindow]?
    private static let foregroundInterval: TimeInterval = 30
    private static let backgroundInterval: TimeInterval = 60

    static func retryDelay(active: Bool, launchedAt: TimeInterval?, now: TimeInterval) -> TimeInterval {
        guard let launchedAt else { return 0 }
        return max(0, launchedAt + (active ? foregroundInterval : backgroundInterval) - now)
    }

    static func decodeFailure(_ line: Data) -> (reason: String, retainPrevious: Bool) {
        let failure = decodeFailureRecord(line)
        return (failure.reason, failure.retainPrevious)
    }

    static func decodeFailureRecord(_ line: Data) -> (reason: String, retainPrevious: Bool, retryDelay: TimeInterval?,
                                                     executable: CodexCLIConfiguration.ExecutableStamp?,
                                                     desktopRetryDelay: TimeInterval?, pathRetryID: Int?) {
        guard let payload = try? JSONDecoder().decode(FailurePayload.self, from: line),
              payload.status == "unavailable" else { return ("invalid-response", false, nil, nil, nil, nil) }
        let reasons = ["读取额度超时": "timeout", "Codex 连接失败": "connection-failed",
                       "Codex 已停止响应": "connection-closed", "Codex 未返回额度数据": "rpc-error",
                       "Codex 额度接口暂时不可用": "transient-rpc-error", "Codex 登录不可用": "auth-unavailable",
                       "Codex 额度接口限流": "rate-limited", "API Key 模式": "api-key",
                       "额度数据不可用": "missing-windows", "额度响应格式异常": "invalid-response",
                       "无法启动 Codex CLI": "launch-failed", "找不到 Codex CLI": "cli-missing"]
        let reason = reasons[payload.message] ?? "invalid-response"
        let estimated = payload.retry_in_seconds.flatMap { $0.isFinite && $0 > 0 && $0 <= 300 ? $0 : nil }
        let executable = reason == FailureReason.cliLaunch.rawValue && payload.stage == "initialize" ? payload.failed_executable : nil
        let desktopDelay = payload.desktop_retry_in_seconds.flatMap { delay -> TimeInterval? in
            guard reason == FailureReason.cliMissing.rawValue, payload.stage == "initialize",
                  (0...5).contains(delay) else { return nil }
            return delay
        }
        let retryID = payload.path_retry_id.flatMap {
            reason == "timeout" && payload.stage == "read" && $0 > 0 ? $0 : nil
        }
        return (reason, ["timeout", "transient-rpc-error", "rate-limited"].contains(reason) && payload.retain_previous == true,
                estimated, executable, desktopDelay, retryID)
    }

    // The initial OS callback is a baseline, not proof of a recovered link.
    // Keep tunnel interfaces too. Their indices can change even on the same Wi-Fi.
    struct RetryPath {
        enum Action { case unchanged, cancel, settle }
        private var previous: Set<Int>?

        mutating func observe(available: Bool, interfaces: Set<Int>) -> Action {
            let current = available ? interfaces : []
            defer { previous = current }
            guard let previous, previous != current else { return .unchanged }
            return current.isEmpty ? .cancel : .settle
        }
    }

    private func stopWatchingPath() {
        guard pathMonitor != nil else { return }
        pathSettling?.cancel()
        pathSettling = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        retryPath = RetryPath()
    }

    // Listen only while the reader has extra timeout backoff. No probes,
    // addresses or interface names are sent to the reader or diagnostic log.
    private func watchPath(for requestID: Int) {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, self.pathMonitor === monitor else { return }
            let action = self.retryPath.observe(available: path.status == .satisfied,
                                                interfaces: Set(path.availableInterfaces.map(\.index)))
            guard action != .unchanged else { return }
            self.pathSettling?.cancel()
            self.pathSettling = nil
            guard action == .settle else { return }
            let work = DispatchWorkItem { [weak self, weak monitor] in
                guard let self, let monitor, self.pathMonitor === monitor else { return }
                self.stopWatchingPath()
                self.send(["path_recovered": requestID])
            }
            self.pathSettling = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
        monitor.start(queue: .main)
    }

    init(onUpdate: @escaping (Update) -> Void) { self.onUpdate = onUpdate }

    func start(active: Bool, afterSourceRepair: Bool = false) {
        self.active = active
        hasRepairedSource = hasRepairedSource || afterSourceRepair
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
            send(["active": active])
        }
    }

    // Only an unsuccessful local discovery may be retried early. A live
    // reader owns all network cooldowns, including after a sign-in change.
    func desktopDidLaunch() {
        guard enabled, waitingForDesktop, process == nil, !resolvingDesktop else { return }
        restart?.cancel()
        restart = nil
        launch()
    }

    func refresh() {
        recordRefresh(manual: false)
        send(["refresh": true, "manual": false])
    }

    func setUsageSalt(_ salt: String?) {
        guard salt != usageSalt else { return }
        usageSalt = salt
        send(["usage_salt": salt as Any? ?? NSNull()])
    }

    var canPrefetchCredits: Bool {
        enabled && active && process != nil && manualRefresh == nil
    }

    func refreshManually(creditDetails: Bool = false, completion: @escaping (ManualRefreshResult) -> Void) {
        if manualRefresh != nil {
            if !creditDetails, manualRefresh?.joinQuotaRead(completion) == true { return }
            completion(.deferred)
            return
        }
        recordRefresh(manual: true)
        guard process != nil else {
            if restart == nil { scheduleReconnect() }
            completion(.reconnecting)
            return
        }
        let request = PendingManualRefresh(creditDetails: creditDetails, completion: completion)
        let id = request.id
        guard send(["refresh": true, "manual": true, "manual_id": id.uuidString, "credit_details": creditDetails]) else {
            completion(.failed(.unavailable))
            return
        }
        manualRefresh = request
        // Allow a 10s cold read followed by a manual read and optional credit rows.
        DispatchQueue.main.asyncAfter(deadline: .now() + (creditDetails ? 30 : 21)) { [weak self] in
            self?.finishManualRefresh(id, result: .failed(.timeout))
        }
    }

    private func recordRefresh(manual: Bool) {
        diagnostics.record("Quota control: event=refresh at_ms=\(ProcessInfo.processInfo.systemUptime * 1000) active=\(active) force_reconnect=\(manual)")
    }

    private func finishManualRefresh(_ id: UUID, result: ManualRefreshResult) {
        guard let pending = manualRefresh, pending.id == id else { return }
        manualRefresh = nil
        pending.finish(result)
    }

    func stop() {
        stopWatchingPath()
        recordActivity("stop")
        enabled = false
        epoch = UUID()
        resolvingDesktop = false
        waitingForDesktop = false
        failedDesktopExecutable = nil
        desktopRecovery = nil
        desktopRetryAt = nil
        manualRefresh = nil
        restart?.cancel()
        restart = nil
        try? input?.close()
        input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    func withReaderStopped(_ work: @escaping () -> Void) {
        let previous = process
        stop()
        DispatchQueue.global(qos: .userInitiated).async {
            previous?.waitUntilExit()
            work()
        }
    }

    private func recordActivity(_ event: String) {
        diagnostics.record("Quota activity: source=native event=\(event) clock=uptime-raw-ms at_ms=\(ProcessInfo.processInfo.systemUptime * 1000) active=\(active) reader_present=\(process != nil)")
    }

    @discardableResult
    private func send(_ command: [String: Any]) -> Bool {
        guard let input, let process, process.isRunning,
              var data = try? JSONSerialization.data(withJSONObject: command) else { return false }
        data.append(10)
        do {
            try input.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func launch() {
        guard enabled, process == nil, !resolvingDesktop else { return }
        waitingForDesktop = false
        let retryingDesktopEarly = active && desktopRetryAt != nil
            && Self.retryDelay(active: active, launchedAt: launchedAt, now: ProcessInfo.processInfo.systemUptime) > 0
        desktopRetryAt = nil
        let bundled = Bundle.main.object(forInfoDictionaryKey: "QuotaBundledPython") as? Bool == true
        let inherited = ProcessInfo.processInfo.environment
        // A choice saved in the running app replaces the launcher’s initial environment.
        let useSavedSelection = hasRepairedSource || QuotaLaunchStatus.token(in: CommandLine.arguments) != nil
        let readerEnvironment = QuotaDistribution.current == .direct
            ? CodexCLIConfiguration.directReaderEnvironment(inherited)
            : PythonRuntime.installedReaderEnvironment(inherited, bundle: QuotaAppLocation.current, useSavedSelection: useSavedSelection)
        source = Source(environment: readerEnvironment)
        let failed = failedDesktopExecutable.flatMap { $0.matches(readerEnvironment) ? $0 : nil }
        failedDesktopExecutable = nil
        if source == .desktop {
            resolvingDesktop = true
            let token = epoch
            let savedPath = readerEnvironment["CODEX_QUOTA_CODEX"]
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let discovered = CodexCLIConfiguration.installedDesktopCLI(preferredExecutable: savedPath, excluding: failed)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.enabled, self.epoch == token else { return }
                    self.resolvingDesktop = false
                    let candidate = discovered.flatMap { $0.isUnchanged ? $0 : nil }
                    if retryingDesktopEarly && (candidate == nil || !self.active) {
                        self.scheduleReconnect()
                    } else if let candidate {
                        let confirmedPath = savedPath.flatMap { candidate.matchesExecutable(at: $0) ? $0 : nil }
                        let trusted = candidate.readerEnvironment(executable: confirmedPath ?? candidate.path, previous: readerEnvironment)
                        var recovery: DesktopRecovery?
                        if confirmedPath == nil && QuotaDistribution.current != .direct {
                            let displaced = savedPath.flatMap(CodexCLIConfiguration.ExecutableStamp.read).flatMap {
                                CodexCLIConfiguration.FailedDesktopExecutable(environment: readerEnvironment, stamp: $0)
                            }
                            recovery = (candidate, readerEnvironment, failed ?? displaced)
                        }
                        self.launch(bundled: bundled, environment: trusted, desktopRecovery: recovery)
                    } else {
                        self.launchedAt = ProcessInfo.processInfo.systemUptime
                        self.waitingForDesktop = true
                        self.onUpdate(.failure(retainPrevious: false, reason: .cliMissing))
                        self.scheduleReconnect()
                    }
                }
            }
        } else {
            launch(bundled: bundled, environment: readerEnvironment)
        }
    }

    private func launch(bundled: Bool, environment: [String: String],
                        desktopRecovery: DesktopRecovery? = nil) {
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
                bundled: bundled, environment: environment)
        } catch {
            onUpdate(.failure(retainPrevious: false))
            scheduleReconnect()
            return
        }
        child.executableURL = runtime.executable
        child.arguments = runtime.arguments + [script.path, "--watch", "--resume-quota"]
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
        self.desktopRecovery = desktopRecovery
        input = commands.fileHandleForWriting
        var initial: [String: Any] = ["active": active]
        if let usageSalt { initial["usage_salt"] = usageSalt }
        send(initial)
        log.notice("Quota connection started: foreground_interval_s=\(Self.foregroundInterval) background_interval_s=\(Self.backgroundInterval) request_timeout_s=6 first_read_timeout_s=10")
        let diagnosticLog = diagnostics
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reader = output.fileHandleForReading
            var buffer = Data()
            var sourceFailure: FailureReason?
            var failedDesktop: CodexCLIConfiguration.FailedDesktopExecutable?
            var desktopRetryDelay: TimeInterval?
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
                        if case .retryDelay(let delay) = record {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.enabled, self.epoch == token else { return }
                                self.onUpdate(.retryDelay(delay))
                            }
                            continue
                        }
                        if case .manualRefresh(let id, let result) = record {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.enabled, self.epoch == token else { return }
                                self.finishManualRefresh(id, result: result)
                            }
                            continue
                        }
                        if case .accountChanged(let loggedOut) = record {
                            sourceFailure = nil
                            failedDesktop = nil
                            desktopRetryDelay = nil
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.enabled, self.epoch == token else { return }
                                self.stopWatchingPath()
                                self.lastLoggedWindows = nil
                                self.onUpdate(.accountChanged(loggedOut: loggedOut))
                            }
                            continue
                        }
                        if case .usageIdentity(let id, let key) = record {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.enabled, self.epoch == token, self.usageSalt != nil else { return }
                                self.onUsageIdentity?(id, key)
                            }
                            continue
                        }
                        if case .restored(let snapshot) = record {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.enabled, self.epoch == token else { return }
                                self.onUpdate(.restored(snapshot))
                                self.diagnostics.record("Quota restart cache restored")
                            }
                            continue
                        }
                        guard case .snapshot(let value) = record else { continue }
                        let failure = value?.status == "ok" && value?.windows.isEmpty == false
                            ? nil : Self.decodeFailureRecord(line)
                        failedDesktop = failure?.executable.flatMap {
                            CodexCLIConfiguration.FailedDesktopExecutable(environment: environment, stamp: $0)
                        }
                        desktopRetryDelay = failure?.desktopRetryDelay
                        sourceFailure = failedDesktop != nil ? .cliLaunch :
                            (failure?.reason == FailureReason.cliMissing.rawValue ? .cliMissing : nil)
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.enabled, self.epoch == token else { return }
                            self.stopWatchingPath()
                            if let (reason, retainPrevious, estimated, _, _, retryID) = failure {
                                if let retryID { self.watchPath(for: retryID) }
                                self.lastLoggedWindows = nil
                                self.diagnostics.record("Quota refresh unavailable: reason=\(reason); reader retries on polling cadence")
                                self.onUpdate(.failure(retainPrevious: retainPrevious,
                                                       reason: FailureReason(rawValue: reason) ?? .unavailable,
                                                       retryDelay: estimated))
                            } else if let value {
                                self.saveDesktopRecovery(after: value)
                                let percent = value.windows.first?.remaining_percent ?? -1
                                let unchanged = self.lastLoggedWindows == value.windows
                                self.lastLoggedWindows = value.windows
                                self.diagnostics.record("Quota updated: remaining=\(percent), fetched_at=\(value.fetched_at)",
                                                        routineKind: unchanged ? .quotaUnchanged : nil)
                                self.onUpdate(.snapshot(value))
                            }
                        }
                    }
                    return true
                }
                if !shouldContinue { break }
            }
            child.waitUntilExit()
            try? reader.close()
            DispatchQueue.main.async { [weak self, sourceFailure, failedDesktop, desktopRetryDelay] in
                self?.disconnected(token: token, sourceFailure: sourceFailure, failedDesktop: failedDesktop,
                                   desktopRetryDelay: desktopRetryDelay)
            }
        }
    }

    private func saveDesktopRecovery(after snapshot: QuotaSnapshot) {
        guard let recovery = desktopRecovery, snapshot.hasUsableWindow(at: Date()) else { return }
        desktopRecovery = nil
        let app = QuotaAppLocation.current
        let home = FileManager.default.homeDirectoryForCurrentUser
        let token = epoch
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = try? CodexCLIConfiguration.saveRecoveredDesktopCLI(recovery.candidate, previous: recovery.previous,
                                                                            app: app, home: home, failed: recovery.failed)
            guard result == .busy else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.epoch == token, self.process?.isRunning == true else { return }
                // Try again after the next valid snapshot from the same reader.
                self.desktopRecovery = recovery
            }
        }
    }

    private func disconnected(token: UUID, sourceFailure: FailureReason? = nil,
                              failedDesktop: CodexCLIConfiguration.FailedDesktopExecutable? = nil,
                              desktopRetryDelay: TimeInterval? = nil) {
        guard enabled, epoch == token else { return }
        stopWatchingPath()
        try? input?.close()
        input = nil
        process = nil
        desktopRecovery = nil
        failedDesktopExecutable = failedDesktop
        let now = ProcessInfo.processInfo.systemUptime
        if failedDesktop != nil { launchedAt = now }
        desktopRetryAt = source == .desktop ? desktopRetryDelay.map { now + $0 } : nil
        if sourceFailure == nil { onUpdate(.failure(retainPrevious: false)) }
        scheduleReconnect()
        if let pending = manualRefresh {
            finishManualRefresh(pending.id, result: .failed(sourceFailure ?? .unavailable))
        }
    }

    private struct FailurePayload: Decodable {
        let status: String
        let message: String
        let retain_previous: Bool?
        let retry_in_seconds: TimeInterval?
        let path_retry_id: Int?
        let desktop_retry_in_seconds: TimeInterval?
        let stage: String?
        let failed_executable: CodexCLIConfiguration.ExecutableStamp?
    }

    private func scheduleReconnect() {
        guard enabled, process == nil, !resolvingDesktop else { return }
        restart?.cancel()
        let now = ProcessInfo.processInfo.systemUptime
        let normalDelay = Self.retryDelay(active: active, launchedAt: launchedAt, now: now)
        let recoveryDelay = (active ? desktopRetryAt : nil).map { max(0, $0 - now) }
        let delay = min(normalDelay, recoveryDelay ?? normalDelay)
        log.notice("Quota connection retry in \(delay)s")
        let work = DispatchWorkItem { [weak self] in
            self?.restart = nil
            self?.launch()
        }
        restart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
