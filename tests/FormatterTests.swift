import Foundation

@main
struct FormatterTests {
    static func check(_ actual: String, _ expected: String, _ name: String) {
        guard actual == expected else {
            fputs("FAIL \(name): \(actual) != \(expected)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        let zone = TimeZone(secondsFromGMT: 8 * 3600)!
        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 54, resets_at: 86400)
        let other = QuotaWindow(bucket: "other", label: "Other", window_minutes: 300, remaining_percent: 80, resets_at: nil)
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: 0, windows: [week, other])
        check(QuotaFormatter.title(snapshot, now: Date(timeIntervalSince1970: 1), timeZone: zone), "Codex 7天 54% ↻01/02 08:00 | Other 5小时 80% ↻未知", "windows and reset dates")
        let expired = QuotaSnapshot(status: "ok", fetched_at: 0, windows: [QuotaWindow(bucket: "codex", label: nil, window_minutes: nil, remaining_percent: nil, resets_at: 86400)])
        check(QuotaFormatter.title(expired, now: Date(timeIntervalSince1970: 86401), timeZone: zone), "Codex 额度 --% ↻待刷新", "unknown and elapsed reset")
        let items = QuotaFormatter.entries(snapshot, now: Date(timeIntervalSince1970: 1), timeZone: zone)
        check(items[0].percentText, "54%", "visible percentage")
        check(items[0].detailText, "7天 · ↻01/02 08:00", "visible reset label")
        check(items[1].detailText, "Other 5小时 · ↻未知", "additional bucket label")
        let fiveHour = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 83, resets_at: 86400)
        let weekly = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 64, resets_at: 172800)
        let plus = QuotaSnapshot(status: "ok", fetched_at: 0, windows: [fiveHour, weekly])
        let plusItems = QuotaFormatter.entries(plus, now: Date(timeIntervalSince1970: 1), timeZone: zone)
        check(plusItems.first!.percentText, "83%", "five-hour primary is the visible window")
        check(plusItems.first!.detailText, "5小时 · ↻01/02 08:00", "five-hour reset is independent")
        check(plusItems[1].detailText, "7天 · ↻01/03 08:00", "weekly window remains available in details")
        print("Formatter tests passed")
    }
}
