import AppKit

struct QuotaResetCredit: Decodable, Equatable {
    let expiresAt: Int?
    var grantedAt: Int? = nil

    func remainingValidityPercent(at now: Date) -> Int? {
        guard let grantedAt, let expiresAt, expiresAt > grantedAt else { return nil }
        let remaining = Double(expiresAt) - now.timeIntervalSince1970
        guard remaining > 0 else { return 0 }
        let duration = Double(expiresAt) - Double(grantedAt)
        return max(1, Int((100 * min(1, remaining / duration)).rounded()))
    }

    func remainingDays(at now: Date, calendar: Calendar = .current) -> Int? {
        guard let expiresAt, Double(expiresAt) > now.timeIntervalSince1970 else { return nil }
        let end = Date(timeIntervalSince1970: TimeInterval(expiresAt))
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: end)).day
    }

    func remainingLabel(at now: Date, language: QuotaLanguage, calendar: Calendar = .current) -> String {
        guard expiresAt != nil else { return language.text("长期有效", "No expiry") }
        guard let days = remainingDays(at: now, calendar: calendar) else { return language.text("已到期", "Expired") }
        switch days {
        case 0: return language.text("今天到期", "Expires today")
        case 1: return language.text("明天到期", "Expires tomorrow")
        default: return language.text("\(days) 天后到期", "Expires in \(days) days")
        }
    }
}

struct QuotaWindow: Decodable, Equatable {
    let bucket: String
    let label: String?
    let window_minutes: Int?
    let remaining_percent: Int?
    let resets_at: TimeInterval?
    private var observedReset = false

    init(bucket: String, label: String?, window_minutes: Int?, remaining_percent: Int?, resets_at: TimeInterval?) {
        self.bucket = bucket
        self.label = label
        self.window_minutes = window_minutes
        self.remaining_percent = remaining_percent
        self.resets_at = resets_at
    }

    private enum CodingKeys: String, CodingKey {
        case bucket, label, window_minutes, remaining_percent, resets_at
    }

    var resetDate: Date? {
        resets_at.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }

    func displayState(at now: Date) -> QuotaWindowDisplayState {
        let reset = resetDate
        let secondsLeft = reset.map { observedReset ? 0 : $0.timeIntervalSince(now) }
        let due = secondsLeft.map { $0 <= 0 } ?? false
        return QuotaWindowDisplayState(resetDate: reset, secondsLeft: secondsLeft, resetDue: due,
                                       remainingPercent: due ? nil : remaining_percent.map { min(100, max(0, $0)) })
    }

    func markingResetDue() -> Self {
        var window = Self(bucket: bucket, label: label, window_minutes: window_minutes, remaining_percent: nil, resets_at: resets_at)
        window.observedReset = true
        return window
    }
}

struct QuotaWindowDisplayState {
    let resetDate: Date?
    let secondsLeft: TimeInterval?
    let resetDue: Bool
    let remainingPercent: Int?
}

enum QuotaDailyBudget: Equatable {
    case perDay(Double)
    case restOfCycle(Int)

    private static let day: TimeInterval = 86_400

    init?(window: QuotaWindow, at now: Date) {
        guard window.window_minutes == 10_080 else { return nil }
        let state = window.displayState(at: now)
        guard let seconds = state.secondsLeft, seconds > 0, seconds <= 7 * Self.day + 60,
              let percent = state.remainingPercent else { return nil }
        self = seconds < Self.day ? .restOfCycle(percent) : .perDay(Double(percent) * Self.day / seconds)
    }

    static func nextTransition(for window: QuotaWindow, at now: Date) -> Date? {
        guard case .perDay? = Self(window: window, at: now) else { return nil }
        // Exactly 24 hours still has a daily budget.
        return window.resetDate?.addingTimeInterval(-day + 0.001)
    }

    func title(in language: QuotaLanguage) -> String {
        switch self {
        case .perDay(let percent):
            let amount = percent > 0 && percent < 0.1 ? "<0.1%" :
                "\((floor(percent * 10) / 10).formatted(.number.precision(.fractionLength(0...1))))%"
            return language.text("建议每天使用本周总额度的 \(amount) 以内", "Daily budget: \(amount) of the weekly quota")
        case .restOfCycle(let percent):
            return language.text("本周期还可用 \(percent)%", "\(percent)% available for the rest of this cycle")
        }
    }
}

struct QuotaSnapshot: Decodable, Equatable {
    let status: String
    let fetched_at: TimeInterval
    private(set) var windows: [QuotaWindow]
    let plan_type: String?
    let reset_credits_available: Int?
    let usage_request_id: Int?
    private let usage_account_key: String?

    func hasUsableWindow(at now: Date) -> Bool {
        status == "ok" && windows.contains { $0.displayState(at: now).remainingPercent != nil }
    }

    func replacingWindows(_ windows: [QuotaWindow]) -> Self {
        var current = self
        current.windows = windows
        return current
    }

    var verifiedUsageAccount: String? {
        guard usage_request_id.map({ $0 > 0 }) == true else { return nil }
        return Self.validUsageAccount(usage_account_key)
    }

    static func validUsageAccount(_ value: String?) -> String? {
        guard let value, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    init(status: String, fetched_at: TimeInterval, windows: [QuotaWindow],
         plan_type: String? = nil, reset_credits_available: Int? = nil, usage_request_id: Int? = nil,
         usage_account_key: String? = nil) {
        self.status = status
        self.fetched_at = fetched_at
        self.windows = windows
        self.plan_type = plan_type
        self.reset_credits_available = reset_credits_available
        self.usage_account_key = usage_account_key
        self.usage_request_id = usage_request_id
    }
}

struct QuotaDisplay: Equatable {
    let percentText: String
    let resetText: String
    let detailText: String
    let titleText: String
    let remainingPercent: Int?
    var dateText: String? = nil
    var periodText = ""
    var compactResetText: String? = nil

    var compactAmount: String { percentText.isEmpty ? (compactResetText ?? resetText) : percentText }
    var isLowInMenuBar: Bool { remainingPercent.map { $0 <= MenuBarQuotaWarning.threshold } ?? false }
    var labeledPercent: String { periodText.isEmpty ? compactAmount : "\(periodText) \(compactAmount)" }
}

enum QuotaDisplayPolicy: String, CaseIterable {
    case automatic, fiveHour, weekly, lowest, dual

    var title: String {
        switch self {
        case .automatic: return "默认周期"
        case .fiveHour: return "优先 5 小时"
        case .weekly: return "优先周额度"
        case .lowest: return "剩余比例最低"
        case .dual: return "双周期"
        }
    }
    var needsPeriodLabel: Bool { self != .automatic }
}

enum QuotaDateStyle: String, CaseIterable {
    case monthFirst, dayFirst

    var pattern: String { self == .monthFirst ? "MM/dd" : "dd/MM" }
    var title: String { self == .monthFirst ? "月/日" : "日/月" }
}

// Selection is display-only. Never compare unrelated quota buckets or change
// the source snapshot consumed by the overview and the reader lifecycle.
struct QuotaPeriodSelection {
    private struct Identity: Equatable {
        let bucket: String
        let period: Int?
        init(_ window: QuotaWindow) { bucket = window.bucket; period = window.window_minutes }
    }
    private var previous: Identity?

    mutating func reset() { previous = nil }

    mutating func indices(for windows: [QuotaWindow], policy: QuotaDisplayPolicy, now: Date) -> [Int] {
        guard let primary = windows.first else { reset(); return [] }
        let candidates = windows.indices.filter { windows[$0].bucket == primary.bucket }
        let fiveHour = candidates.first { windows[$0].window_minutes == 300 }
        let weekly = candidates.first { windows[$0].window_minutes == 10_080 }
        let indices: [Int]
        switch policy {
        case .automatic: indices = [0]
        case .fiveHour: indices = fiveHour.map { [$0] } ?? []
        case .weekly: indices = [weekly ?? 0]
        case .dual:
            if let fiveHour, let weekly { indices = [fiveHour, weekly] }
            else { indices = [fiveHour ?? weekly ?? 0] }
        case .lowest:
            let readings = candidates.compactMap { index in
                windows[index].displayState(at: now).remainingPercent.map { (index: index, percent: $0) }
            }
            if let minimum = readings.map(\.percent).min() {
                let tied = readings.filter { $0.percent == minimum }.map(\.index)
                let retained = tied.first { Identity(windows[$0]) == previous }
                indices = [retained ?? tied[0]]
            } else {
                indices = []
            }
        }
        if let first = indices.first { previous = Identity(windows[first]) }
        return indices
    }
}

// Formatting only; never caches quota freshness, layout, or visibility decisions.
// Owned by the main-thread controller and bounded to one display snapshot.
struct QuotaDisplayCache {
    struct Result {
        let entries: [QuotaDisplay]
        let reused: Bool
    }
    private struct Key: Equatable {
        let windows: [QuotaWindow]
        let expired: [Bool]
        let timeZone: TimeZone
        let dateStyle: QuotaDateStyle
        let isChinese: Bool
    }
    private var key: Key?
    private var formatted: [QuotaDisplay] = []

    mutating func entries(_ snapshot: QuotaSnapshot, now: Date = Date(), timeZone: TimeZone = .current,
                          dateStyle: QuotaDateStyle = .monthFirst, language: QuotaLanguage = .chinese) -> Result {
        let current = Key(windows: snapshot.windows,
                          expired: snapshot.windows.map { $0.displayState(at: now).resetDue }, timeZone: timeZone,
                          dateStyle: dateStyle, isChinese: language.isChinese)
        if key == current { return Result(entries: formatted, reused: true) }
        formatted = QuotaFormatter.entries(snapshot, now: now, timeZone: timeZone, dateStyle: dateStyle, language: language)
        key = current
        return Result(entries: formatted, reused: false)
    }
}

// Match the same quota cycle even when a dual-period selection changes order.
// A repaint can carry an existing pulse forward, but cannot extend it.
struct MenuBarQuotaWarning {
    static let threshold = 10
    static let duration: TimeInterval = 1.2

    private var previous: [QuotaWindow] = []
    private var deadlines: [Int: TimeInterval] = [:]

    mutating func observe(_ windows: [QuotaWindow], now: Date, uptime: TimeInterval, cached: Bool) -> Bool {
        var next: [Int: TimeInterval] = [:]
        var started = false
        for (index, window) in windows.enumerated() {
            guard let percent = window.displayState(at: now).remainingPercent, percent > 0, percent <= Self.threshold,
                  let prior = previous.firstIndex(where: {
                      $0.bucket == window.bucket && $0.window_minutes == window.window_minutes &&
                      $0.resets_at == window.resets_at
                  }) else { continue }
            if let deadline = deadlines[prior], deadline > uptime {
                next[index] = deadline
            } else if !cached, let old = previous[prior].displayState(at: now).remainingPercent, old > Self.threshold {
                next[index] = uptime + Self.duration
                started = true
            }
        }
        previous = windows
        deadlines = next
        return started
    }

    func redIndices(at uptime: TimeInterval) -> IndexSet {
        IndexSet(deadlines.compactMap { $0.value > uptime ? $0.key : nil })
    }
}

// Composer and menu bar both draw in flipped coordinates, with noon at the top.
enum QuotaRing {
    static func draw(_ percent: Int?, in ring: NSRect, lineWidth: CGFloat = 2,
                     trackColor: NSColor, progressColor: (Int) -> NSColor) {
        let track = NSBezierPath(ovalIn: ring)
        track.lineWidth = lineWidth
        trackColor.setStroke()
        track.stroke()
        guard let percent, percent > 0 else { return }

        let color = progressColor(percent)
        color.setStroke()
        if percent >= 100 {
            track.stroke()
            return
        }

        // In flipped coordinates the used portion opens counterclockwise from noon.
        // Inset both endpoints by the angle subtended by a round cap's radius.
        let center = NSPoint(x: ring.midX, y: ring.midY)
        let radius = ring.width / 2
        let capRadius = track.lineWidth / 2
        let capAngle = asin(capRadius / radius) * 180 / .pi
        let noon: CGFloat = 270
        // A 6° minimum gap exposes the track at 1×. Only 99% needs this floor.
        let usedAngle = max(6, 360 * CGFloat(100 - percent) / 100)
        let sweep = 360 - usedAngle
        if sweep <= 2 * capAngle {
            // A shorter stroke would wrap around. Keep one cap at the arc midpoint.
            let angle = (noon + sweep / 2) * .pi / 180
            let dot = NSRect(x: center.x + radius * cos(angle) - capRadius,
                             y: center.y + radius * sin(angle) - capRadius,
                             width: track.lineWidth, height: track.lineWidth)
            color.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return
        }
        let progress = NSBezierPath()
        progress.lineWidth = track.lineWidth
        progress.lineCapStyle = .round
        progress.appendArc(withCenter: center, radius: radius, startAngle: noon + capAngle,
                           endAngle: noon + sweep - capAngle, clockwise: false)
        progress.stroke()
    }
}

enum QuotaFormatter {
    private static let menuBarPercentFont = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
    private static let menuBarGauge = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: nil)
    private static let lowMenuBarGauge: NSImage? = {
        let style = NSImage.SymbolConfiguration(pointSize: 14, weight: .bold)
            .applying(.init(paletteColors: [.systemRed]))
        guard let gauge = menuBarGauge, let image = gauge.withSymbolConfiguration(style) else { return nil }
        image.size = gauge.size
        image.isTemplate = false
        return image
    }()
    // Reuse the same image on identical reads and when only the title's warning pulse changes.
    private static let menuBarRings: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 4
        return cache
    }()

    static func missingFiveHour(in language: QuotaLanguage) -> QuotaDisplay {
        let detail = language.text("本次读取未返回 5 小时额度", "5-hour quota was not returned")
        return QuotaDisplay(percentText: "—", resetText: "", detailText: detail, titleText: detail,
                            remainingPercent: nil, periodText: "5h")
    }

    static func menuBarIcon(_ entries: [QuotaDisplay]) -> NSImage? {
        // The arc follows the first displayed percentage. Either period can still warn.
        let low = entries.contains(where: \.isLowInMenuBar)
        guard let percent = entries.first?.remainingPercent else {
            return low ? lowMenuBarGauge : menuBarGauge
        }
        let key = "\(percent)-\(low)" as NSString
        if let icon = menuBarRings.object(forKey: key) { return icon }
        let size = menuBarGauge?.size ?? NSSize(width: 15, height: 15)
        let image = NSImage(size: size, flipped: true) { bounds in
            let width: CGFloat = low ? 3 : 2.5
            // Align noon to a pixel boundary even when the symbol canvas is an odd size.
            let radius = min(7, floor(min(bounds.width, bounds.height) / 2)) - width / 2
            let ring = NSRect(x: floor(bounds.midX) - radius, y: floor(bounds.midY) - radius,
                              width: 2 * radius, height: 2 * radius)
            let ink: NSColor = low ? .systemRed : (percent < 30 ? .systemOrange : .systemGreen)
            QuotaRing.draw(percent, in: ring, lineWidth: width,
                           trackColor: percent == 0 ? ink : ink.withAlphaComponent(0.25),
                           progressColor: { _ in ink })
            return true
        }
        // Template tinting would replace the quota color with the menu bar's text color.
        image.isTemplate = false
        if let gauge = menuBarGauge { image.alignmentRect = gauge.alignmentRect }
        menuBarRings.setObject(image, forKey: key)
        return image
    }

    static func menuBarTitle(_ entries: [QuotaDisplay], redIndices: IndexSet = []) -> NSAttributedString {
        guard !entries.isEmpty else { return NSAttributedString(string: "—") }
        let title = NSMutableAttributedString(string: "")
        for (index, entry) in entries.enumerated() {
            if title.length > 0 { title.append(NSAttributedString(string: " / ")) }
            var attributes: [NSAttributedString.Key: Any] = [:]
            if entry.remainingPercent != nil {
                attributes[.font] = menuBarPercentFont
                if entry.isLowInMenuBar {
                    let red = entry.remainingPercent == 0 || redIndices.contains(index)
                    attributes[.foregroundColor] = red ? NSColor.systemRed : NSColor.white
                }
            }
            title.append(NSAttributedString(string: entry.compactAmount, attributes: attributes))
        }
        return title
    }

    static func entries(_ snapshot: QuotaSnapshot, now: Date = Date(), timeZone: TimeZone = .current,
                        dateStyle: QuotaDateStyle = .monthFirst, language: QuotaLanguage = .chinese) -> [QuotaDisplay] {
        snapshot.windows.map { window in
            let bucket = window.bucket == "codex" ? "Codex" : (window.label ?? window.bucket)
            let duration = windowLength(window.window_minutes, language: language)
            let state = window.displayState(at: now)
            let percent = state.remainingPercent.map { "\($0)%" } ?? (state.resetDue ? "" : language.shortUnknown)
            let reset: String
            let day: String?
            if state.resetDue {
                reset = language.text("待刷新", "Awaiting update")
                day = nil
            } else if let date = state.resetDate {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = timeZone
                formatter.dateFormat = dateStyle.pattern
                day = formatter.string(from: date)
                formatter.dateFormat = dateStyle.pattern + " HH:mm"
                reset = formatter.string(from: date)
            } else {
                reset = language.text("未知", "Unknown")
                day = nil
            }
            let prefix = window.bucket == "codex" ? "" : "\(bucket) "
            let spokenPercent = state.remainingPercent == nil ? language.text("剩余额度未知", "Remaining quota unknown") : percent
            let title = state.resetDue ? "\(bucket) \(duration) \(reset)" : "\(bucket) \(duration) \(spokenPercent) ↻\(reset)"
            return QuotaDisplay(percentText: percent,
                                resetText: reset,
                                detailText: "\(prefix)\(duration) · ↻\(reset)",
                                titleText: title,
                                remainingPercent: state.remainingPercent, dateText: day,
                                periodText: shortPeriod(window.window_minutes, language: language),
                                compactResetText: state.resetDue ? language.text("待刷新", "Due") : nil)
        }
    }

    static func title(_ snapshot: QuotaSnapshot, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        entries(snapshot, now: now, timeZone: timeZone).map(\.titleText).joined(separator: " | ")
    }

    static func windowLength(_ minutes: Int?, language: QuotaLanguage = .chinese) -> String {
        guard let minutes = minutes, minutes > 0 else { return language.text("额度", "Quota") }
        if minutes % 1440 == 0 { return "\(minutes / 1440)" + language.text("天", "d") }
        if minutes % 60 == 0 { return "\(minutes / 60)" + language.text("小时", "h") }
        return "\(minutes)" + language.text("分钟", "m")
    }

    static func shortPeriod(_ minutes: Int?, language: QuotaLanguage = .chinese) -> String {
        switch minutes {
        case 300: return "5h"
        case 10_080: return language.text("周", "Week")
        default: return windowLength(minutes, language: language)
        }
    }
}
