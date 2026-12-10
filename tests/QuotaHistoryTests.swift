import Foundation

@main
struct QuotaHistoryTests {
    static func main() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start: TimeInterval = 20_960 * 86_400
        let reset = start + 7 * 86_400
        let first = QuotaUsageWindowID(account: String(repeating: "a", count: 64), bucket: "codex", minutes: 10_080)
        let second = QuotaUsageWindowID(account: String(repeating: "b", count: 64), bucket: "codex", minutes: 10_080)
        func reading(_ offset: TimeInterval, percent: Int, window: QuotaUsageWindowID = first,
                     resetsAt: TimeInterval = reset) -> QuotaUsageSample {
            QuotaUsageSample(window: window, observedAt: start + offset, resetAt: resetsAt, percent: percent)
        }

        var ledger = QuotaHistoryLedger()
        precondition(ledger.add(reading(0, percent: 56)))
        let timestampConflict = reading(0, percent: 40)
        precondition(!ledger.add(timestampConflict))
        precondition(ledger.trend(for: timestampConflict, calendar: calendar) == nil,
                     "A conflicting reading sharing the timestamp must not borrow the earlier curve")
        precondition(ledger.trend(for: reading(0, percent: 56), calendar: calendar)?.usedThisCycle == 44)
        precondition(!ledger.add(reading(30, percent: 56)))
        precondition(ledger.cycles[0].spans.count == 1 && ledger.cycles[0].spans[0].last == start + 30)
        precondition(ledger.add(reading(60, percent: 55)))
        precondition(ledger.add(reading(120, percent: 54), forceGap: true))
        precondition(ledger.add(reading(600, percent: 53)))
        let atGap = ledger.trend(for: reading(600, percent: 53), calendar: calendar)
        precondition(atGap?.points.map(\.segment) == [0, 0, 0, 1, 2])
        precondition(atGap?.observedToday == 1 && atGap?.usedThisCycle == 47)

        precondition(ledger.add(reading(700, percent: 31, window: second)))
        let other = ledger.trend(for: reading(700, percent: 31, window: second), calendar: calendar)
        precondition(other?.points.count == 1 && other?.observedToday == nil && other?.usedThisCycle == 69)
        precondition(ledger.trend(for: reading(700, percent: 31), calendar: calendar) == nil)

        let rollover = reading(7 * 86_400 + 30, percent: 100, resetsAt: reset + 7 * 86_400)
        precondition(ledger.add(rollover))
        let newTrend = ledger.trend(for: rollover, calendar: calendar)
        precondition(newTrend?.points.count == 1 && newTrend?.usedThisCycle == 0 && newTrend?.prediction == nil)
        let revived = try JSONDecoder().decode(QuotaHistoryLedger.self, from: JSONEncoder().encode(ledger))
        precondition(revived == ledger)
        precondition(ledger.prune(at: start + 31 * 86_400))
        precondition(ledger.cycles.count == 1 && ledger.cycles.first?.reset == rollover.resetAt)

        var adjusted = QuotaHistoryLedger()
        precondition(adjusted.add(reading(0, percent: 64)))
        let later = reading(30, percent: 64, resetsAt: reset + 10)
        precondition(adjusted.add(later), "Persist the changed reset even when the percentage is unchanged")
        precondition(adjusted.cycles.count == 1 && adjusted.trend(for: later, calendar: calendar)?.points.count == 2)
        let earlier = reading(60, percent: 62, resetsAt: reset - 10)
        precondition(adjusted.add(earlier))
        precondition(adjusted.cycles.count == 1 && adjusted.trend(for: earlier, calendar: calendar)?.observedToday == 2)
        precondition(!adjusted.add(reading(40, percent: 64, resetsAt: reset + 10)),
                     "A delayed correction must not move the current history backwards")
        let afterGap = reading(90, percent: 60, resetsAt: reset)
        precondition(adjusted.add(afterGap, forceGap: true))
        precondition(adjusted.trend(for: afterGap, calendar: calendar)?.points.last?.segment == 1)
        precondition(adjusted.add(rollover) && adjusted.cycles.count == 2)

        func predictionFixture(hoursObserved: Int, actualDips: Bool = true, rebounds: Bool = false) -> QuotaHistoryLedger {
            var history = QuotaHistoryLedger()
            for day in 0..<3 {
                for hour in 0..<hoursObserved {
                    let base = Double(day * 86_400 + hour * 3_600)
                    let percent = actualDips ? (56 - day * 10 - (hour > hoursObserved / 2 ? 10 : 0)) : 26
                    _ = history.add(reading(base, percent: percent))
                    if rebounds && day == 2 && hour == 3 { _ = history.add(reading(base + 60, percent: percent + 2)) }
                }
                let endOfDay = Double((day + 1) * 86_400 - 60)
                _ = history.add(reading(endOfDay, percent: actualDips ? 46 - day * 10 : 26))
            }
            _ = history.add(reading(3 * 86_400, percent: 26))
            _ = history.add(reading(3.5 * 86_400, percent: 26))
            return history
        }

        let at = reading(3.5 * 86_400, percent: 26)
        let predicted = predictionFixture(hoursObserved: 12).trend(for: at, calendar: calendar)?.prediction
        precondition(predicted?.remainingSeconds == 2.6 * 86_400)
        precondition(abs((predicted?.earlyBy ?? 0) - 21.6 * 3_600) < 0.001)
        precondition(predictionFixture(hoursObserved: 9).trend(for: at, calendar: calendar)?.prediction == nil)
        precondition(predictionFixture(hoursObserved: 12, actualDips: false).trend(for: at, calendar: calendar)?.prediction == nil)
        precondition(predictionFixture(hoursObserved: 12, rebounds: true).trend(for: at, calendar: calendar)?.prediction == nil)
        var interrupted = QuotaHistoryLedger()
        for day in [0, 2, 3] {
            let base = Double(day * 86_400)
            let percent = 80 - day * 10
            for hour in 0..<12 {
                _ = interrupted.add(reading(base + Double(hour * 3_600), percent: percent))
            }
            _ = interrupted.add(reading(base + 86_340, percent: percent - 10))
            _ = interrupted.add(reading(base + 86_400, percent: percent - 10))
        }
        let resumed = reading(4.5 * 86_400, percent: 40)
        _ = interrupted.add(resumed)
        let slowPace = interrupted.trend(for: resumed, calendar: calendar)?.prediction
        precondition(slowPace?.remainingSeconds == 4 * 86_400 && slowPace?.earlyBy == 0,
                     "An estimate beyond the reset must not be marked as early exhaustion")
        try testStorageFailureBreaksObservation()
        try testDisablingHistoryDiscardsQueuedObservations()
        print("Quota history gaps, retention, isolation and prediction tests passed")
    }

    private static func testDisablingHistoryDiscardsQueuedObservations() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let files = QuotaUsageFiles(directory: root.appendingPathComponent("Usage"))
        let queue = DispatchQueue(label: "quota-history-disable-fixture")
        let store = QuotaHistoryStore(files: files, queue: queue)
        let account = String(repeating: "a", count: 64)
        let start: TimeInterval = 1_800_000_000
        let file = files.directory.appendingPathComponent("history.json")
        func submit(_ id: Int, percent: Int) {
            let now = start + Double(id) * 30
            let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080,
                                   remaining_percent: percent, resets_at: start + 86_400)
            store.accept(snapshot: QuotaSnapshot(status: "ok", fetched_at: now, windows: [week], usage_request_id: id),
                         account: account, now: now)
        }
        store.configure(enabled: true)
        submit(1, percent: 80)
        queue.sync {}
        let baseline = try Data(contentsOf: file)
        do {
            try files.write(Data("cancelled replacement".utf8), to: file) { _ in throw CancellationError() }
            require(false, "A revoked staged write did not report cancellation")
        } catch is CancellationError {}
        let afterCancellation = try Data(contentsOf: file)
        let staged = try fm.contentsOfDirectory(atPath: files.directory.path)
        require(afterCancellation == baseline && !staged.contains(where: { $0.hasPrefix(".usage-") }),
                "Cancelling a staged write altered history or left a temporary file")
        queue.suspend()
        submit(2, percent: 70)
        store.configure(enabled: false)
        queue.resume()
        queue.sync {}
        let stopped = try Data(contentsOf: file)
        require(stopped == baseline, "Disabling history still let a queued observation write to disk")

        store.configure(enabled: true)
        submit(3, percent: 60)
        queue.sync {}
        let resumed = try JSONDecoder().decode(QuotaHistoryLedger.self, from: Data(contentsOf: file))
        require(resumed.cycles.first?.spans.map(\.percent) == [80, 60], "Restarted history includes a cancelled observation")
        require(resumed.cycles.first?.spans.map(\.continues) == [false, false], "Restarted history bridged the off period")

        queue.suspend()
        submit(4, percent: 55)
        store.clear()
        queue.resume()
        queue.sync {}
        require(!fm.fileExists(atPath: file.path), "A queued observation repopulated cleared history")
        submit(5, percent: 52)
        queue.sync {}
        let cleared = try JSONDecoder().decode(QuotaHistoryLedger.self, from: Data(contentsOf: file))
        require(cleared.cycles.first?.spans.map(\.percent) == [52], "History resumed with data from before clearing")
        print("Quota history cancels queued writes on disable and resumes after clearing")
    }

    private static func testStorageFailureBreaksObservation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let files = QuotaUsageFiles(directory: root.appendingPathComponent("Usage"))
        let store = QuotaHistoryStore(files: files)
        let account = String(repeating: "a", count: 64)
        let start = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 43_200
        var results: [Int: QuotaTrend] = [:]
        var finished = Set<Int>()
        store.onTrends = { id, values in
            results[id] = values.values.first
            finished.insert(id)
        }
        store.configure(enabled: true)

        func record(_ id: Int, _ percent: Int) {
            let now = start + TimeInterval(id * 30)
            let weekly = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080,
                                     remaining_percent: percent, resets_at: start + 86_400)
            store.accept(snapshot: QuotaSnapshot(status: "ok", fetched_at: now, windows: [weekly], usage_request_id: id),
                         account: account, now: now)
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while !finished.contains(id), ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            require(finished.contains(id), "History observation \(id) did not finish")
        }

        record(1, 70)
        require(results[1]?.points.map(\.segment) == [0], "The first observation was not recorded")
        let file = files.directory.appendingPathComponent("history.json")
        let backup = root.appendingPathComponent("first-history.json")
        try fm.moveItem(at: file, to: backup)
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
        record(2, 66)
        require(store.status == .unavailable && results[2] == nil, "The fixture did not cause a history write failure")
        try fm.removeItem(at: file)
        try fm.moveItem(at: backup, to: file)

        record(3, 60)
        require(results[3]?.points.map(\.segment) == [0, 1], "Recovery bridged a failed history observation")
        require(results[3]?.observedToday == nil, "Recovery attributed the unobserved drop to today")
        record(4, 56)
        require(results[4]?.observedToday == 4, "Continuous observation after recovery did not resume")
        let saved = try JSONDecoder().decode(QuotaHistoryLedger.self, from: Data(contentsOf: file))
        require(saved.isValid && saved.cycles.first?.spans.map(\.continues) == [false, false, true],
                "The recorded gap did not survive writing the ledger")
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs(message + "\n", stderr)
            exit(1)
        }
    }
}
