import Foundation

struct QuotaWindow: Decodable, Equatable {
    let bucket: String
    let label: String?
    let window_minutes: Int?
    let remaining_percent: Int?
    let resets_at: TimeInterval?
}

struct QuotaSnapshot: Decodable {
    let status: String
    let fetched_at: TimeInterval
    let windows: [QuotaWindow]
}

struct QuotaDisplay: Equatable {
    let percentText: String
    let resetText: String
    let detailText: String
    let titleText: String
    let remainingPercent: Int?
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
    }
    private var key: Key?
    private var formatted: [QuotaDisplay] = []

    mutating func entries(_ snapshot: QuotaSnapshot, now: Date = Date(), timeZone: TimeZone = .current) -> Result {
        let current = Key(windows: snapshot.windows, expired: snapshot.windows.map {
            $0.resets_at.map { $0 <= now.timeIntervalSince1970 } ?? false
        }, timeZone: timeZone)
        if key == current { return Result(entries: formatted, reused: true) }
        formatted = QuotaFormatter.entries(snapshot, now: now, timeZone: timeZone)
        key = current
        return Result(entries: formatted, reused: false)
    }
}

enum QuotaFormatter {
    static func entries(_ snapshot: QuotaSnapshot, now: Date = Date(), timeZone: TimeZone = .current) -> [QuotaDisplay] {
        snapshot.windows.map { window in
            let bucket = window.bucket == "codex" ? "Codex" : (window.label ?? window.bucket)
            let duration = windowLength(window.window_minutes)
            let percent = window.remaining_percent.map { "\($0)%" } ?? "--%"
            let reset: String
            if let timestamp = window.resets_at {
                if timestamp <= now.timeIntervalSince1970 {
                    reset = "待刷新"
                } else {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.timeZone = timeZone
                    formatter.dateFormat = "MM/dd HH:mm"
                    reset = formatter.string(from: Date(timeIntervalSince1970: timestamp))
                }
            } else {
                reset = "未知"
            }
            let prefix = window.bucket == "codex" ? "" : "\(bucket) "
            return QuotaDisplay(percentText: percent,
                                resetText: reset,
                                detailText: "\(prefix)\(duration) · ↻\(reset)",
                                titleText: "\(bucket) \(duration) \(percent) ↻\(reset)",
                                remainingPercent: window.remaining_percent)
        }
    }

    static func title(_ snapshot: QuotaSnapshot, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        entries(snapshot, now: now, timeZone: timeZone).map(\.titleText).joined(separator: " | ")
    }

    private static func windowLength(_ minutes: Int?) -> String {
        guard let minutes = minutes, minutes > 0 else { return "额度" }
        if minutes % 1440 == 0 { return "\(minutes / 1440)天" }
        if minutes % 60 == 0 { return "\(minutes / 60)小时" }
        return "\(minutes)分钟"
    }
}
