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

    static func testMenuBarRing() {
        func entry(_ value: Int) -> QuotaDisplay {
            QuotaDisplay(percentText: "\(value)%", resetText: "", detailText: "", titleText: "", remainingPercent: value)
        }
        for scale in [1, 2] {
            func render(_ percent: Int, secondary: Int? = nil) -> NSBitmapImageRep {
                let entries = [entry(percent)] + (secondary.map { [entry($0)] } ?? [])
                let icon = QuotaFormatter.menuBarIcon(entries)!
                let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(icon.size.width) * scale,
                    pixelsHigh: Int(icon.size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)!
                image.size = icon.size
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
                icon.draw(in: NSRect(origin: .zero, size: icon.size), from: .zero, operation: .copy, fraction: 1)
                return image
            }
            let full = render(100), first = render(99), second = render(98), half = render(50)
            let x = Int(full.size.width / 2) * scale, y = Int(full.size.height / 2) * scale
            func alpha(_ image: NSBitmapImageRep, _ dx: Int, _ dy: Int) -> CGFloat {
                image.colorAt(x: x + dx, y: y + dy)!.alphaComponent
            }
            let top = -6 * scale
            guard alpha(full, -1, top) > 0.9, alpha(full, 0, top) > 0.9,
                  alpha(first, -1, top) < 0.55, alpha(first, 0, top) > 0.75,
                  alpha(second, -1, top) <= alpha(first, -1, top),
                  alpha(half, -6 * scale, 0) < 0.45, alpha(half, 6 * scale, 0) > 0.9 else {
                print("FAIL: \(scale)x menu bar must show a gap left of noon from 99% and use the right half at 50%")
                exit(1)
            }
            let tiny = render(1), zero = render(0)
            // Measure the visible stroke, including antialiasing, without changing the outside diameter.
            func thickness(_ image: NSBitmapImageRep) -> CGFloat {
                (0..<(image.pixelsWide - x)).reduce(CGFloat.zero) { $0 + alpha(image, $1, 0) } / CGFloat(scale)
            }
            guard abs(thickness(full) - 2.5) < 0.2, abs(thickness(zero) - 3) < 0.2 else {
                print("FAIL: \(scale)x menu bar line widths were \(thickness(full)), \(thickness(zero))")
                exit(1)
            }
            func checkInk(_ image: NSBitmapImageRep, _ expected: NSColor, _ label: String) {
                let color = expected.usingColorSpace(.sRGB)!
                for row in 0..<image.pixelsHigh {
                    for column in 0..<image.pixelsWide {
                        let pixel = image.colorAt(x: column, y: row)!.usingColorSpace(.sRGB)!
                        if pixel.alphaComponent > 0.9,
                           abs(pixel.redComponent - color.redComponent) < 0.05,
                           abs(pixel.greenComponent - color.greenComponent) < 0.05,
                           abs(pixel.blueComponent - color.blueComponent) < 0.05 { return }
                    }
                }
                print("FAIL: \(scale)x menu bar ink at \(label)")
                exit(1)
            }
            checkInk(full, .systemGreen, "100%")
            checkInk(render(30), .systemGreen, "30%")
            checkInk(render(29), .systemOrange, "29%")
            checkInk(render(11), .systemOrange, "11%")
            checkInk(render(10), .systemRed, "10%")
            checkInk(tiny, .systemRed, "1%")
            checkInk(zero, .systemRed, "0%")
            checkInk(render(50, secondary: 10), .systemRed, "secondary warning")
            checkInk(render(50), .systemGreen, "warning cleared")
            precondition(alpha(tiny, 0, top) > 0.8 && alpha(tiny, 0, -top) < 0.45)
            let exhausted = zero.colorAt(x: x, y: y - top)!.usingColorSpace(.sRGB)!
            precondition(exhausted.alphaComponent > 0.9 && exhausted.redComponent > exhausted.greenComponent)
        }
    }

    static func main() {
        testMenuWarning()
        testMenuBarRing()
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
        for percent in [100, 99, 11, 10, 6, 1, 0] {
            let low = QuotaDisplay(percentText: "\(percent)%", resetText: "", detailText: "", titleText: "", remainingPercent: percent)
            for entries in [[low], [low, ordered[0]], [ordered[0], low]] {
                let icon = QuotaFormatter.menuBarIcon(entries)
                precondition(icon != nil && icon !== regularIcon)
                precondition(QuotaFormatter.menuBarIcon(entries) === icon, "Unchanged quota should reuse the current icon")
                precondition(icon?.isTemplate == false, "AppKit must preserve the percentage ring color")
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
        let recovered = QuotaFormatter.menuBarIcon([ordered[0]])
        precondition(recovered?.isTemplate == false && recovered !== regularIcon)
        precondition(QuotaFormatter.menuBarIcon(ordered) === recovered, "The first percentage sets the ring length")
        precondition(QuotaFormatter.menuBarIcon([ordered[1], ordered[0]]) !== recovered)
        precondition(QuotaFormatter.menuBarIcon([QuotaFormatter.missingFiveHour(in: .english)]) === regularIcon)
        print("Formatter tests passed")
    }
}
