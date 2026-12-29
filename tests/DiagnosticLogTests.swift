import Foundation

@main
struct DiagnosticLogTests {
    static func testPlacementGap() {
        var gap = PlacementGapMonitor()
        gap.miss(at: 10, reason: .editorMissing, retry: false, durationMS: 42)
        precondition(gap.check(at: 12) == nil)
        precondition(gap.check(at: 12, realigned: true) == nil)
        precondition(gap.check(at: 13) == nil)
        gap.miss(at: 20, reason: .axInterrupted, retry: false, durationMS: 24)
        gap.miss(at: 21, reason: .anchorMissing, retry: true, durationMS: 97,
                 scan: PlacementEditorScan(candidates: 2, accepted: 1, secondary: true))
        let first = PublicDiagnosticEvent.from(gap.check(at: 22.5)! + " title=PRIVATE x=10")!
        precondition(first["state"] == "missing" && first["episode_ms"] == "2500")
        precondition(first["reason"] == "anchor-missing" && first["attempt"] == "1")
        precondition(first["editor_seen"] == "2" && first["editor_valid"] == "1" && first["secondary_seen"] == "1")
        precondition(first["count"] == "2" && first["duration_max_ms"] == "97" && first["title"] == nil && first["x"] == nil)
        precondition(gap.check(at: 27) == nil)
        let end = PublicDiagnosticEvent.from(gap.check(at: 28, realigned: true)!)!
        precondition(end["state"] == "realigned" && end["episode_ms"] == "8000")
        for reason in [PlacementRejection.sidebarCovered, .menuCovered, .noFreeGap] {
            gap.miss(at: 30, reason: .editorMissing, retry: false, durationMS: 1)
            gap.miss(at: 31, reason: reason, retry: true, durationMS: 2)
            precondition(gap.check(at: 35) == nil)
        }
        gap.miss(at: 40, reason: nil, retry: false, durationMS: 1)
        gap.reset()
        precondition(gap.check(at: 60, realigned: true) == nil)
        gap.miss(at: 70, reason: nil, retry: false, durationMS: 1)
        precondition(gap.check(at: 72.01, realigned: true) != nil)
        precondition(gap.check(at: 80) == nil)
    }

    static func main() throws {
        testPlacementGap()
        let config = DiagnosticConfiguration(values: ["level": "debug", "debugMinutes": 1], uptime: 100)
        precondition(config.debugEnabled(at: 159))
        precondition(!config.debugEnabled(at: 160))
        precondition(!DiagnosticConfiguration().debugEnabled())
        precondition(DiagnosticConfiguration().placementRecoveryDeadline == nil)
        let capture = DiagnosticConfiguration(values: ["placementRecoveryMinutes": 15], uptime: 100)
        precondition(capture.placementRecoveryDeadline == 1000 && !capture.debugEnabled(at: 100))
        let timed = PlacementRecoveryCapture()
        precondition(timed.session == nil, "Detailed placement capture is off by default")
        timed.start()
        let first = timed.session!
        precondition(abs(first.deadline - ProcessInfo.processInfo.systemUptime - 900) < 1)
        timed.start()
        precondition(timed.session == first, "Starting an active capture must not extend it")
        precondition(timed.activeSession(at: first.deadline - 0.001) == first)
        precondition(timed.activeSession(at: first.deadline) == nil)
        timed.stop()
        precondition(timed.session == nil)
        timed.start()
        precondition(timed.session != nil && timed.session != first, "Late observations must not belong to a new capture")
        timed.stop()

        let expiry = ProcessInfo.processInfo.systemUptime + 0.15
        let configured = PlacementRecoveryCapture(deadline: expiry)
        precondition(configured.session?.deadline == expiry, "Honor the existing diagnostic configuration")
        precondition(PlacementRecoveryCapture(deadline: expiry - 1).session == nil)
        let observerDeadline = Date().addingTimeInterval(2)
        while configured.session != nil && Date() < observerDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(configured.session == nil, "An open diagnostics window must see automatic expiry")
        precondition(DiagnosticConfiguration(values: ["placementRecoveryMinutes": true]).placementRecoveryDeadline == nil)
        precondition(DiagnosticConfiguration(values: ["summarySeconds": 1]).summaryInterval == 300)
        precondition(DiagnosticConfiguration(values: ["debugMinutes": Double.infinity]).summaryInterval == 300)
        let movement = PublicDiagnosticEvent.from("Placement window: state=translated dx=-347.0 dy=42.0 pid=123 title=PRIVATE")
        precondition(movement?["event"] == "placement-window" && movement?["dx"] == "-347" && movement?["dy"] == "42")
        precondition(movement?["pid"] == nil && movement?["title"] == nil)
        precondition(PublicDiagnosticEvent.from("Placement window: state=unconfirmed dx=2")?["dx"] == nil)
        precondition(PublicDiagnosticEvent.from("Placement window: state=translated dx=9999999 dy=NaN")?["dx"] == nil)
        precondition(PublicDiagnosticEvent.from("Placement window: state=PRIVATE") == nil)
        let drift = PublicDiagnosticEvent.from("Placement drift: state=model-moved anchor_x=80 anchor_y=-17 live_x=-175 live_y=24 bar_x=72 bar_y=-17 pid=9000 label=PRIVATE")
        guard drift?["event"] == "placement-drift", drift?["live_x"] == "-175",
              drift?["bar_y"] == "-17", drift?["pid"] == nil, drift?["label"] == nil else {
            fputs("Missing or unsafe placement drift coordinates\n", stderr)
            exit(1)
        }
        precondition(PublicDiagnosticEvent.from("Placement drift: state=PRIVATE anchor_x=3") == nil)
        precondition(PublicDiagnosticEvent.from("Placement drift: state=model-moved bar_x=123456789")?["bar_x"] == nil)
        guard PublicDiagnosticEvent.from("Placement drift: state=ring-moved live_y=24")?["live_y"] == "24" else {
            fputs("Native ring drift missing from diagnostics\n", stderr)
            exit(1)
        }
        guard PublicDiagnosticEvent.from("Placement drift: state=editor-moved anchor_x=115 bar_x=107")?["bar_x"] == "107" else {
            fputs("Missing editor reflow diagnostics\n", stderr)
            exit(1)
        }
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
        precondition(PublicDiagnosticEvent.from("Quota refresh unavailable: reason=rate-limited")?["state"] == "rate-limited")
        let backoff = PublicDiagnosticEvent.from("Quota trace: event=retry-scheduled outcome=rate-limited backoff_ms=60000 request_id=42 body=PRIVATE")
        precondition(backoff?["event"] == "quota-backoff" && backoff?["state"] == "rate-limited")
        precondition(backoff?["backoff_ms"] == "60000" && backoff?["request_id"] == nil && backoff?["body"] == nil)
        precondition(PublicDiagnosticEvent.from("Quota trace: event=retry-scheduled outcome=timeout") == nil)
        precondition(PublicDiagnosticEvent.from("Quota restart cache restored")?["state"] == "restored")
        precondition(PublicDiagnosticEvent.from("Quota restart cache restored PRIVATE") == nil)
        let cadence = PublicDiagnosticEvent.from("Quota connection started: foreground_interval_s=30 background_interval_s=60 request_timeout_s=6 first_read_timeout_s=10")
        precondition(cadence?["first_read_timeout_s"] == "10" && cadence?["request_timeout_s"] == "6")
        precondition(cadence?["foreground_interval_s"] == "30" && cadence?["background_interval_s"] == "60")
        precondition(PublicDiagnosticEvent.from("Overlay placement: aligned")?["state"] == "aligned")
        precondition(PublicDiagnosticEvent.from("Overlay placement reason: no-free-gap")?["state"] == "no-free-gap")
        precondition(PublicDiagnosticEvent.from("Main composer covered: sidebar-at-model")?["state"] == "sidebar-covered")
        precondition(PublicDiagnosticEvent.from("Main composer covered: sidebar-at-question-card")?["state"] == "sidebar-covered")
        precondition(PublicDiagnosticEvent.from("Overlay attachment: question-card-without-footer")?["state"] == "question-card-without-footer")
        precondition(PublicDiagnosticEvent.from("Overlay attachment: question-card-without-footer SECRET") == nil)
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
        let trace = "Placement recovery: phase=result episode=2 attempt=4 trigger=ax outcome=obstructed reason=sidebar-covered anchor=model-button fresh_anchor=true sidebar=true editor=true read_ms=12 periodic=true private=SECRET"
        let traceEvent = PublicDiagnosticEvent.from(trace)!
        precondition(traceEvent["state"] == "result" && traceEvent["episode"] == "2" && traceEvent["attempt"] == "4")
        precondition(traceEvent["anchor"] == "model-button" && traceEvent["sidebar"] == "true" && traceEvent["private"] == nil)
        precondition(traceEvent["reason"] == "sidebar-covered")
        precondition(traceEvent["trigger"] == "ax" && traceEvent["periodic"] == "true")
        precondition(PublicDiagnosticEvent.from(trace.replacingOccurrences(of: "trigger=ax", with: "trigger=anchor-watch"))?["trigger"] == "anchor-watch")
        precondition(PublicDiagnosticEvent.from(trace.replacingOccurrences(of: "periodic=true", with: "periodic=PRIVATE"))?["periodic"] == nil)
        precondition(PublicDiagnosticEvent.from(trace.replacingOccurrences(of: "reason=sidebar-covered", with: "reason=PRIVATE"))?["reason"] == nil)
        precondition(PublicDiagnosticEvent.from(trace + " question=confirmed-live")?["question"] == "confirmed-live")
        for tag in ["footer-empty", "footer-partial", "actions-unverified", "container-missing", "container-depth", "container-height", "container-bounds", "scan-limited", "hit-ancestor"] {
            precondition(PublicDiagnosticEvent.from(trace + " question=" + tag)?["question"] == tag)
        }
        precondition(PublicDiagnosticEvent.from(trace + " question=PRIVATE")?["question"] == nil)
        let menuTrace = "Placement recovery: phase=result trigger=ax reason=menu-covered menu_opened=true menu_closed=false gap_points=4 gap_hits=3 menu_probe=retained"
        let menuEvent = PublicDiagnosticEvent.from(menuTrace)!
        precondition(menuEvent["reason"] == "menu-covered" && menuEvent["menu_probe"] == "retained")
        precondition(menuEvent["menu_opened"] == "true" && menuEvent["menu_closed"] == "false")
        precondition(menuEvent["gap_points"] == "4" && menuEvent["gap_hits"] == "3")
        precondition(PublicDiagnosticEvent.from(menuTrace.replacingOccurrences(of: "menu_probe=retained", with: "menu_probe=PRIVATE"))?["menu_probe"] == nil)
        let announcedMenu = PublicDiagnosticEvent.from("Placement recovery: phase=result menu_probe=event menu_candidates=2 menu_bounds=1 menu_text=PRIVATE")!
        precondition(announcedMenu["menu_probe"] == "event" && announcedMenu["menu_candidates"] == "2" &&
                     announcedMenu["menu_bounds"] == "1" && announcedMenu["menu_text"] == nil)
        let observation = " sidebar_hit=true lookup_at_ms=1200 result_at_ms=1250 window_generation=8 card_motion=true card_editor_found=true"
        let sidebarHit = PublicDiagnosticEvent.from(trace + observation)
        precondition(sidebarHit?["sidebar_hit"] == "true" && sidebarHit?["lookup_at_ms"] == "1200" &&
                     sidebarHit?["result_at_ms"] == "1250" && sidebarHit?["window_generation"] == "8")
        guard sidebarHit?["card_motion"] == "true", sidebarHit?["card_editor_found"] == "true" else {
            fputs("Missing local question recovery markers\n", stderr)
            exit(EXIT_FAILURE)
        }
        precondition(PublicDiagnosticEvent.from(trace + " card_motion=PRIVATE")?["card_motion"] == nil)
        let scheduled = PublicDiagnosticEvent.from("Placement recovery: phase=scheduled" + observation)
        precondition(scheduled?["card_motion"] == nil && scheduled?["card_editor_found"] == nil)
        precondition(scheduled?["sidebar_hit"] == nil && scheduled?["lookup_at_ms"] == nil &&
                     scheduled?["window_generation"] == nil)
        let traceCount = captured.count
        log.notice(trace)
        log.notice(trace.replacingOccurrences(of: "attempt=4", with: "attempt=5"))
        precondition(captured.count == traceCount + 2, "Every attempt in a capture must survive release log suppression")
        print("Diagnostic log privacy and configuration tests passed")
    }
}
