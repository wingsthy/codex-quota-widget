import AppKit

@main
struct FormatterTests {
    static func check(_ actual: String, _ expected: String, _ name: String) {
        guard actual == expected else {
            fputs("FAIL \(name): \(actual) != \(expected)\n", stderr)
            exit(1)
        }
    }

    static func testMenuWarning() {
        let now = Date(timeIntervalSince1970: 1000)
        func period(_ percent: Int, _ minutes: Int = 300, reset: Double = 2000) -> QuotaWindow {
            QuotaWindow(bucket: "codex", label: nil, window_minutes: minutes, remaining_percent: percent, resets_at: reset)
        }
        var warning = MenuBarQuotaWarning()
        func observe(_ windows: [QuotaWindow], _ uptime: Double, cached: Bool = false) -> Bool {
            warning.observe(windows, now: now, uptime: uptime, cached: cached)
        }
        precondition(!observe([period(10)], 0), "Starting at a low percentage is not a crossing")
        precondition(!observe([period(11), period(12, 10080)], 1))
        precondition(observe([period(10), period(12, 10080)], 2))
        precondition(warning.redIndices(at: 2) == IndexSet(integer: 0))
        precondition(!observe([period(9), period(12, 10080)], 2.2))
        precondition(observe([period(9), period(8, 10080)], 2.5), "A skipped threshold still counts")
        precondition(warning.redIndices(at: 2.6) == IndexSet([0, 1]))
        precondition(warning.redIndices(at: 3.2) == IndexSet(integer: 1))
        precondition(warning.redIndices(at: 3.71).isEmpty)
        precondition(!observe([period(0), period(7, 10080)], 4))
        precondition(!observe([period(11)], 5))
        precondition(!observe([period(10, reset: 3000)], 6), "A new cycle is not a crossing")
        precondition(!observe([period(15)], 7))
        precondition(!observe([period(9)], 8, cached: true))
        precondition(!observe([period(9)], 9))
        precondition(!observe([period(14)], 10))
        precondition(observe([period(10)], 11))
        precondition(!observe([period(11)], 11.1))
        precondition(warning.redIndices(at: 11.1).isEmpty)
        precondition(!observe([period(8, reset: 1000)], 12))
        precondition(!observe([period(15)], 13))
        precondition(!observe([period(0)], 14), "Zero stays red without scheduling a transient pulse")
        let mixed = QuotaSnapshot(status: "ok", fetched_at: 1000, windows: [period(0), period(10, 10080)])
        let entries = QuotaFormatter.entries(mixed, now: now)
        let title = QuotaFormatter.menuBarTitle(entries)
        precondition(title.string == "0% / 10%")
        precondition(title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed)
        precondition(title.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? NSColor == .white)
    }

    static func main() {
        testMenuWarning()
        let zone = TimeZone(secondsFromGMT: 8 * 3600)!
        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 54, resets_at: 86400)
        let other = QuotaWindow(bucket: "other", label: "Other", window_minutes: 300, remaining_percent: 80, resets_at: nil)
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: 0, windows: [week, other])
        check(QuotaFormatter.title(snapshot, now: Date(timeIntervalSince1970: 1), timeZone: zone), "Codex 7天 54% ↻01/02 08:00 | Other 5小时 80% ↻未知", "windows and reset dates")
        let expired = QuotaSnapshot(status: "ok", fetched_at: 0, windows: [QuotaWindow(bucket: "codex", label: nil, window_minutes: nil, remaining_percent: nil, resets_at: 86400)])
        check(QuotaFormatter.title(expired, now: Date(timeIntervalSince1970: 86401), timeZone: zone), "Codex 额度 待刷新", "elapsed reset")
        let items = QuotaFormatter.entries(snapshot, now: Date(timeIntervalSince1970: 1), timeZone: zone)
        check(items[0].percentText, "54%", "visible percentage")
        check(items[0].detailText, "7天 · ↻01/02 08:00", "visible reset label")
        check(items[1].detailText, "Other 5小时 · ↻未知", "additional bucket label")
        let fiveHour = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 83, resets_at: 86400)
        let budgetWindow = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 30, resets_at: 500_000)
        precondition(QuotaDailyBudget(window: budgetWindow, at: Date(timeIntervalSince1970: 500_000 - 72 * 3_600)) == .perDay(10))
        precondition(QuotaDailyBudget(window: budgetWindow, at: Date(timeIntervalSince1970: 500_000 - 86_400)) == .perDay(30))
        precondition(QuotaDailyBudget(window: budgetWindow, at: Date(timeIntervalSince1970: 500_000 - 86_399)) == .restOfCycle(30))
        precondition(QuotaDailyBudget(window: budgetWindow, at: Date(timeIntervalSince1970: 500_000)) == nil)
        precondition(QuotaDailyBudget(window: fiveHour, at: Date(timeIntervalSince1970: 84_000)) == nil)
        let weekly = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 64, resets_at: 172800)
        let plus = QuotaSnapshot(status: "ok", fetched_at: 0, windows: [fiveHour, weekly])
        let plusItems = QuotaFormatter.entries(plus, now: Date(timeIntervalSince1970: 1), timeZone: zone)
        check(plusItems.first!.percentText, "83%", "five-hour primary is the visible window")
        check(plusItems.first!.detailText, "5小时 · ↻01/02 08:00", "five-hour reset is independent")
        check(plusItems[1].detailText, "7天 · ↻01/03 08:00", "weekly window remains available in details")
        for (time, active) in [(86399.0, true), (86400.0, false), (86401.0, false)] {
            let now = Date(timeIntervalSince1970: time)
            let entries = QuotaFormatter.entries(plus, now: now, timeZone: zone)
            precondition(entries[0].remainingPercent == (active ? 83 : nil))
            check(entries[0].percentText, active ? "83%" : "", "percent at reset boundary")
            precondition(entries[0].titleText.contains("83%") == active)
            precondition(entries[0].detailText.contains("待刷新") == !active)
            precondition(entries[1].remainingPercent == 64)
        }
        let next = QuotaSnapshot(status: "ok", fetched_at: 86402, windows: [
            QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 100, resets_at: 104402),
            weekly
        ])
        let fresh = QuotaFormatter.entries(next, now: Date(timeIntervalSince1970: 86402), timeZone: zone)
        check(fresh[0].percentText, "100%", "new window restores the percentage")
        let missing = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: nil, resets_at: nil)
        let empty = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 0, resets_at: 172800)
        let mixed = QuotaSnapshot(status: "ok", fetched_at: 86402, windows: [missing, empty])
        let rendered = QuotaFormatter.entries(mixed, now: Date(timeIntervalSince1970: 86402), language: .english)
        precondition(rendered[0].remainingPercent == nil && rendered[0].percentText == "N/A" &&
                     rendered[0].titleText.contains("Remaining quota unknown"))
        precondition(rendered[1].remainingPercent == 0 && rendered[1].titleText.contains("0%"))
        precondition(QuotaFormatter.entries(snapshot, now: Date(timeIntervalSince1970: 86401), timeZone: zone)[1]
            .remainingPercent == 80, "Missing reset time must not expire a fresh reading")
        let time = Date(timeIntervalSince1970: 86400)
        let english = QuotaFormatter.entries(plus, now: time, timeZone: zone, language: .english)
        check(english[0].labeledPercent, "5h Due", "narrow reset indication")
        precondition(english[0].titleText.contains("Awaiting update") && english[0].remainingPercent == nil)
        check(english[1].labeledPercent, "Week 64%", "the other period stays readable")
        var selection = QuotaPeriodSelection()
        precondition(selection.indices(for: plus.windows, policy: .automatic, now: time) == [0])
        precondition(selection.indices(for: plus.windows, policy: .fiveHour, now: time) == [0],
                     "A fixed expired period must retain its identity")
        precondition(selection.indices(for: [weekly], policy: .fiveHour, now: time).isEmpty)
        precondition(selection.indices(for: [weekly, other], policy: .fiveHour, now: time).isEmpty)
        precondition(selection.indices(for: [weekly, fiveHour], policy: .fiveHour, now: time) == [1])
        precondition(QuotaFormatter.missingFiveHour(in: .chinese).labeledPercent == "5h —")
        precondition(selection.indices(for: [weekly, fiveHour], policy: .dual, now: time) == [1, 0])
        precondition(selection.indices(for: [fiveHour, weekly, other], policy: .lowest, now: time) == [1])
        let tied = QuotaWindow(bucket: weekly.bucket, label: nil, window_minutes: 300, remaining_percent: 64, resets_at: 200000)
        precondition(selection.indices(for: [tied, weekly], policy: .lowest, now: time) == [1],
                     "A tie must keep the selected period across reordering")
        precondition(selection.indices(for: [fiveHour], policy: .lowest, now: time).isEmpty)
        let ordered = QuotaFormatter.entries(plus, now: Date(timeIntervalSince1970: 1), timeZone: zone, dateStyle: .dayFirst)
        check(ordered[0].dateText ?? "", "02/01", "alternative date order")
        check(ordered[0].labeledPercent, "5h 83%", "compact period label")
        check(QuotaFormatter.menuBarTitle([ordered[0]]).string, "83%", "one percentage")
        let due = QuotaFormatter.menuBarTitle(Array(english.prefix(2)))
        check(due.string, "Due / 64%", "dual mode preserves order after a reset")
        precondition(due.attribute(.foregroundColor, at: 0, effectiveRange: nil) == nil)
        precondition(due.attribute(.font, at: 0, effectiveRange: nil) == nil)
        check(QuotaFormatter.menuBarTitle([]).string, "—", "empty menu bar quota")
        let menuBarFont = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        let regularIcon = QuotaFormatter.menuBarIcon([])
        precondition(regularIcon?.isTemplate == true)
        precondition(QuotaFormatter.menuBarIcon(english) === regularIcon, "An expired window does not trigger a low-quota warning")
        for percent in [100, 11, 10, 6, 1, 0] {
            let low = QuotaDisplay(percentText: "\(percent)%", resetText: "", detailText: "", titleText: "", remainingPercent: percent)
            for entries in [[low], [low, ordered[0]], [ordered[0], low]] {
                let icon = QuotaFormatter.menuBarIcon(entries)
                precondition(icon != nil && (icon === regularIcon) == (percent > 10))
                precondition(icon?.isTemplate == (percent > 10))
                precondition(icon?.size == regularIcon?.size, "A low-quota icon must not move the percentage")
                let title = QuotaFormatter.menuBarTitle(entries)
                check(title.string, entries.map(\.percentText).joined(separator: " / "), "menu bar percentages")
                let range = (title.string as NSString).range(of: low.percentText)
                let pulse = QuotaFormatter.menuBarTitle(entries, redIndices: IndexSet(integer: entries.firstIndex(of: low)!))
                for i in 0..<title.length {
                    let color = title.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor
                    let lowDigit = percent <= 10 && NSLocationInRange(i, range)
                    precondition(color == (lowDigit ? (percent == 0 ? .systemRed : .white) : nil))
                    let pulseColor = pulse.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor
                    precondition(pulseColor == (lowDigit ? .systemRed : nil))
                    if NSLocationInRange(i, range) {
                        precondition(title.attribute(.font, at: i, effectiveRange: nil) as? NSFont == menuBarFont)
                    }
                }
            }
        }
        precondition(QuotaFormatter.menuBarIcon([ordered[0]]) === regularIcon, "Recovered quota uses the system icon again")
        print("Formatter tests passed")
    }
}
