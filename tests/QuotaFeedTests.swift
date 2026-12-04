import Foundation

@main
struct QuotaFeedTests {
    static func main() {
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: 10, now: 11) == 4)
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: 10, now: 14.5) == 0.5)
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: 10, now: 30) == 0,
                     "A crashed long-lived reader can reconnect immediately after it exits")
        precondition(QuotaFeed.retryDelay(active: true, launchedAt: nil, now: 10) == 0)
        for start in [10.0, 15.0, 20.0, 25.0, 30.0, 35.0] {
            precondition(QuotaFeed.retryDelay(active: true, launchedAt: start, now: start + 1) == 4,
                         "Repeated reader failures must not increase the foreground retry interval")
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
        precondition(failure("Codex 登录不可用", retain: "true") == ("auth-unavailable", false))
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
        case .snapshot:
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
        testLastReadingAfterTimeout()
        print("Quota feed tests passed")
    }

    static func testLastReadingAfterTimeout() {
        func snapshot(_ percent: Int, at time: Double, reset: Double) -> QuotaSnapshot {
            QuotaSnapshot(status: "ok", fetched_at: time, windows: [
                QuotaWindow(bucket: "codex", label: nil, window_minutes: 300,
                            remaining_percent: percent, resets_at: reset)
            ])
        }
        var reading = QuotaReading()
        reading.update(.failure(retainPrevious: true), uptime: 8)
        guard case .unavailable = reading.display(now: 108, uptime: 8) else {
            preconditionFailure("A cold start cannot show cached quota")
        }
        reading.update(.snapshot(snapshot(55, at: 110, reset: 1200)), uptime: 10)
        reading.update(.failure(retainPrevious: true), uptime: 15)
        reading.update(.failure(retainPrevious: true), uptime: 100)
        guard case .available(let old, cached: true) = reading.display(now: 609, uptime: 509) else {
            preconditionFailure("Repeated timeouts should preserve a marked last reading")
        }
        precondition(old.fetched_at == 110 && old.windows.first?.remaining_percent == 55)
        guard case .unavailable = reading.display(now: 710, uptime: 610) else {
            preconditionFailure("Repeated failures must not extend the cache lifetime")
        }
        reading.update(.snapshot(snapshot(52, at: 720, reset: 750)), uptime: 620)
        reading.update(.failure(retainPrevious: true), uptime: 626)
        guard case .unavailable = reading.display(now: 750, uptime: 650) else {
            preconditionFailure("The old percentage must not cross its reset time")
        }
        reading.update(.snapshot(snapshot(100, at: 751, reset: 1400)), uptime: 651)
        guard case .available(let current, cached: false) = reading.display(now: 751, uptime: 651) else {
            preconditionFailure("A successful read should clear the cached status")
        }
        precondition(current.windows.first?.remaining_percent == 100)
        reading.update(.failure(retainPrevious: false), uptime: 660)
        reading.update(.failure(retainPrevious: true), uptime: 665)
        guard case .unavailable = reading.display(now: 765, uptime: 665) else {
            preconditionFailure("An invalidated reading must not return on later timeouts")
        }
    }
}
