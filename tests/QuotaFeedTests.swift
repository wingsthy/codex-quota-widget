import Foundation

@main
struct QuotaFeedTests {
    static func testRefreshDuringCreditRead() {
        typealias Result = QuotaFeed.ManualRefreshResult
        let rows = [QuotaResetCredit(expiresAt: 2_000_000_000)]
        for (reply, visible): (Result, Result) in [
            (.creditDetails(rows), .updated), (.creditDetails(nil), .updated),
            (.failed(.timeout), .failed(.timeout)), (.retryAfter(14), .retryAfter(14)),
            (.deferred, .deferred)
        ] {
            var detailReplies: [Result] = []
            var buttonReplies: [Result] = []
            var request = QuotaFeed.PendingManualRefresh(creditDetails: true) { detailReplies.append($0) }
            precondition(request.joinQuotaRead { buttonReplies.append($0) })
            precondition(!request.joinQuotaRead { _ in preconditionFailure("Extra click was queued") })
            precondition(detailReplies.isEmpty && buttonReplies.isEmpty)
            request.finish(reply)
            precondition(detailReplies == [reply] && buttonReplies == [visible])
        }
    }

    static func testTimeoutPathChanges() {
        var path = QuotaFeed.RetryPath()
        precondition(path.observe(available: true, interfaces: [14, 25]) == .unchanged)
        precondition(path.observe(available: true, interfaces: [25, 14, 14]) == .unchanged)
        precondition(path.observe(available: true, interfaces: [14]) == .settle)
        precondition(path.observe(available: false, interfaces: [14]) == .cancel)
        precondition(path.observe(available: true, interfaces: []) == .unchanged)
        precondition(path.observe(available: true, interfaces: [14, 26]) == .settle)
        precondition(path.observe(available: true, interfaces: [14, 26]) == .unchanged)
        precondition(path.observe(available: true, interfaces: [14, 27]) == .settle)
        var offline = QuotaFeed.RetryPath()
        precondition(offline.observe(available: false, interfaces: []) == .unchanged)
        precondition(offline.observe(available: true, interfaces: [14]) == .settle)

        func token(_ message: String, _ stage: String, _ id: Int) -> Int? {
            QuotaFeed.decodeFailureRecord(Data("""
            {"status":"unavailable","message":"\(message)","stage":"\(stage)","path_retry_id":\(id)}
            """.utf8)).pathRetryID
        }
        precondition(token("读取额度超时", "read", 41) == 41)
        precondition(token("读取额度超时", "initialize", 42) == nil)
        precondition(token("读取额度超时", "read", 0) == nil)
        precondition(token("Codex 额度接口限流", "read", 43) == nil)
        guard case .retryDelay(let delay) = QuotaFeed.decodeRecord(Data(
            #"{"type":"quota_retry_delay","retry_in_seconds":12.5}"#.utf8)) else {
            preconditionFailure("Rescheduled retries should update the existing estimate")
        }
        precondition(delay == 12.5)
        for value in ["-1", "999", "true", "null"] {
            guard case .diagnostic(nil) = QuotaFeed.decodeRecord(Data(
                "{\"type\":\"quota_retry_delay\",\"retry_in_seconds\":\(value)}".utf8)) else {
                preconditionFailure("Invalid retry estimates must not change the last read")
            }
        }
    }

    static func main() {
        testTimeoutPathChanges()
        testRefreshDuringCreditRead()
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: 10, now: 11) == 29)
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: 10, now: 39.5) == 0.5)
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: 10, now: 41) == 0,
                     "A crashed long-lived reader can reconnect immediately after it exits")
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: nil, now: 10) == 0)
        for start in [10.0, 15.0, 20.0, 25.0, 30.0, 35.0] {
            precondition(QuotaFeed.retryDelay(active: true, launchedAt: start, now: start + 1) == 29,
                         "Reader exits are restarted on the foreground polling cadence")
        }
        precondition(QuotaFeed.retryDelay(active: false, launchedAt: 10, now: 11) == 59)
        func failure(_ message: String, retain: String) -> (String, Bool) {
            QuotaFeed.decodeFailure(Data("""
            {"status":"unavailable","message":"\(message)","retain_previous":\(retain)}
            """.utf8))
        }
        precondition(failure("读取额度超时", retain: "true") == ("timeout", true))
        precondition(failure("Codex 额度接口暂时不可用", retain: "true") == ("transient-rpc-error", true))
        precondition(failure("Codex 额度接口暂时不可用", retain: "false") == ("transient-rpc-error", false))
        precondition(failure("Codex 额度接口限流", retain: "true") == ("rate-limited", true))
        precondition(failure("Codex 登录不可用", retain: "true") == ("auth-unavailable", false))
        precondition(failure("找不到 Codex CLI", retain: "false") == ("cli-missing", false))
        let executableFailure = """
        {"status":"unavailable","stage":"initialize","message":"无法启动 Codex CLI","retain_previous":true,
         "failed_executable":{"device":7,"inode":8,"change_seconds":900,"change_nanoseconds":112}}
        """
        let reconnect = QuotaFeed.decodeFailureRecord(Data(executableFailure.utf8))
        precondition(reconnect.reason == "launch-failed" && !reconnect.retainPrevious && reconnect.executable?.inode == 8)
        for unrelated in [executableFailure.replacingOccurrences(of: "initialize", with: "read"),
                          executableFailure.replacingOccurrences(of: "无法启动 Codex CLI", with: "读取额度超时")] {
            precondition(QuotaFeed.decodeFailureRecord(Data(unrelated.utf8)).executable == nil)
        }
        func desktopRecoveryDelay(message: String = "找不到 Codex CLI", stage: String = "initialize",
                                  delay: Double) -> Double? {
            QuotaFeed.decodeFailureRecord(Data("""
            {"status":"unavailable","stage":"\(stage)","message":"\(message)","desktop_retry_in_seconds":\(delay)}
            """.utf8)).desktopRetryDelay
        }
        precondition(desktopRecoveryDelay(delay: 0) == 0)
        precondition(desktopRecoveryDelay(delay: 4.25) == 4.25)
        precondition(desktopRecoveryDelay(delay: -1) == nil)
        precondition(desktopRecoveryDelay(delay: 60) == nil)
        precondition(desktopRecoveryDelay(stage: "read", delay: 0) == nil)
        precondition(desktopRecoveryDelay(message: "Codex 额度接口限流", delay: 0) == nil)
        precondition(failure("Codex 未返回额度数据", retain: "true") == ("rpc-error", false))
        precondition(failure("PRIVATE TOKEN", retain: "true") == ("invalid-response", false))
        precondition(QuotaFeed.decodeFailure(Data("malformed".utf8)) == ("invalid-response", false))
        let diagnostic = Data("""
        {"type":"quota_diagnostic","event":"request-start","sequence":1,"at_ms":1234.5,
         "active":true,"in_flight":1,"request_id":7,"clock":"uptime-raw-ms",
         "reset_details_excluded":true,"private":"PRIVATE TOKEN"}
        """.utf8)
        switch QuotaFeed.decodeRecord(diagnostic) {
        case .diagnostic(let message):
            precondition(message?.contains("request_id=7") == true)
            precondition(message?.contains("in_flight=1") == true)
            precondition(message?.contains("reset_details_excluded=true") == true)
            precondition(message?.contains("PRIVATE") == false)
        default:
            preconditionFailure("Diagnostics must never be treated as unavailable quota updates")
        }
        for malformed in ["{\"type\":\"quota_diagnostic\",\"event\":\"PRIVATE TOKEN\"}",
                          "{\"type\":\"quota_diagnostic\",\"event\":\"request-start\",\"in_flight\":-1}"] {
            guard case .diagnostic(nil) = QuotaFeed.decodeRecord(Data(malformed.utf8)) else {
                preconditionFailure("Malformed diagnostics must be ignored without clearing quota")
            }
        }
        let snapshot = Data("{\"status\":\"ok\",\"fetched_at\":1234,\"windows\":[{\"bucket\":\"codex\",\"remaining_percent\":18}]}".utf8)
        guard case .snapshot(let value) = QuotaFeed.decodeRecord(snapshot) else {
            preconditionFailure("Quota snapshots must continue through the existing update path")
        }
        precondition(value?.windows.first?.remaining_percent == 18)
        let localKey = String(repeating: "a", count: 64)
        let proof = Data("{\"type\":\"quota_usage_identity\",\"request_id\":7,\"account_key\":\"\(localKey)\"}".utf8)
        guard case .usageIdentity(requestID: 7, accountKey: localKey) = QuotaFeed.decodeRecord(proof) else {
            preconditionFailure("Identity proof must remain separate from quota snapshots and diagnostics")
        }
        let rawID = Data(#"{"type":"quota_usage_identity","request_id":7,"account_key":"user@example.invalid"}"#.utf8)
        guard case .usageIdentity(requestID: 7, accountKey: nil) = QuotaFeed.decodeRecord(rawID) else {
            preconditionFailure("Raw identities must be rejected")
        }
        let overlapping = Data(String(decoding: diagnostic, as: UTF8.self)
            .replacingOccurrences(of: "\"in_flight\":1", with: "\"in_flight\":2").utf8)
        guard case .diagnostic(let overlapMessage) = QuotaFeed.decodeRecord(overlapping) else {
            preconditionFailure("Unexpected concurrent counts must stay observable")
        }
        precondition(overlapMessage?.contains("in_flight=2") == true)
        let source = Data("""
        {"type":"quota_diagnostic","event":"timeout-source","at_ms":1234.5,"clock":"uptime-raw-ms",
         "active":true,"in_flight":1,"stage":"read","consecutive_timeouts":2,"select_ms":4000,
         "thread_cpu_ms":0.5,"stdout_bytes":0,"server_running":true,"source_hint":"no-stdout-reply",
         "body":"PRIVATE RESPONSE","url":"PRIVATE URL"}
        """.utf8)
        guard case .diagnostic(let sourceMessage) = QuotaFeed.decodeRecord(source) else {
            preconditionFailure("Source evidence must never change quota presentation")
        }
        precondition(sourceMessage?.contains("consecutive_timeouts=2") == true)
        precondition(sourceMessage?.contains("select_ms=4000") == true)
        precondition(sourceMessage?.contains("source_hint=no-stdout-reply") == true)
        precondition(sourceMessage?.contains("server_running=true") == true)
        precondition(sourceMessage?.contains("PRIVATE") == false)
        let manualID = UUID()
        let creditReply = Data("""
        {"type":"quota_refresh_feedback","id":"\(manualID.uuidString)","outcome":"credit-details","credits":[{"expiresAt":2000000000,"grantedAt":1800000000},{"expiresAt":null}]}
        """.utf8)
        guard case .manualRefresh(let creditID, .creditDetails(let dates)) = QuotaFeed.decodeRecord(creditReply) else {
            preconditionFailure("Credit dates must reach the matching disclosure request")
        }
        precondition(creditID == manualID && dates == [QuotaResetCredit(expiresAt: 2000000000, grantedAt: 1800000000), QuotaResetCredit(expiresAt: nil)])
        for (outcome, expected) in [("ok", QuotaFeed.ManualRefreshResult.updated),
                                    ("deferred", .deferred), ("timeout", .failed(.timeout)),
                                    ("retry-scheduled", .deferred)] {
            let record = Data("""
            {"type":"quota_refresh_feedback","id":"\(manualID.uuidString)","outcome":"\(outcome)"}
            """.utf8)
            guard case .manualRefresh(let id, let result) = QuotaFeed.decodeRecord(record) else {
                preconditionFailure("Manual refresh feedback must be separate from quota snapshots")
            }
            precondition(id == manualID && result == expected)
        }
        let retry = Data("""
        {"type":"quota_refresh_feedback","id":"\(manualID.uuidString)","outcome":"retry-scheduled","retry_in_seconds":13.5}
        """.utf8)
        guard case .manualRefresh(manualID, .retryAfter(13.5)) = QuotaFeed.decodeRecord(retry) else {
            preconditionFailure("Only a confirmed retry carries a retry time")
        }
        guard case .accountChanged(loggedOut: true) = QuotaFeed.decodeRecord(Data(
            #"{"type":"quota_account_changed","logged_out":true}"#.utf8)) else {
            preconditionFailure("A logout must clear the reading as soon as the notification arrives")
        }
        testRestartCache()
        testLastReadingAfterTimeout()
        testLaunchReadingRequiresUsableQuota()
        testPresentationDeadlines()
        testObservedResetDoesNotReturnWhenClockMovesBack()
        testRepeatedReadsPreserveObservedReset()
        print("Quota feed tests passed")
    }

    static func testRestartCache() {
        let data = Data("""
        {"type":"quota_restored","status":"ok","fetched_at":1000,"windows":[
          {"bucket":"codex","window_minutes":300,"remaining_percent":7,"resets_at":1140},
          {"bucket":"codex","window_minutes":10080,"remaining_percent":64,"resets_at":1800}]}
        """.utf8)
        guard case .restored(let value) = QuotaFeed.decodeRecord(data) else {
            preconditionFailure("Restoring a quota must never count as a live read")
        }
        var reading = QuotaReading()
        reading.update(.restored(value), uptime: 10)
        guard case .available(let cached, cached: true) = reading.display(now: 1139, uptime: 11) else {
            preconditionFailure("The original timestamp, not the fresh lifetime, governs restoration")
        }
        precondition(cached.fetched_at == 1000 && cached.windows[0].remaining_percent == 7)
        reading.update(.failure(retainPrevious: true, reason: .timeout), uptime: 12)
        guard case .available(let split, cached: true) = reading.display(now: 1140, uptime: 12) else {
            preconditionFailure("The weekly period is still valid")
        }
        precondition(split.windows[0].displayState(at: Date(timeIntervalSince1970: 1140)).remainingPercent == nil)
        precondition(split.windows[1].remaining_percent == 64)
        guard case .unavailable = reading.display(now: 1600, uptime: 13) else {
            preconditionFailure("A timeout must not extend the cache past ten minutes")
        }
        reading.update(.restored(value), uptime: 15)
        reading.update(.accountChanged(loggedOut: false), uptime: 16)
        precondition(reading.snapshot == nil)
        reading.update(.snapshot(value), uptime: 17)
        guard case .available(_, cached: false) = reading.display(now: 1001, uptime: 18) else {
            preconditionFailure("New data must replace the restored state")
        }
    }

    static func testObservedResetDoesNotReturnWhenClockMovesBack() {
        let short = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 18, resets_at: 1050)
        let weekly = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 64, resets_at: 1070)
        let unknown = QuotaWindow(bucket: "other", label: nil, window_minutes: nil, remaining_percent: 36, resets_at: nil)
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: 1000, windows: [short, weekly, unknown])
        for cached in [false, true] {
            var reader = QuotaReading()
            reader.update(.snapshot(snapshot), uptime: 100)
            if cached { reader.update(.failure(retainPrevious: true, reason: .timeout), uptime: 145) }

            func presented(now: TimeInterval, uptime: TimeInterval) -> [QuotaDisplay] {
                guard case .available(let data, cached: cached) = reader.display(now: now, uptime: uptime) else {
                    preconditionFailure("Other active periods must stay visible")
                }
                return QuotaFormatter.entries(data, now: Date(timeIntervalSince1970: now))
            }
            precondition(presented(now: 1049, uptime: 149)[0].remainingPercent == 18)
            precondition(presented(now: 1050, uptime: 150)[0].resetText == "待刷新")
            let corrected = presented(now: 1048, uptime: 151)
            precondition(corrected[0].resetText == "待刷新" && corrected[0].remainingPercent == nil &&
                         !corrected[0].titleText.contains("18%"), "An already expired cycle must not revive after clock rollback")
            precondition(corrected[1].remainingPercent == 64)
            precondition(corrected[2].remainingPercent == (cached ? nil : 36) && corrected[2].resetText == "未知")
            let nextChange = reader.nextPresentationChange(at: Date(timeIntervalSince1970: 1048), uptime: 151)
            precondition(nextChange == Date(timeIntervalSince1970: 1070), "Do not schedule an already observed reset again")

            let nextPeriod = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 100, resets_at: 1850)
            reader.update(.snapshot(QuotaSnapshot(status: "ok", fetched_at: 1051, windows: [nextPeriod, weekly])), uptime: 152)
            guard case .available(let fresh, cached: false) = reader.display(now: 1051, uptime: 152) else {
                preconditionFailure("A new successful reading must replace the old period")
            }
            precondition(QuotaFormatter.entries(fresh, now: Date(timeIntervalSince1970: 1051))[0].remainingPercent == 100)
        }
    }

    static func testRepeatedReadsPreserveObservedReset() {
        let short = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 18, resets_at: 1050)
        let weekly = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 64, resets_at: 50_000)
        let next = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 0, resets_at: 21_000)
        var reader = QuotaReading()
        func accept(_ windows: [QuotaWindow], wall: TimeInterval, uptime: TimeInterval) {
            reader.update(.snapshot(QuotaSnapshot(status: "ok", fetched_at: wall, windows: windows)), uptime: uptime)
        }
        func presented(wall: TimeInterval, uptime: TimeInterval, expectCache: Bool) -> [QuotaDisplay] {
            guard case .available(let snapshot, let cached) = reader.display(now: wall, uptime: uptime) else {
                preconditionFailure("A still-valid weekly window must remain available")
            }
            precondition(cached == expectCache)
            return QuotaFormatter.entries(snapshot, now: Date(timeIntervalSince1970: wall))
        }

        accept([short, weekly], wall: 1000, uptime: 100)
        reader.update(.failure(retainPrevious: true, reason: .timeout), uptime: 148)
        let cached = presented(wall: 1050, uptime: 150, expectCache: true)
        precondition(cached[0].remainingPercent == nil && cached[1].remainingPercent == 64)

        accept([weekly], wall: 1047, uptime: 151)
        accept([short, weekly], wall: 1048, uptime: 152)
        let repeated = presented(wall: 1048, uptime: 152, expectCache: false)
        precondition(repeated[0].resetText == "待刷新" && repeated[0].remainingPercent == nil && repeated[1].remainingPercent == 64)
        precondition(reader.snapshot?.windows[0].remaining_percent == nil,
                     "An expired repeat must not supply a percentage to history or reminders")
        let nextPresentation = reader.nextPresentationChange(at: Date(timeIntervalSince1970: 1048), uptime: 152)
        precondition(nextPresentation == Date(timeIntervalSince1970: 1138),
                     "There must not be another timer for the already-observed reset")

        accept([next, weekly], wall: 1049, uptime: 153)
        precondition(presented(wall: 1049, uptime: 153, expectCache: false)[0].remainingPercent == 0)

        accept([next, weekly], wall: 20_999, uptime: 20_103)
        precondition(presented(wall: 21_000, uptime: 20_104, expectCache: false)[0].resetText == "待刷新")
        // After two observed resets, a clock correction and an older response
        // must not revive that period or replace the more recent reset.
        accept([short, weekly], wall: 1049, uptime: 20_105)
        let oldPeriod = presented(wall: 1049, uptime: 20_105, expectCache: false)
        guard oldPeriod[0].resetText == "待刷新", oldPeriod[0].remainingPercent == nil,
              !oldPeriod[0].titleText.contains("18%"), oldPeriod[1].remainingPercent == 64 else {
            fputs("An older, previously expired period became visible after the second reset.\n", stderr)
            exit(1)
        }
        _ = presented(wall: 1051, uptime: 20_106, expectCache: false)
        accept([next, weekly], wall: 1051, uptime: 20_107)
        let recentPeriod = presented(wall: 1051, uptime: 20_107, expectCache: false)
        precondition(recentPeriod[0].resetText == "待刷新" && recentPeriod[0].remainingPercent == nil)
        precondition(reader.snapshot?.windows[0].remaining_percent == nil && recentPeriod[1].remainingPercent == 64)

        reader.update(.accountChanged(loggedOut: false), uptime: 20_108)
        accept([short, weekly], wall: 1049, uptime: 20_109)
        precondition(presented(wall: 1049, uptime: 20_109, expectCache: false)[0].remainingPercent == 18,
                     "The old account's observed reset must not apply to a new account with the same window date")
    }

    static func testPresentationDeadlines() {
        let fast = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 18, resets_at: 1050)
        let slow = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 64, resets_at: 2700)
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: 1000, windows: [fast, slow])
        var reader = QuotaReading()
        reader.update(.snapshot(snapshot), uptime: 100)
        func next(_ now: TimeInterval, _ uptime: TimeInterval) -> TimeInterval? {
            reader.nextPresentationChange(at: Date(timeIntervalSince1970: now), uptime: uptime)?.timeIntervalSince1970
        }
        precondition(next(1000, 100) == 1050)
        precondition(next(1050, 150) == 1090)
        guard case .waiting = reader.display(now: 1090, uptime: 190) else {
            preconditionFailure("A stalled reader must stop showing its fresh value without waiting for a new event")
        }
        precondition(next(1090, 190) == nil)

        reader.update(.failure(retainPrevious: true, reason: .timeout), uptime: 200)
        precondition(next(1100, 200) == 1600)
        reader.update(.failure(retainPrevious: true, reason: .rateLimited), uptime: 500)
        precondition(next(1400, 500) == 1600, "Repeated failures must preserve the original expiry")
        precondition(next(1300, 500) == 1500, "Moving the wall clock back must not extend cache lifetime")
        guard case .unavailable = reader.display(now: 1500, uptime: 700) else {
            preconditionFailure("The cached value must expire at the scheduled one-shot presentation deadline")
        }
        precondition(reader.snapshot == nil && next(1500, 700) == nil)

        let weekly = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080,
                                 remaining_percent: 30, resets_at: 87_410)
        reader.update(.snapshot(QuotaSnapshot(status: "ok", fetched_at: 1000, windows: [weekly])), uptime: 100)
        let transition = next(1000, 100)
        precondition(transition.map { $0 > 1010 && $0 < 1010.01 } == true,
                     "The budget must switch just below 24 hours without a new quota read")
        precondition(next(1010, 110) == transition && next(1010.01, 110.01) == 1090,
                     "The transition is scheduled only once")
        reader.update(.failure(retainPrevious: true, reason: .timeout), uptime: 101)
        precondition(next(1001, 101) == 1600, "A cached quota does not show a daily budget")

        let unknown = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080,
                                  remaining_percent: nil, resets_at: 87_410)
        reader.update(.snapshot(QuotaSnapshot(status: "ok", fetched_at: 1000, windows: [unknown])), uptime: 100)
        precondition(next(1000, 100) == 1090, "An unknown weekly amount has no daily budget to update")
    }

    static func testLaunchReadingRequiresUsableQuota() {
        let now = Date(timeIntervalSince1970: 720)
        let unknown = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: nil, resets_at: 900)
        let expired = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 36, resets_at: 720)
        let exhausted = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 0, resets_at: 900)
        var reader = QuotaReading()
        for windows in [[unknown], [unknown, expired]] {
            reader.update(.snapshot(QuotaSnapshot(status: "ok", fetched_at: 718, windows: windows)), uptime: 5)
            precondition(reader.launchReading(at: now, uptime: 5) == .checking)
        }
        reader.update(.snapshot(QuotaSnapshot(status: "ok", fetched_at: 718, windows: [unknown, exhausted])), uptime: 5)
        precondition(reader.launchReading(at: now, uptime: 5) == .available)
        precondition(reader.launchReading(at: now.addingTimeInterval(91), uptime: 96) == .checking)
        reader.update(.failure(retainPrevious: true, reason: .timeout), uptime: 7)
        precondition(reader.launchReading(at: now, uptime: 7) == .unavailable)
    }

    static func testLastReadingAfterTimeout() {
        func snapshot(_ percent: Int, at time: Double, reset: Double) -> QuotaSnapshot {
            QuotaSnapshot(status: "ok", fetched_at: time, windows: [
                QuotaWindow(bucket: "codex", label: nil, window_minutes: 300,
                            remaining_percent: percent, resets_at: reset)
            ], plan_type: "plus", reset_credits_available: 2)
        }
        var reading = QuotaReading()
        reading.update(.failure(retainPrevious: true, reason: .timeout), uptime: 8)
        guard case .unavailable = reading.display(now: 108, uptime: 8) else {
            preconditionFailure("A cold start cannot show cached quota")
        }
        precondition(reading.failure?.presentation?.label == "读取超时")
        reading.update(.snapshot(snapshot(55, at: 110, reset: 1200)), uptime: 10)
        let now = Date(timeIntervalSince1970: 114)
        reading.update(.retryDelay(10), uptime: 11)
        precondition(reading.estimatedRetry(at: now, uptime: 11) == nil)
        reading.update(.failure(retainPrevious: true, reason: .timeout, retryDelay: 54), uptime: 12)
        reading.update(.retryDelay(22), uptime: 14)
        precondition(reading.estimatedRetry(at: now, uptime: 14) == now.addingTimeInterval(22))
        precondition(reading.failure == .timeout && reading.snapshot?.fetched_at == 110)
        reading.update(.failure(retainPrevious: true), uptime: 15)
        reading.update(.failure(retainPrevious: true), uptime: 100)
        guard case .available(let old, cached: true) = reading.display(now: 609, uptime: 509) else {
            preconditionFailure("Repeated timeouts should preserve a marked last reading")
        }
        precondition(old.fetched_at == 110 && old.windows.first?.remaining_percent == 55)
        precondition(old.plan_type == "plus" && old.reset_credits_available == nil)
        guard case .unavailable = reading.display(now: 710, uptime: 610) else {
            preconditionFailure("Repeated failures must not extend the cache lifetime")
        }
        let primary = snapshot(52, at: 720, reset: 750)
        let weekly = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 24, resets_at: 900)
        let dual = QuotaSnapshot(status: "ok", fetched_at: 720, windows: primary.windows + [weekly])
        reading.update(.snapshot(dual), uptime: 620)
        reading.update(.failure(retainPrevious: true), uptime: 626)
        guard case .available(let atReset, cached: true) = reading.display(now: 750, uptime: 650) else {
            preconditionFailure("An expired primary window must not hide the other windows")
        }
        let rows = QuotaFormatter.entries(atReset, now: Date(timeIntervalSince1970: 750))
        precondition(rows[0].remainingPercent == nil && rows[0].resetText == "待刷新")
        precondition(rows[1].remainingPercent == 24)
        reading.update(.snapshot(snapshot(100, at: 751, reset: 1400)), uptime: 651)
        guard case .available(let current, cached: false) = reading.display(now: 751, uptime: 651) else {
            preconditionFailure("A successful read should clear the cached status")
        }
        precondition(current.windows.first?.remaining_percent == 100)
        precondition(current.reset_credits_available == 2)
        precondition(reading.failure == nil)
        reading.update(.failure(retainPrevious: true, reason: .rateLimited, retryDelay: 60), uptime: 658)
        reading.update(.accountChanged(loggedOut: false), uptime: 659)
        guard case .checkingAccount = reading.display(now: 759, uptime: 659) else {
            preconditionFailure("An account switch must clear the preceding account's reading immediately")
        }
        precondition(reading.snapshot == nil && reading.estimatedRetry(at: Date(timeIntervalSince1970: 759), uptime: 659) == Date(timeIntervalSince1970: 818),
                     "The old quota must be cleared without hiding the pending retry")
        reading.update(.snapshot(snapshot(100, at: 759, reset: 1400)), uptime: 659)
        guard case .available(_, cached: false) = reading.display(now: 759, uptime: 659) else {
            preconditionFailure("The first new reading must replace the account sync state")
        }
        reading.update(.accountChanged(loggedOut: true), uptime: 660)
        precondition(reading.snapshot == nil && reading.failure?.presentation?.label == "登录不可用")
        reading.update(.failure(retainPrevious: true), uptime: 665)
        guard case .unavailable = reading.display(now: 765, uptime: 665) else {
            preconditionFailure("An invalidated reading must not return on later timeouts")
        }
    }
}
