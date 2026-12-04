import Foundation

@main
struct DiagnosticLogTests {
    static func main() throws {
        let config = DiagnosticConfiguration(values: ["level": "debug", "debugMinutes": 1], uptime: 100)
        precondition(config.debugEnabled(at: 159))
        precondition(!config.debugEnabled(at: 160))
        precondition(!DiagnosticConfiguration().debugEnabled())
        precondition(DiagnosticConfiguration(values: ["summarySeconds": 1]).summaryInterval == 300)
        precondition(DiagnosticConfiguration(values: ["debugMinutes": Double.infinity]).summaryInterval == 300)
        let cases = [
            "Quota updated: remaining=75, fetched_at=1796302001.0",
            "Overlay attachment: native-ring, frame=(657.0, 851.0, 144.0, 28.0)",
            "Routine log summary: kind=quotaStart count=12 elapsed_ms=60000 in_flight_max=1 last={SECRET /Users/private}",
            "Quota trace: event=timeout-source request_id=99 reader_pid=123 active=true consecutive_timeouts=2 select_ms=4000 stdout_bytes=0 stage=read server_running=true source_hint=no-stdout-reply"
        ]
        for message in cases {
            let event = PublicDiagnosticEvent.from(message)!
            let text = String(data: try JSONSerialization.data(withJSONObject: event), encoding: .utf8)!
            precondition(!text.contains("SECRET") && !text.contains("/Users") && !text.contains("1796302001"))
            precondition(!text.contains("remaining") && !text.contains("frame") && !text.contains("reader_pid") && !text.contains("request_id"))
        }
        precondition(PublicDiagnosticEvent.from("Model fallback: PRIVATE BODY") == nil)
        precondition(PublicDiagnosticEvent.from("Quota refresh unavailable: reason=PRIVATE") == nil)
        precondition(PublicDiagnosticEvent.from("Overlay placement: aligned")?["state"] == "aligned")
        precondition(PublicDiagnosticEvent.from("Overlay placement reason: no-free-gap")?["state"] == "no-free-gap")
        precondition(PublicDiagnosticEvent.from("Main composer covered: sidebar-at-model")?["state"] == "sidebar-covered")
        precondition(PublicDiagnosticEvent.from("Overlay placement reason: SECRET") == nil)
        var captured: [String] = []
        let log = DiagnosticLog(subsystem: "test", category: "test", configuration: .init()) { captured.append($0) }
        log.notice("Quota updated: remaining=75, fetched_at=123")
        log.notice("Quota updated: remaining=76, fetched_at=124")
        log.notice("Quota refresh unavailable: reason=timeout; PRIVATE")
        log.notice("Quota refresh unavailable: reason=timeout; PRIVATE")
        log.notice("Model fallback: SECRET")
        precondition(captured.count == 2, "Repeated status must not emit every refresh")
        let errorEvent = try JSONSerialization.jsonObject(with: Data(captured[1].utf8)) as! [String: String]
        precondition(errorEvent["state"] == "timeout" && errorEvent["repeated"] == nil,
                     "A new error state must not inherit the old success repeat count")
        precondition(!captured.joined().contains("PRIVATE") && !captured.joined().contains("remaining"))
        log.notice("Quota updated: remaining=74, fetched_at=125")
        precondition(captured.count == 3 && captured.last?.contains("available") == true,
                     "Recovery must appear immediately after an error state")
        precondition(PublicDiagnosticEvent.from("Quota activity: source=native active=false reader_present=true")?["state"] == "false")
        let previousCount = captured.count
        log.notice("Overlay placement reason: no-free-gap")
        log.notice("Overlay placement reason: ax-interrupted")
        log.notice("Overlay placement reason: no-free-gap")
        precondition(captured.count == previousCount + 2, "Alternating reasons remain rate-limited independently")
        print("Diagnostic log privacy and configuration tests passed")
    }
}
