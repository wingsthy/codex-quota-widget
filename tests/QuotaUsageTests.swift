import Foundation

@main
struct QuotaUsageTests {
    static func main() throws {
        let now: TimeInterval = 1_800_000_000
        let accountA = String(repeating: "a", count: 64)
        let accountB = String(repeating: "b", count: 64)
        let windowID = QuotaUsageWindowID(account: accountA, bucket: "codex", minutes: 300)
        let reset = now + 10_000
        func sample(_ offset: Double, _ percent: Int, resetAt: Double = reset,
                    window: QuotaUsageWindowID = windowID) -> QuotaUsageSample {
            QuotaUsageSample(window: window, observedAt: now + offset, resetAt: resetAt, percent: percent)
        }

        var ledger = QuotaAlertLedger()
        var options = QuotaAlertOptions()
        precondition(ledger.add(sample(0, 32), options: options) == nil && ledger.entries.isEmpty)
        options.enabled = true
        precondition(ledger.add(sample(0, 32), options: options) == nil)
        precondition(ledger.add(sample(30, 4), options: options)?.kind == .threshold(.five))
        precondition(ledger.entries[0].crossed == [.thirty, .ten, .five])
        let bytes = try JSONEncoder().encode(ledger)
        ledger = try JSONDecoder().decode(QuotaAlertLedger.self, from: bytes)
        precondition(ledger.add(sample(60, 32), options: options) == nil)
        precondition(ledger.add(sample(90, 4), options: options) == nil)
        precondition(ledger.add(sample(120, 0), options: options)?.kind == .threshold(.empty))
        precondition(ledger.add(sample(150, 0), options: options) == nil)
        precondition(ledger.add(sample(100, 100), options: options) == nil)

        let otherAccount = QuotaUsageWindowID(account: accountB, bucket: "codex", minutes: 300)
        let otherWindow = QuotaUsageWindowID(account: accountA, bucket: "codex", minutes: 10_080)
        for window in [otherAccount, otherWindow] {
            precondition(ledger.add(sample(0, 32, window: window), options: options) == nil)
            precondition(ledger.add(sample(30, 8, window: window), options: options)?.kind == .threshold(.ten))
        }
        let nextReset = reset + 18_000
        precondition(ledger.add(sample(180, 10, resetAt: reset + 1), options: options) == nil)
        precondition(ledger.add(sample(10_001, 95, resetAt: nextReset), options: options)?.kind == .cycleReset)
        precondition(ledger.add(sample(10_031, 25, resetAt: nextReset), options: options)?.kind == .threshold(.thirty))
        precondition(ledger.add(sample(10_061, 10, resetAt: nextReset), options: options,
                               establishesBaseline: true) == nil)
        precondition(ledger.add(sample(10_091, 5, resetAt: nextReset), options: options)?.kind == .threshold(.five))
        let observed = try JSONEncoder().encode(ledger)
        let restored = try JSONDecoder().decode(QuotaAlertLedger.self, from: observed)
        precondition(ledger == restored)
        try testResetTimeAdjustments()

        let valid = QuotaWindow(bucket: "codex", label: "discarded", window_minutes: 300, remaining_percent: 0, resets_at: reset)
        let unknown = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: nil, resets_at: reset)
        let expiry = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 0, resets_at: now)
        let snapshot = QuotaSnapshot(status: "ok", fetched_at: now, windows: [valid, unknown, expiry])
        precondition(QuotaUsageSample.samples(snapshot, account: accountA, now: now) == [sample(0, 0)])
        precondition(QuotaUsageSample.samples(snapshot, account: accountA, now: now + 91).isEmpty)
        precondition(QuotaUsageSample.samples(snapshot, account: "user@example.invalid", now: now).isEmpty)
        let duplicate = QuotaSnapshot(status: "ok", fetched_at: now, windows: [valid, valid])
        precondition(QuotaUsageSample.samples(duplicate, account: accountA, now: now).isEmpty)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let usage = QuotaUsageFiles(directory: folder.appendingPathComponent("Usage"))
        let salt = try usage.identitySalt()
        let sameSalt = try usage.identitySalt()
        precondition(salt.count == 64 && salt == sameSalt)
        let ledgerFile = usage.directory.appendingPathComponent("alerts.json")
        try usage.write(bytes, to: ledgerFile)
        let roundTrip = try usage.read(ledgerFile, limit: 128 * 1024)
        precondition(roundTrip == bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: ledgerFile.path)
        precondition(attributes[.posixPermissions] as? Int == 0o600)
        let alias = usage.directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: ledgerFile)
        do { _ = try usage.read(alias, limit: 128 * 1024); preconditionFailure("Refuse symlinked state") }
        catch is CocoaError {}
        print("Quota alert, account isolation and private storage tests passed")
    }

    static func testResetTimeAdjustments() throws {
        let account = String(repeating: "a", count: 64)
        let window = QuotaUsageWindowID(account: account, bucket: "codex", minutes: 300)
        let now = 1_800_000_000.0
        let reset = now + 1_000
        var options = QuotaAlertOptions()
        options.enabled = true
        func sample(_ offset: Double, _ percent: Int, _ resetAt: Double) -> QuotaUsageSample {
            QuotaUsageSample(window: window, observedAt: now + offset, resetAt: resetAt, percent: percent)
        }
        for correction in [-10.0, 10.0] {
            let corrected = reset + correction
            var ledger = QuotaAlertLedger()
            precondition(ledger.add(sample(0, 32, reset), options: options) == nil)
            precondition(ledger.add(sample(30, 4, corrected), options: options)?.kind == .threshold(.five),
                         "A small reset-time correction must still allow the most urgent threshold")
            let saved = try JSONEncoder().encode(ledger)
            ledger = try JSONDecoder().decode(QuotaAlertLedger.self, from: saved)
            precondition(ledger.add(sample(60, 32, corrected), options: options) == nil)
            precondition(ledger.add(sample(90, 4, reset), options: options) == nil,
                         "Correcting the same cycle again must not repeat its reminder after restart")
            precondition(ledger.add(sample(120, 0, reset), options: options)?.kind == .threshold(.empty))
        }
        var nearReset = QuotaAlertLedger()
        precondition(nearReset.add(sample(960, 12, reset), options: options) == nil)
        precondition(nearReset.add(sample(1_001, 4, reset + 10), options: options)?.kind == .threshold(.five),
                     "An adjustment just after the old reset time must not announce a new cycle")
        let nextReset = reset + 18_000
        precondition(nearReset.add(sample(1_020, 98, nextReset), options: options)?.kind == .cycleReset)
        precondition(nearReset.add(sample(1_050, 4, nextReset), options: options)?.kind == .threshold(.five))
        var earlyReset = QuotaAlertLedger()
        precondition(earlyReset.add(sample(0, 32, reset), options: options) == nil)
        precondition(earlyReset.add(sample(30, 4, reset + 120), options: options) == nil,
                     "A substantial date shift with no replenishment is insufficient to confirm an early reset")
        precondition(earlyReset.add(sample(60, 100, reset + 120), options: options)?.kind == .cycleReset)

        let minute = QuotaUsageWindowID(account: account, bucket: "codex", minutes: 1)
        var shortWindow = QuotaAlertLedger()
        precondition(shortWindow.add(.init(window: minute, observedAt: now, resetAt: now + 60, percent: 15),
                                     options: options) == nil)
        precondition(shortWindow.add(.init(window: minute, observedAt: now + 61, resetAt: now + 120, percent: 100),
                                     options: options)?.kind == .cycleReset)
    }
}
