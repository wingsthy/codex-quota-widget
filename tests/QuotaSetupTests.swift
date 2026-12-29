import Foundation

@main
struct QuotaSetupTests {
    static func status(trusted: Bool = true, active: Bool = true, aligned: Bool = true, visible: Bool = true,
                       blocked: Bool = false, hasQuota: Bool = true, unavailable: Bool = false) -> QuotaSetupStatus {
        let placement = QuotaLaunchStatus.Placement(showsComposer: true, paused: false, trusted: trusted,
                                                    codexActive: active, confirmedVisible: aligned && visible,
                                                    obstructed: blocked)
        return QuotaSetupStatus(placement: placement, hasQuota: hasQuota, quotaUnavailable: unavailable)
    }

    private static func testCreditDetailsReuse() {
        let model = QuotaSetupPresentation()
        let now = Date()
        let nearExpiry = Int(now.timeIntervalSince1970) + 60
        let later = nearExpiry + 3600
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970, windows: [], reset_credits_available: 2)
        model.update(QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false, snapshot: snapshot))
        func rows(_ times: [Int?]) -> [QuotaResetCredit] { times.map { QuotaResetCredit(expiresAt: $0) } }
        let exact = QuotaResetCredit(expiresAt: nearExpiry)
        precondition(exact.remainingLabel(at: Date(timeIntervalSince1970: TimeInterval(nearExpiry)), language: .english) == "Expired")
        precondition(exact.remainingLabel(at: Date(timeIntervalSince1970: TimeInterval(nearExpiry - 172800)), language: .english) == "Expires in 2 days")
        precondition(QuotaResetCredit(expiresAt: nil).remainingLabel(at: now, language: .english) == "No expiry")
        // Color boundaries follow the local date in the label, even at midnight.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let midnight = calendar.startOfDay(for: now)
        for days in [2, 3, 7, 8] {
            let expiry = calendar.date(byAdding: .day, value: days, to: midnight)!
            let voucher = QuotaResetCredit(expiresAt: Int(expiry.timeIntervalSince1970))
            let late = midnight.addingTimeInterval(86399)
            precondition(voucher.remainingDays(at: late, calendar: calendar) == days)
            precondition(voucher.remainingLabel(at: late, language: .english, calendar: calendar) == "Expires in \(days) days")
            precondition(voucher.remainingDays(at: late.addingTimeInterval(1), calendar: calendar) == days - 1)
            precondition(voucher.remainingDays(at: expiry, calendar: calendar) == nil)
        }
        precondition(QuotaResetCredit(expiresAt: nil).remainingDays(at: now) == nil)
        let credit = QuotaResetCredit(expiresAt: 1100, grantedAt: 100)
        for (timestamp, percent) in [(0, 100), (100, 100), (600, 50), (1000, 10), (1099, 1), (1100, 0), (1200, 0)] {
            precondition(credit.remainingValidityPercent(at: Date(timeIntervalSince1970: Double(timestamp))) == percent)
        }
        for undated in [exact, QuotaResetCredit(expiresAt: nil, grantedAt: 10),
                        QuotaResetCredit(expiresAt: 10, grantedAt: 10), QuotaResetCredit(expiresAt: 10, grantedAt: 20)] {
            precondition(undated.remainingValidityPercent(at: now) == nil)
        }
        var reads: [UUID] = []
        func load(_ id: UUID) { reads.append(id) }
        model.prepareCreditDetails(now: now, load: load)
        model.toggleCreditDetails(load: load)
        precondition(reads.count == 1 && model.creditDetailsExpanded)
        model.finishCreditDetails(reads[0], result: .loaded(rows([nearExpiry, later])), now: now)
        model.collapseCreditDetails()
        model.toggleCreditDetails(load: load)
        precondition(reads.count == 1 && model.creditDetails == .loaded(rows([nearExpiry, later])))
        model.observeCreditCount(nil, now: Date(timeIntervalSince1970: TimeInterval(nearExpiry)))
        precondition(model.creditDetails == .loaded(rows([later])) && model.creditCount == 1)
        model.prepareCreditDetails(now: now.addingTimeInterval(600), load: load)
        precondition(reads.count == 2)
        model.clearCreditDetails()
        model.finishCreditDetails(reads[1], result: .loaded(rows([later])), now: now)
        precondition(!model.creditDetailsExpanded && model.creditDetails == .idle)
        model.prepareCreditDetails(now: now, load: load)
        model.finishCreditDetails(reads[2], result: .loaded(rows([later, nil])), now: now)
        model.prepareCreditDetails(now: now.addingTimeInterval(599), load: load)
        precondition(reads.count == 3)
        model.prepareCreditDetails(now: now.addingTimeInterval(600), load: load)
        precondition(reads.count == 4)
        model.finishCreditDetails(reads[3], result: .failed)
        model.prepareCreditDetails(load: load)
        precondition(reads.count == 5)
        model.finishCreditDetails(reads[4], result: .loaded(rows([later, nil])))
        model.observeCreditCount(1)
        precondition(model.creditDetails == .idle)

        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 63, resets_at: nil)
        let summary = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970, windows: [week])
        func overview(cached: Bool) -> QuotaSetupOverview {
            QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false, snapshot: summary, cached: cached)
        }
        model.clearCreditDetails()
        model.update(overview(cached: false))
        model.prepareCreditDetails(load: load)
        precondition(reads.count == 5)
        model.openPopover = .menuBar
        model.prepareCreditDetails(load: load)
        model.prepareCreditDetails(load: load)
        precondition(reads.count == 6)
        model.finishCreditDetails(reads[5], result: .loaded(rows([nearExpiry, later])), now: now)
        model.update(overview(cached: true))
        precondition(model.creditCount == 2 && !model.canReadCredits)
        model.update(overview(cached: false))
        model.prepareCreditDetails(load: load)
        precondition(reads.count == 6)
        model.observeCreditCount(0)
        precondition(model.creditDetails == .idle && model.creditCount == nil)
    }

    private static func testCreditPrefetch() {
        let model = QuotaSetupPresentation()
        let start = Date(timeIntervalSince1970: 1800000000)
        func at(_ seconds: Int) -> Date { start.addingTimeInterval(Double(seconds)) }
        func credit(_ expiry: Int) -> QuotaResetCredit {
            QuotaResetCredit(expiresAt: Int(at(expiry).timeIntervalSince1970), grantedAt: 1799999900)
        }
        var reads: [UUID] = []
        func load(_ id: UUID) { reads.append(id) }
        func warm(_ time: Int, count: Int? = 1) {
            model.prefetchCreditDetails(count: count, now: at(time), load: load)
        }
        warm(0, count: nil)
        warm(0, count: 0)
        precondition(reads.isEmpty)
        // The overlay does not build an overview until a panel is opened.
        warm(0)
        warm(1)
        precondition(reads.count == 1)
        let window = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080,
                                 remaining_percent: 0, resets_at: at(3000).timeIntervalSince1970)
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: start.timeIntervalSince1970,
                                     windows: [window], reset_credits_available: 1)
        model.update(QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                       snapshot: snapshot, now: start), now: start)
        model.prepareCreditDetails(now: at(2), load: load)
        precondition(reads.count == 1)
        let row = credit(2000)
        model.finishCreditDetails(reads[0], result: .loaded([row]), now: at(5))
        for tick in stride(from: 30, through: 540, by: 30) {
            warm(tick)
            model.prepareCreditDetails(now: at(tick), load: load)
        }
        precondition(reads.count == 1 && model.hasCreditDates)
        warm(570)
        model.prepareCreditDetails(now: at(571), load: load)
        precondition(reads.count == 2 && model.creditDetails == .loaded([row]))
        model.finishCreditDetails(reads[1], result: .failed, now: at(577))
        precondition(model.hasCreditDates)
        model.observeCreditCount(nil, now: at(605))
        precondition(!model.hasCreditDates)
        warm(610)
        precondition(reads.count == 2, "A failed renewal must not turn into a polling loop")
        model.prepareCreditDetails(now: at(611), load: load)
        precondition(reads.count == 3, "On-demand reads must still work")
        model.clearCreditDetails()
        model.finishCreditDetails(reads[2], result: .loaded([row]), now: at(612))
        warm(613)
        precondition(reads.count == 4 && !model.hasCreditDates)
        model.clearCreditDetails()
        warm(614)
        model.finishCreditDetails(reads[3], result: .loaded([row]), now: at(615))
        precondition(reads.count == 5 && model.creditDetails == .loading(reads[4]))
        model.finishCreditDetails(reads[4], result: .loaded([credit(616)]), now: at(616))
        precondition(!model.hasCreditDates && model.creditCount == 0)
        warm(617)
        precondition(reads.count == 5)

        // Expiry or logout during a renewal must not keep any old row alive.
        model.clearCreditDetails()
        warm(620)
        model.finishCreditDetails(reads[5], result: .loaded([credit(1170)]), now: at(621))
        warm(1165)
        precondition(reads.count == 7 && model.hasCreditDates)
        model.observeCreditCount(nil, now: at(1170))
        precondition(!model.hasCreditDates && model.creditCount == 0)
        model.clearCreditDetails()
        model.finishCreditDetails(reads[6], result: .loaded([row]), now: at(1171))
        precondition(model.creditDetails == .idle)
    }

    private static func testCreditRenewalCounts() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ seconds: Int) -> Date { start.addingTimeInterval(Double(seconds)) }
        let first = QuotaResetCredit(expiresAt: 1_800_007_000)
        let second = QuotaResetCredit(expiresAt: 1_800_008_000)
        let window = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080,
                                 remaining_percent: 42, resets_at: at(9000).timeIntervalSince1970)
        for (old, count, rows) in [(1, 2, [first, second]), (2, 1, [second]), (1, 0, [first]),
                                   (1, 1, [first, second]), (1, 2, [second])] {
            let model = QuotaSetupPresentation()
            var calls = [UUID]()
            func load(_ id: UUID) { calls.append(id) }
            func observe(_ n: Int, _ s: Int) {
                let snapshot = QuotaSnapshot(status: "ok", fetched_at: at(s).timeIntervalSince1970,
                                             windows: [window], reset_credits_available: n)
                model.observeCreditSnapshot(snapshot, now: at(s))
                model.update(QuotaSetupOverview(trusted: true, codexActive: true, aligned: true,
                    obstructed: false, snapshot: snapshot, now: at(s)), now: at(s))
            }
            observe(old, 0)
            model.prefetchCreditDetails(count: old, now: at(0), load: load)
            model.finishCreditDetails(calls[0], result: .loaded(old == 1 ? [first] : [first, second]), now: at(5))
            model.prefetchCreditDetails(count: old, now: at(570), load: load)
            precondition(calls.count == 2 && model.hasCreditDates)
            // The same RPC publishes the summary just ahead of the dated rows.
            observe(count, 575)
            model.prepareCreditDetails(now: at(575), load: load)
            model.finishCreditDetails(calls[1], result: .loaded(rows), now: at(575))
            model.prepareCreditDetails(now: at(576), load: load)
            precondition(calls.count == 2 && model.creditCount == count)
            if count == 0 {
                precondition(model.creditDetails == .idle && !model.hasCreditDates)
            } else if rows.count > count {
                precondition(!model.hasCreditDates)
                model.prepareCreditDetails(now: at(634), load: load)
                precondition(calls.count == 2)
                model.prepareCreditDetails(now: at(635), load: load)
                precondition(calls.count == 3)
                model.finishCreditDetails(calls[2], result: .loaded([second]), now: at(636))
                precondition(model.creditDetails == .loaded([second]) && model.creditCount == 1)
            } else {
                precondition(model.creditDetails == .loaded(rows))
            }
        }
    }

    private static func testPrefetchAccountChange() {
        let model = QuotaSetupPresentation()
        let now = Date()
        func observe(_ key: String, count: Int = 1) {
            let snapshot = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970,
                windows: [], reset_credits_available: count, usage_request_id: 1,
                usage_account_key: String(repeating: key, count: 64))
            model.observeCreditSnapshot(snapshot, now: now)
        }
        var reads = [UUID]()
        func warm() { model.prefetchCreditDetails(count: 1, now: now) { reads.append($0) } }
        let row = QuotaResetCredit(expiresAt: Int(now.timeIntervalSince1970) + 3600)
        observe("a")
        warm()
        model.finishCreditDetails(reads[0], result: .loaded([row]), now: now)
        observe("b") // Same count, different verified workspace.
        precondition(!model.hasCreditDates)
        warm()
        observe("c")
        warm()
        model.finishCreditDetails(reads[1], result: .loaded([row]), now: now)
        precondition(model.creditDetails == .loading(reads[2]))
        observe("c", count: 0)
        model.finishCreditDetails(reads[2], result: .loaded([row]), now: now)
        precondition(model.creditDetails == .idle)
        observe("c")
        warm()
        precondition(reads.count == 3, "Count flapping must not reset the automatic request budget")
    }

    private static func testCreditTimeoutRecovery() {
        let model = QuotaSetupPresentation()
        model.openPopover = .menuBar
        let now = Date()
        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080,
                               remaining_percent: 63, resets_at: now.timeIntervalSince1970 + 3600)
        func update(cached: Bool, count: Int?) {
            let data = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970, windows: [week],
                                     reset_credits_available: cached ? nil : count)
            model.update(QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                snapshot: data, cached: cached, lastResetCount: cached ? count : nil,
                retryAt: cached ? now.addingTimeInterval(235) : nil, language: .english))
        }
        var reads: [UUID] = []
        func load(_ id: UUID) { reads.append(id) }
        update(cached: false, count: 2)
        model.prepareCreditDetails(load: load)
        model.finishCreditDetails(reads[0], result: .failed)
        update(cached: true, count: 2)
        precondition(model.overview.resetsAvailable == nil && model.lastKnownResets == 2)
        model.prepareCreditDetails(load: load)
        precondition(reads.count == 1 && !model.hasCreditDates)
        update(cached: false, count: 2)
        precondition(model.creditDetails == .idle && model.lastKnownResets == nil)
        model.prepareCreditDetails(load: load)
        model.prepareCreditDetails(load: load)
        precondition(reads.count == 2)
        let expiry = Int(now.timeIntervalSince1970) + 60
        model.finishCreditDetails(reads[1], result: .loaded([QuotaResetCredit(expiresAt: expiry)]), now: now)
        update(cached: true, count: 2)
        precondition(model.hasCreditDates && model.lastKnownResets == 2)
        model.observeCreditCount(nil, now: now.addingTimeInterval(61))
        precondition(!model.hasCreditDates)
        model.clearCreditDetails()
        update(cached: true, count: nil)
        precondition(model.lastKnownResets == nil && model.overview.creditRetryLabel.hasPrefix("Retry around "))
        update(cached: false, count: 0)
        precondition(model.creditCount == 0 && model.lastKnownResets == nil)
    }

    private static func testCreditRetriesAndIndependentExpiry() {
        let model = QuotaSetupPresentation()
        let now = Date()
        let expiry = Int(now.timeIntervalSince1970) + 90
        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080,
                               remaining_percent: 50, resets_at: now.timeIntervalSince1970 + 3600)
        func show(_ count: Int?, cached: Bool = false, at seconds: Double = 0) {
            let date = now.addingTimeInterval(seconds)
            let data = QuotaSnapshot(status: "ok", fetched_at: date.timeIntervalSince1970,
                                     windows: [week], reset_credits_available: cached ? nil : count)
            model.update(QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                snapshot: data, cached: cached, lastResetCount: cached ? count : nil), now: date)
        }
        var ids: [UUID] = []
        func load(_ id: UUID) { ids.append(id) }
        model.openPopover = .menuBar
        show(2)
        precondition(model.showsCreditDates(in: .composer))
        model.prepareCreditDetails(now: now, load: load)
        model.finishCreditDetails(ids[0], result: .failed, now: now)
        show(2, at: 5)
        precondition(model.creditDetails == .failed)
        show(2, at: 30)
        precondition(model.creditDetails == .idle)
        model.prepareCreditDetails(now: now.addingTimeInterval(30), load: load)
        model.finishCreditDetails(ids[1], result: .loaded(nil), now: now.addingTimeInterval(30))
        show(2, at: 89)
        precondition(model.creditDetails == .loaded(nil))
        show(2, at: 90)
        precondition(model.creditDetails == .idle)
        model.prepareCreditDetails(now: now.addingTimeInterval(90), load: load)
        let later = QuotaResetCredit(expiresAt: expiry + 3600)
        model.finishCreditDetails(ids[2], result: .loaded([QuotaResetCredit(expiresAt: expiry + 10), later]),
                                  now: now.addingTimeInterval(90))
        show(nil, at: 91)
        model.openPopover = nil
        model.statusWindowOpen = true
        model.toggleCreditDetails(load: load)
        precondition(model.creditDetailsExpanded && model.creditCount == 2 && ids.count == 3)
        show(2, cached: true, at: 101)
        precondition(model.lastKnownResets == 1 && model.creditDetails == .loaded([later]))
        precondition(model.showsCreditDates(in: .composer))
        show(1, at: 120)
        precondition(model.creditCount == 1 && model.creditDetails == .loaded([later]))
        show(0, at: 150)
        precondition(model.creditCount == 0 && !model.hasCreditDates && !model.creditDetailsExpanded)
        precondition(!model.showsCreditDates(in: .composer))

        // An empty server reply is short-lived. A last row expiring locally
        // must not revive the old snapshot's count after that same interval.
        show(1, at: 160)
        let previous = model.overview
        model.prepareCreditDetails(now: now.addingTimeInterval(160), load: load)
        model.finishCreditDetails(ids[3], result: .loaded([]), now: now.addingTimeInterval(160))
        model.update(previous, now: now.addingTimeInterval(219))
        precondition(model.creditCount == 1 && model.creditDetails == .loaded([]))
        model.update(previous, now: now.addingTimeInterval(220))
        precondition(model.creditDetails == .idle)
        model.prepareCreditDetails(now: now.addingTimeInterval(220), load: load)
        model.finishCreditDetails(ids[4], result: .loaded([QuotaResetCredit(expiresAt: expiry + 140)]),
                                  now: now.addingTimeInterval(220))
        model.update(previous, now: now.addingTimeInterval(231))
        precondition(model.creditCount == 0)
        model.update(previous, now: now.addingTimeInterval(292))
        precondition(model.creditCount == 0 && !model.canReadCredits)
        show(1, at: 300)
        precondition(model.creditCount == 1 && model.canReadCredits)
    }

    private static func testCycleComparison() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func overview(_ percent: Int?, minutes: Int? = 10_080, left: TimeInterval? = 160 * 3600,
                      cached: Bool = false, recording: Bool = false, apiKey: Bool = false) -> QuotaSetupOverview {
            let item = QuotaWindow(bucket: "codex", label: nil, window_minutes: minutes,
                                   remaining_percent: percent, resets_at: left.map { now.timeIntervalSince1970 + $0 })
            let snapshot = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970, windows: [item])
            return QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                      snapshot: snapshot, cached: cached, apiKeyBilling: apiKey, now: now,
                                      historyEnabled: recording)
        }
        let week = overview(69)
        let stats = week.windows[0].cycle
        precondition(stats?.used == 31 && stats?.elapsed == 4 && stats?.difference == 27)
        precondition(stats?.paceLabel(in: .english) == "27 pts above pace")
        precondition(stats?.paceLabel(in: .chinese) == "用量超前 27 个百分点")
        let five = overview(80, minutes: 300, left: 2.5 * 3600).windows[0].cycle
        precondition(five?.elapsed == 50 && five?.difference == -30)
        precondition(five?.paceLabel(in: .english) == "30 pts below pace")
        precondition(five?.paceLabel(in: .chinese) == "用量低于进度 30 个百分点")
        precondition(overview(96).windows[0].cycle?.paceLabel(in: .english) == "On pace")
        precondition(overview(95).windows[0].cycle?.paceLabel(in: .english) == "1 pt above pace")
        precondition(overview(0).windows[0].cycle?.used == 100)
        precondition(overview(100).windows[0].cycle?.used == 0)
        precondition(overview(42, left: nil).windows[0].cycle == nil)
        precondition(overview(42, minutes: nil).windows[0].cycle == nil)
        precondition(overview(42, minutes: 0).windows[0].cycle == nil)
        precondition(overview(42, minutes: 300, left: 7 * 3600).windows[0].cycle == nil)
        precondition(overview(nil).windows[0].cycle == nil)
        for seconds in [0.0, -1.0] {
            let expired = overview(18, left: seconds)
            precondition(expired.windows[0].cycle == nil && !expired.offersHistorySettings)
        }
        precondition(week.offersHistorySettings)
        precondition(!overview(69, recording: true).offersHistorySettings)
        precondition(!overview(69, cached: true).offersHistorySettings)
        precondition(!overview(nil).offersHistorySettings)
        let api = overview(69, apiKey: true)
        precondition(api.windows.isEmpty && api.resetsAvailable == nil && !api.offersHistorySettings)
        print("Status cycle, pace, missing dates, reset, API key and local history privacy passed")
    }

    private static func testStatusPeriodsAndFreshness() {
        let time = 1_900_000_000.0
        let now = Date(timeIntervalSince1970: time)
        let model = QuotaSetupPresentation()
        func view(_ policy: QuotaDisplayPolicy = .fiveHour, drift: Double = 0, account: String = "a",
                  sync: Bool = false, credits: Int? = 2, cached: Bool = false) -> QuotaSetupOverview {
            let items = [
                QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 42, resets_at: time + 280_800 + drift),
                QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 80, resets_at: time + 7_200),
                QuotaWindow(bucket: "secondary", label: "Extra", window_minutes: 300, remaining_percent: 1, resets_at: time + 9_000)
            ]
            let snapshot = QuotaSnapshot(status: "ok", fetched_at: time, windows: items, plan_type: "plus",
                reset_credits_available: credits, usage_request_id: 2, usage_account_key: String(repeating: account, count: 64))
            return QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                snapshot: snapshot, cached: cached, now: now, historyEnabled: true, checkingAccount: sync, policy: policy)
        }
        for (preference, expected) in [(QuotaDisplayPolicy.automatic, 42), (.weekly, 42), (.dual, 80),
                                       (.fiveHour, 80), (.lowest, 42)] {
            model.update(view(preference), now: now)
            precondition(model.statusWindow?.quotaPercent == expected, "Respect the saved period within the primary bucket")
        }
        model.update(view(), now: now)
        model.inspectPeriod(0)
        model.statusPage = .analysis
        model.update(view(drift: 1), now: now)
        guard model.statusWindow?.quotaPercent == 42, model.statusPage == .analysis else {
            fputs("A minor reset-time correction must not dismiss an open analysis or switch the selected period.\n", stderr)
            exit(1)
        }
        model.update(view(drift: 604_800), now: now)
        precondition(model.statusWindow?.quotaPercent == 80 && model.statusPage == .home)
        model.inspectPeriod(0)
        model.update(view(drift: 604_800, account: "b"), now: now)
        precondition(model.statusWindow?.quotaPercent == 80 && model.statusPage == .home)
        model.inspectPeriod(0)
        model.statusPage = .analysis
        model.update(view(sync: true), now: now)
        precondition(model.statusPage == .home && model.statusWindow == nil)
        precondition(model.overview.updatedAt == nil && model.overview.planTitle == nil && model.overview.resetsAvailable == nil)
        model.update(view(), now: now)
        model.inspectPeriod(2)
        model.resetStatusNavigation()
        precondition(model.statusWindow?.quotaPercent == 80 && model.statusPage == .home)
        model.inspectPeriod(1_000)
        precondition(model.statusWindow?.quotaPercent == 80)

        let earlier = QuotaResetCredit(expiresAt: Int(time) + 172_800)
        let later = QuotaResetCredit(expiresAt: Int(time) + 864_000)
        model.prepareCreditDetails(now: now) {
            model.finishCreditDetails($0, result: .loaded([later, earlier]), now: now)
        }
        precondition(model.statusCreditSummary(at: now).contains("最早 2 天后到期"))
        model.update(view(cached: true), now: now)
        precondition(!model.statusCreditSummary(at: now).contains("到期"))
        model.update(view(credits: 0), now: now)
        precondition(model.statusCreditSummary(at: now) == "0 张")
        model.update(view(credits: nil), now: now)
        precondition(!model.statusCreditSummary(at: now).contains("0 张"))
        model.statusWindowOpen = true
        model.prepareCreditDetails(now: now) {
            model.finishCreditDetails($0, result: .failed, now: now)
        }
        precondition(model.statusCreditSummary(at: now) == "暂不可用")
        model.prepareCreditDetails(now: now) {
            model.finishCreditDetails($0, result: .loaded(nil), now: now)
        }
        precondition(model.statusCreditSummary(at: now) == "未提供")
        print("Status policy, reset correction, account isolation, cache and reset summary passed")
    }

    static func main() throws {
        precondition(QuotaDisplayMode.allCases == [.composer, .menuBar, .both])
        let retry = QuotaRefreshFeedback.retryAt(Date())
        precondition(retry.title(in: .english).hasPrefix("Retry around "))
        precondition(retry.title(in: .chinese).contains("重试"))
        for waiting in [retry, .cooldown, .reconnecting] {
            precondition(waiting.symbol == "clock" && waiting.tint == .secondaryLabelColor)
        }
        precondition(QuotaRefreshFeedback.attention("Request timed out").symbol == "exclamationmark.circle")
        precondition(status(trusted: false) == .permission)
        precondition(QuotaAccessibilitySettings.paneName(in: .english, osMajorVersion: 26) == "Accessibility")
        precondition(QuotaAccessibilitySettings.paneName(in: .english, osMajorVersion: 27) == "Device Control and Data Access")
        precondition(QuotaAccessibilitySettings.paneName(in: .chinese, osMajorVersion: 27) == "设备控制和数据访问")
        precondition(status(active: false) == .ready,
                     "A confirmed visible indicator remains ready when Codex is on another screen")
        precondition(status(active: false, visible: false) == .openCodex)
        precondition(status(aligned: false, visible: true) == .findingComposer,
                     "A visible manual placement does not confirm setup")
        precondition(status(visible: false) == .findingComposer)
        precondition(status(aligned: false, visible: false, blocked: true) == .blocked)
        precondition(status(hasQuota: false) == .reading)
        precondition(status(hasQuota: false, unavailable: true) == .unavailable)
        precondition(status() == .ready)
        testQuotaOverview()
        testCreditDetailsReuse()
        testCreditPrefetch()
        testCreditRenewalCounts()
        testPrefetchAccountChange()
        testCreditTimeoutRecovery()
        testCreditRetriesAndIndependentExpiry()
        testCycleComparison()
        testStatusPeriodsAndFreshness()
        testRecoveryControls()
        testInstallationMessages()
        try testLaunchReportRetry()
        testTrendRetentionRequiresSameVerifiedAccountAndPeriod()

        let suite = "codex.quota.setup.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let invitation = "--first-run-setup=\(UUID().uuidString)"
        let managed = QuotaLaunchStatus.prefix + UUID().uuidString
        func presentation(_ flags: [String] = [], preview: Bool = false,
                          automatic: Bool = false) -> QuotaSetupInvitation.Presentation {
            QuotaSetupInvitation.presentation(arguments: ["overlay"] + flags, defaults: defaults,
                                              preview: preview, automaticLaunch: automatic)
        }
        precondition(presentation() == .status, "A manual cold start must open the status window")
        precondition(presentation([managed]) == .silent, "A LaunchAgent start must stay quiet")
        precondition(presentation(automatic: true) == .silent, "An automatic legacy launch must stay quiet")
        precondition(presentation([managed, "--first-run-setup=invalid"]) == .silent)
        precondition(presentation([managed, invitation, "--show-setup"]) == .status)
        precondition(presentation([managed, invitation], preview: true) == .silent)
        precondition(presentation([managed, invitation]) == .firstRun, "Only the first installed launch offers choices")
        precondition(presentation([managed, invitation]) == .silent)
        precondition(presentation([managed, "--first-run-setup=\(UUID().uuidString)"]) == .firstRun,
                     "A clean reinstall can offer setup again")
        print("Quota setup state and one-time launch tests passed")
    }

    static func testTrendRetentionRequiresSameVerifiedAccountAndPeriod() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let account = String(repeating: "a", count: 64)
        let otherAccount = String(repeating: "b", count: 64)
        func window(_ quota: Int, reset: TimeInterval = 1_800_030_000) -> QuotaWindow {
            QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: quota, resets_at: reset)
        }
        func reading(_ windows: [QuotaWindow], account: String? = nil) -> QuotaSnapshot {
            QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970, windows: windows,
                          usage_request_id: 41, usage_account_key: account)
        }
        let original = window(64)
        let trend = QuotaTrend(points: [.init(date: now, percent: 64, segment: 0)], observedToday: nil,
                               usedThisCycle: 36, resetsAt: original.resetDate!, prediction: nil)
        let displayed = [QuotaHistoryDisplayKey(original)!: trend]
        let presentation = QuotaSetupPresentation()
        presentation.showTrends(displayed, account: account)
        presentation.retainTrends(for: reading([original], account: account), now: now)
        precondition(presentation.trends == displayed, "A regular refresh must preserve the confirmed chart")
        let adjusted = window(64, reset: 1_800_030_010)
        let adjustedKey = QuotaHistoryDisplayKey(adjusted)!
        presentation.retainTrends(for: reading([adjusted], account: account), now: now)
        precondition(presentation.trends[adjustedKey]?.points == trend.points &&
                     presentation.trends[adjustedKey]?.resetsAt == adjusted.resetDate,
                     "A small reset correction must keep the confirmed chart while history refreshes")

        let rejected = [reading([original], account: otherAccount), reading([original]),
                        reading([original], account: "raw id"), reading([window(63)], account: account),
                        reading([window(64, reset: 1_800_050_000)], account: account),
                        reading([original, original], account: account)]
        for snapshot in rejected {
            presentation.showTrends(displayed, account: account)
            presentation.retainTrends(for: snapshot, now: now)
            precondition(presentation.trends.isEmpty, "An unconfirmed account, period, or reading must discard the previous chart")
        }
    }

    static func testRecoveryControls() {
        let suite = "quota-entry-points.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(QuotaDisplayMode.load(from: defaults) == .composer)
        precondition(QuotaDisplayMode.load(from: defaults, distribution: .direct) == .menuBar)
        precondition(QuotaSetupInvitation.useMenuOverview(distribution: .direct, mode: .menuBar, statusRequested: false))
        precondition(!QuotaSetupInvitation.useMenuOverview(distribution: .direct, mode: .menuBar, statusRequested: true))
        precondition(!QuotaSetupInvitation.useMenuOverview(distribution: .direct, mode: .both, statusRequested: false))
        precondition(!QuotaSetupInvitation.useMenuOverview(distribution: .legacy, mode: .menuBar, statusRequested: false))
        let finder = QuotaSetupInvitation.needsFirstWindow
        precondition(finder(.direct, .menuBar, false, false))
        precondition(!finder(.direct, .menuBar, true, false))
        precondition(!finder(.direct, .menuBar, false, true))
        precondition(!finder(.legacy, .menuBar, false, false))
        precondition(!finder(.direct, .composer, false, false))
        let handoff = [QuotaLaunchStatus.prefix + UUID().uuidString]
        // Do not dismiss the only visible confirmation on a switch to System Settings.
        for fromImage in [false, true] {
            let entry = QuotaSetupInvitation.presentation(arguments: fromImage ? handoff : [], defaults: defaults,
                preview: false, automaticLaunch: fromImage, imageHandoff: fromImage, firstInstall: true)
            precondition(entry == .firstRun, "A fresh install must open a persistent window")
        }
        precondition(QuotaSetupInvitation.presentation(arguments: [], defaults: defaults, preview: true,
            automaticLaunch: false, firstInstall: true) == .silent)
        precondition(QuotaSetupInvitation.presentation(arguments: ["--show-setup"], defaults: defaults, preview: false,
            automaticLaunch: false, firstInstall: true) == .status)
        precondition(QuotaSetupInvitation.presentation(arguments: [], defaults: defaults, preview: false,
            automaticLaunch: true) == .silent)
        precondition(QuotaSetupInvitation.presentation(arguments: [], defaults: defaults, preview: false,
            automaticLaunch: false) == .status)
        precondition(QuotaSetupInvitation.showInstanceIssue(distribution: .direct, arguments: [], automaticLaunch: false))
        precondition(!QuotaSetupInvitation.showInstanceIssue(distribution: .legacy, arguments: [], automaticLaunch: false))
        precondition(!QuotaSetupInvitation.showInstanceIssue(distribution: .direct, arguments: [], automaticLaunch: true))
        precondition(!QuotaSetupInvitation.showInstanceIssue(distribution: .direct, arguments: handoff, automaticLaunch: false))
        let screens = [CGRect(x: -1200, y: 0, width: 1200, height: 800), CGRect(x: 0, y: 0, width: 1440, height: 900)]
        precondition(!QuotaSetupInvitation.usableMenuAnchor(nil, on: screens))
        precondition(!QuotaSetupInvitation.usableMenuAnchor(.zero, on: screens))
        precondition(!QuotaSetupInvitation.usableMenuAnchor(CGRect(x: 2000, y: 880, width: 40, height: 20), on: screens))
        precondition(QuotaSetupInvitation.usableMenuAnchor(CGRect(x: -350, y: 780, width: 40, height: 20), on: screens))
        precondition(QuotaSetupInvitation.presentation(arguments: handoff, defaults: defaults, preview: false,
                                                       automaticLaunch: true, imageHandoff: true) == .status)
        precondition(QuotaSetupInvitation.presentation(arguments: handoff, defaults: defaults, preview: false,
                                                       automaticLaunch: false) == .silent)
        defaults.set("both", forKey: QuotaDisplayMode.preferenceKey)
        precondition(QuotaDisplayMode.load(from: defaults, distribution: .direct) == .both)
        defaults.set("unrecognized", forKey: QuotaDisplayMode.preferenceKey)
        precondition(QuotaDisplayMode.load(from: defaults) == .composer)
        defaults.set("menuBar", forKey: QuotaDisplayMode.preferenceKey)
        let menu = QuotaDisplayMode.load(from: defaults)
        precondition(menu.showsMenuBar && !menu.showsComposer)
        precondition(QuotaDisplayMode.both.showsMenuBar && QuotaDisplayMode.both.showsComposer)
        let menuState = QuotaSetupOverview(trusted: false, codexActive: false, aligned: false, obstructed: false,
                                           quotaFailure: "额度超时", mode: menu)
        precondition(menuState.status == .menuBarOnly && menuState.readingLabel == "暂不可用")
        precondition(!menuState.canRelocate)
        let access = QuotaSetupPresentation()
        access.update(menuState)
        var trustChecks = 0
        var granted = false
        func checkTrust() -> Bool { trustChecks += 1; return granted }
        precondition(!access.completeComposerRequestIfReady(checkTrust) && trustChecks == 0)
        precondition(access.requestComposer(checkTrust) == .prompt)
        precondition(access.awaitingComposerAccess && access.overview == menuState)
        precondition(access.requestComposer(checkTrust) == .settings)
        precondition(!access.completeComposerRequestIfReady(checkTrust))
        access.cancelComposerRequest()
        granted = true
        precondition(!access.completeComposerRequestIfReady(checkTrust))
        precondition(access.requestComposer(checkTrust) == .enable && !access.awaitingComposerAccess)
        granted = false
        precondition(access.requestComposer(checkTrust) == .prompt)
        granted = true
        precondition(access.completeComposerRequestIfReady(checkTrust))
        precondition(!access.completeComposerRequestIfReady(checkTrust) && access.overview == menuState)
        granted = false
        precondition(access.requestComposer(checkTrust) == .prompt)
        access.update(QuotaSetupOverview(trusted: false, codexActive: false, aligned: false,
                                         obstructed: false, mode: .menuBar, paused: true))
        precondition(!access.awaitingComposerAccess && access.requestComposer(checkTrust) == .ignore)
        access.update(menuState)
        precondition(access.requestComposer(checkTrust) == .prompt)
        access.update(QuotaSetupOverview(trusted: false, codexActive: false, aligned: false,
                                         obstructed: false, mode: .composer))
        precondition(!access.awaitingComposerAccess && access.requestComposer(checkTrust) == .ignore)
        precondition(QuotaDisplayMode.load(from: defaults) == .menuBar)
        let pendingAccount = QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                                language: .english, quotaSource: "Bundled Codex CLI", checkingAccount: true)
        precondition(pendingAccount.windows.isEmpty && pendingAccount.readingLabel == "Waiting for account sync")
        let obstructed = QuotaSetupOverview(trusted: true, codexActive: true, aligned: false, obstructed: true)
        precondition(obstructed.status == .blocked && obstructed.canRelocate)
        let previouslyAligned = QuotaSetupOverview(trusted: false, codexActive: true, aligned: true, obstructed: false)
        precondition(previouslyAligned.status == .permission && !previouslyAligned.aligned,
                     "The status row must not treat an old placement as healthy after permission is revoked")
        guard QuotaManualRelocation.alignmentFeedback(ordered: true, visible: false) == nil else {
            fputs("Manual relocation reported success before the indicator was visible.\n", stderr)
            exit(1)
        }
        precondition(QuotaManualRelocation.alignmentFeedback(ordered: true, visible: true) == .aligned)
        precondition(QuotaManualRelocation.alignmentFeedback(ordered: true, visible: false, timedOut: true) == .obstructed)
        precondition(QuotaManualRelocation.alignmentFeedback(ordered: false, visible: false) == .notFound)
        var relocation = QuotaManualRelocation()
        precondition(relocation.begin() && !relocation.begin())
        let firstRequest = relocation.take()
        precondition(firstRequest != nil && relocation.take() == nil)
        precondition(!relocation.begin())
        relocation.finish(.obstructed, matching: firstRequest)
        precondition(relocation.feedback == .obstructed && relocation.begin())
        precondition(!relocation.finish(.aligned, matching: firstRequest),
                     "A previous request cannot complete a newer relocation")
        relocation.finish(.interrupted)
        precondition(relocation.take() == nil && relocation.feedback == .interrupted)
        var click = QuotaClickTracker(origin: .zero)
        click.update(to: NSPoint(x: 2, y: 1))
        precondition(!click.dragged)
        click.update(to: NSPoint(x: -3, y: -3))
        precondition(click.dragged)
        click.update(to: .zero)
        precondition(click.dragged, "A drag returning to its origin must not open the overview")
    }

    static func testInstallationMessages() {
        func launch(_ placement: QuotaLaunchStatus.Placement, _ reading: QuotaLaunchStatus.Reading) -> QuotaLaunchStatus {
            QuotaLaunchStatus(token: UUID(), version: "1.6.13", pid: 123, reading: reading, placement: placement)
        }
        let covered = launch(.obstructed, .available)
        precondition(covered.message(in: .chinese).contains("收起右侧会话"))
        precondition(covered.detail(in: .english).contains("obstructed"))
        let menuFailure = launch(.menuBarOnly, .unavailable)
        precondition(menuFailure.message(in: .english).contains("sign-in"))
        let menuChecking = launch(.menuBarOnly, .checking)
        precondition(menuChecking.message(in: .chinese).contains("正在读取"))
        let visible = launch(.aligned, .available)
        precondition(visible.message(in: .chinese).contains("已正常显示"))
    }

    static func testLaunchReportRetry() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: support) }
        let target = QuotaLaunchStatus.file(in: support)
        let token = UUID()
        let checking = QuotaLaunchStatus(token: token, version: "1.6.73", pid: 123,
                                        reading: .checking, placement: .needsPermission)
        let available = QuotaLaunchStatus(token: token, version: "1.6.73", pid: 123,
                                         reading: .available, placement: .aligned)

        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let written = DispatchSemaphore(value: 0)
        var failures = 0
        let retry = QuotaLaunchStatusPublisher(write: { report in
            do {
                try report.write(in: support)
                written.signal()
            } catch {
                try FileManager.default.removeItem(at: target)
                throw error
            }
        }, onWriteFailure: { failures += 1 })
        retry.publish(checking, until: ProcessInfo.processInfo.systemUptime + 4)
        precondition(written.wait(timeout: .now() + 5) == .success,
                     "The same startup status must reach disk after a temporary atomic write failure")
        precondition(failures == 1 && QuotaLaunchStatus.read(in: support) == checking)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let latestWritten = DispatchSemaphore(value: 0)
        var attemptedChecking = false
        let latest = QuotaLaunchStatusPublisher(write: { report in
            if report == checking {
                precondition(!attemptedChecking, "A superseded startup status must not be retried")
                attemptedChecking = true
                entered.signal()
                precondition(release.wait(timeout: .now() + 3) == .success)
                throw POSIXError(.EAGAIN)
            }
            precondition(report == available)
            try report.write(in: support)
            latestWritten.signal()
        })
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        latest.publish(checking, until: deadline)
        precondition(entered.wait(timeout: .now() + 3) == .success)
        latest.publish(available, until: deadline)
        release.signal()
        precondition(latestWritten.wait(timeout: .now() + 5) == .success)
        precondition(QuotaLaunchStatus.read(in: support) == available)

        let afterExpiry = DispatchSemaphore(value: 0)
        let expiry = QuotaLaunchStatusPublisher(write: { report in
            precondition(report == available, "Do not start a receipt write past the launch deadline")
            afterExpiry.signal()
        })
        expiry.publish(checking, until: ProcessInfo.processInfo.systemUptime - 1)
        expiry.publish(available, until: ProcessInfo.processInfo.systemUptime + 4)
        precondition(afterExpiry.wait(timeout: .now() + 5) == .success)
        print("Launch receipt recovers from a temporary disk error and preserves the newest status")
    }

    static func testQuotaOverview() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 13,
                               resets_at: now.timeIntervalSince1970 + 302_400)
        let fiveHour = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 84,
                                   resets_at: now.timeIntervalSince1970 + 7_200)
        let expired = QuotaWindow(bucket: "reserve", label: "Reserve", window_minutes: 60, remaining_percent: 50,
                                  resets_at: now.timeIntervalSince1970)
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970 - 4,
                                     windows: [week, fiveHour, expired], plan_type: "prolite", reset_credits_available: 0)
        let overview = QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                         snapshot: snapshot, now: now)
        precondition(overview.status == .ready && overview.placementLabel == "已定位")
        precondition(overview.planTitle == "ChatGPT Pro Lite" && overview.resetsAvailable == 0)
        precondition(overview.windows.map(\.title) == ["每周额度", "5 小时额度", "1小时额度"])
        precondition(overview.windows[0].remainingTimePercent == 50 && overview.windows[0].abovePace)
        precondition(overview.windows[0].timeUntilReset == "还有 3 天 12 小时")
        precondition(overview.windows[1].remainingTimePercent == 40 && !overview.windows[1].abovePace)
        precondition(overview.windows[2].resetDue && overview.windows[2].quotaPercent == nil)
        precondition(overview.windows[2].bucketLabel == "Reserve" && overview.windows[2].timeUntilReset == "待刷新")
        let cached = QuotaSetupOverview(trusted: true, codexActive: true, aligned: false, obstructed: true,
                                       snapshot: snapshot, cached: true, quotaFailure: "读取超时", now: now)
        precondition(cached.status == .blocked && cached.readingLabel == "使用上次读数")
        precondition(cached.resetsAvailable == nil, "Reset opportunities can expire independently of cached quota")
        let partial = QuotaOverviewWindow(QuotaWindow(bucket: "codex", label: nil, window_minutes: nil,
                                                       remaining_percent: nil, resets_at: nil), now: now)
        precondition(partial.remainingTimePercent == nil && partial.quotaPercent == nil)
        precondition(partial.timeUntilReset == "重置时间未知")
        let missingPercent = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: nil, resets_at: nil)
        let missingSnapshot = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970, windows: [missingPercent])
        let missingOverview = QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                                 snapshot: missingSnapshot, now: now)
        precondition(!missingOverview.hasUsableQuota && missingOverview.readingLabel == "额度未知")
        let unknown = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 18, resets_at: nil)
        let fixture = QuotaSnapshot(status: "ok", fetched_at: now.timeIntervalSince1970, windows: [expired, week, unknown])
        for offset in [-1.0, 0, 1] {
            let clock = now.addingTimeInterval(offset)
            let model = QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                          snapshot: fixture, now: clock)
            let bar = QuotaFormatter.entries(fixture, now: clock)
            precondition(model.windows.map(\.quotaPercent) == bar.map(\.remainingPercent))
            precondition(model.windows[0].resetDue == (offset >= 0))
            precondition(model.windows[1].quotaPercent == 13 && model.windows[2].quotaPercent == 18)
            precondition(model.status == .ready && model.readingLabel == "已读取",
                         "When the first period expires, the overview still has a confirmed reading for other periods")
        }
        let corrected = fixture.replacingWindows([expired.markingResetDue(), week, unknown])
        let beforeReset = now.addingTimeInterval(-2)
        let overviewAfterCorrection = QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                                        snapshot: corrected, now: beforeReset, language: .english)
        let entries = QuotaFormatter.entries(corrected, now: beforeReset, language: .english)
        let first = overviewAfterCorrection.windows[0]
        precondition(first.resetDue && first.timeUntilReset == "Awaiting update")
        precondition(first.quotaPercent == nil && first.remainingTimePercent == nil && !first.abovePace)
        precondition(overviewAfterCorrection.windows.map(\.quotaPercent) == entries.map(\.remainingPercent))
        precondition(entries[0].titleText.contains("Awaiting update") && !entries[0].titleText.contains("50%"))
    }
}
