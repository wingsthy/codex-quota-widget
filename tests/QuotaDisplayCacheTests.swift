import Foundation

@main
struct QuotaDisplayCacheTests {
    static func main() {
        var cache = QuotaDisplayCache()
        let utc = TimeZone(secondsFromGMT: 0)!
        let china = TimeZone(secondsFromGMT: 8 * 3600)!
        func snapshot(_ percent: Int?, fetched: Double = 1, reset: Double? = 100,
                      label: String? = nil) -> QuotaSnapshot {
            QuotaSnapshot(status: "ok", fetched_at: fetched, windows: [QuotaWindow(
                bucket: "codex", label: label, window_minutes: 300,
                remaining_percent: percent, resets_at: reset)])
        }
        func get(_ s: QuotaSnapshot, now: Double, zone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> QuotaDisplayCache.Result {
            cache.entries(s, now: Date(timeIntervalSince1970: now), timeZone: zone)
        }
        precondition(!get(snapshot(7), now: 2).reused)
        precondition(get(snapshot(7, fetched: 5), now: 6).reused,
                     "A newer fetch with unchanged display data can reuse formatting")
        let low = get(snapshot(6), now: 6)
        precondition(!low.reused && low.entries[0].remainingPercent == 6)
        let zero = get(snapshot(0), now: 6)
        precondition(!zero.reused && zero.entries[0].percentText == "0%")
        let missing = get(snapshot(nil), now: 6)
        precondition(!missing.reused && missing.entries[0].percentText == "--%")
        let atReset = get(snapshot(nil), now: 100)
        precondition(!atReset.reused && atReset.entries[0].resetText == "待刷新")
        precondition(get(snapshot(nil), now: 101).reused)
        let clockBack = get(snapshot(nil), now: 99)
        precondition(!clockBack.reused && clockBack.entries[0].resetText != "待刷新")
        precondition(!get(snapshot(nil), now: 99, zone: china).reused)
        let newReset = get(snapshot(nil, reset: 200), now: 99, zone: china)
        precondition(!newReset.reused && newReset.entries == QuotaFormatter.entries(
            snapshot(nil, reset: 200), now: Date(timeIntervalSince1970: 99), timeZone: china))
        precondition(!get(snapshot(nil, reset: nil), now: 99, zone: china).reused)
        let multi = QuotaSnapshot(status: "ok", fetched_at: 1, windows: snapshot(7).windows + snapshot(8).windows)
        precondition(get(multi, now: 3, zone: utc).entries.count == 2)
        let empty = QuotaSnapshot(status: "ok", fetched_at: 1, windows: [])
        precondition(get(empty, now: 3).entries.isEmpty)
        print("Quota display cache tests passed")
    }
}
