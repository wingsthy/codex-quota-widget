import Foundation
import OSLog

@main
enum UnifiedLogFixture {
    static func main() {
        guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix("quota-fixture-") else { return }
        let category = CommandLine.arguments[1]
        let subsystem = "com.wingsthy.codex.quotaoverlay"
        let diagnostic = DiagnosticLog(subsystem: subsystem, category: category, configuration: .init())
        diagnostic.notice("Placement recovery: phase=result episode=1 attempt=2 trigger=anchor-watch periodic=true outcome=aligned anchor=native-ring ordered=true read_ms=12")
        diagnostic.notice("Quota trace: event=timeout-source stage=read source_hint=no-stdout-reply consecutive_timeouts=2 server_running=true select_ms=17")
        diagnostic.notice("Overlay presentation: ordered=true on_screen=true")

        let log = Logger(subsystem: subsystem, category: category)
        log.notice("Debug detail: PRIVATE-SYNTHETIC-LOG")
        let synthetic = #"{"type":"quota-overlay-event","event":"quota-started","path":"PRIVATE-SYNTHETIC-PATH","pid":123,"remaining":86}"#
        log.notice("\(synthetic, privacy: .public)")
    }
}
