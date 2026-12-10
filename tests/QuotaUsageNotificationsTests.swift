import Foundation
import UserNotifications

@main
struct QuotaUsageNotificationsTests {
    private struct Failure: Error { let message: String }

    static func main() {
        do {
            try testDeliveryFeedback()
            try testStorageFailureFeedback()
            try testPermissionAndPersistentDelivery()
        }
        catch let error as Failure {
            fputs(error.message + "\n", stderr)
            exit(EXIT_FAILURE)
        } catch {
            fputs("Notification test failed: \(error)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func testDeliveryFeedback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = QuotaUsageFiles(directory: root.appendingPathComponent("Usage"))
        var submissions: [UNNotificationRequest] = []
        var completions: [(Bool) -> Void] = []
        let alerts = QuotaUsageNotifications(files: files, checkPermission: { _, _, respond in respond(true) },
                                             submit: { request, respond in
            submissions.append(request)
            completions.append(respond)
        })
        var options = QuotaAlertOptions()
        options.enabled = true
        alerts.configure(options, activatedAt: nil)
        try wait("Expected the authorized fixture to be ready") { alerts.status == .waitingForAccount }

        let now = 1_800_000_000.0
        let accountA = String(repeating: "a", count: 64)
        let accountB = String(repeating: "b", count: 64)
        let accountC = String(repeating: "c", count: 64)
        func read(_ offset: Double, _ percent: Int, account: String) {
            let sampledAt = now + offset
            let window = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300,
                                     remaining_percent: percent, resets_at: now + 10_000)
            alerts.accept(snapshot: QuotaSnapshot(status: "ok", fetched_at: sampledAt, windows: [window]),
                          account: account, language: .english, now: sampledAt)
        }
        func hasDeliveryFailure() -> Bool {
            alerts.status.detail(in: .english) == "Couldn't send the quota notification. Check system notification settings."
        }

        read(0, 40, account: accountA)
        read(30, 4, account: accountA)
        try wait("Crossing three thresholds should submit one notification") { submissions.count == 1 }
        guard submissions[0].content.body.contains("4%") else { throw Failure(message: "Notification omitted the current quota") }
        completions[0](false)
        try wait("A rejected notification was still shown as active") { hasDeliveryFailure() }

        read(60, 4, account: accountA)
        guard hasDeliveryFailure() else { throw Failure(message: "A normal reading cleared an unconfirmed delivery failure") }
        read(90, 0, account: accountA)
        try wait("The next distinct threshold should submit without retrying the failed one") { submissions.count == 2 }
        guard submissions[1].content.body.contains("0%") else { throw Failure(message: "The failed threshold was repeated") }
        completions[1](true)
        try wait("A confirmed notification did not clear the error") { alerts.status == .active }

        read(120, 40, account: accountB)
        read(150, 8, account: accountB)
        try wait("The next account should use its own notification ledger entry") { submissions.count == 3 }
        alerts.invalidateObservation()
        completions[2](false)
        try drainMainQueue()
        guard alerts.status == .waitingForAccount else { throw Failure(message: "An old account delivery changed the current state") }

        read(180, 4, account: accountB)
        read(210, 0, account: accountB)
        try wait("Two distinct thresholds should each be submitted") { submissions.count == 5 }
        completions[4](true)
        completions[3](false)
        try drainMainQueue()
        guard alerts.status == .active else { throw Failure(message: "An out-of-order failure superseded the newer success") }

        alerts.invalidateObservation()
        read(240, 40, account: accountC)
        read(270, 8, account: accountC)
        try wait("A new account's threshold should be submitted") { submissions.count == 6 }
        options.enabled = false
        alerts.configure(options, activatedAt: nil)
        completions[5](false)
        try drainMainQueue()
        guard alerts.status == .off else { throw Failure(message: "An old delivery re-enabled notification feedback") }
        print("Notification submission, failure feedback, deduplication and stale completion checks passed")
    }

    private static func testStorageFailureFeedback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let files = QuotaUsageFiles(directory: root.appendingPathComponent("Usage"))
        let ledger = files.directory.appendingPathComponent("alerts.json")
        let saved = root.appendingPathComponent("saved-ledger")
        var completions: [(Bool) -> Void] = []
        let alerts = QuotaUsageNotifications(files: files, checkPermission: { _, _, reply in reply(true) },
                                             submit: { _, reply in completions.append(reply) })
        var options = QuotaAlertOptions()
        options.enabled = true
        alerts.configure(options, activatedAt: nil)
        try wait("Expected the authorized fixture to wait for an account") { alerts.status == .waitingForAccount }

        let start = 1_800_000_000.0
        let account = String(repeating: "a", count: 64)
        func read(_ offset: Double, _ remaining: Int?) {
            let sampledAt = start + offset
            let window = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300,
                                     remaining_percent: remaining, resets_at: start + 10_000)
            alerts.accept(snapshot: QuotaSnapshot(status: "ok", fetched_at: sampledAt, windows: [window]),
                          account: account, language: .english, now: sampledAt)
        }
        read(0, 40)
        read(30, 8)
        try wait("The first threshold should be pending system confirmation") { completions.count == 1 }
        try fm.moveItem(at: ledger, to: saved)
        try fm.createDirectory(at: ledger, withIntermediateDirectories: false)
        read(60, 4)
        try wait("A failed ledger write should report a storage error") { alerts.status == .storageError }

        read(90, nil)
        try drainMainQueue()
        guard alerts.status == .storageError, completions.count == 1 else {
            throw Failure(message: "An unknown quota percentage cleared the storage error")
        }
        completions[0](false)
        try drainMainQueue()
        guard alerts.status == .storageError else {
            throw Failure(message: "An earlier notification callback hid the current storage error")
        }

        try fm.removeItem(at: ledger)
        read(120, 8)
        try wait("Recovery with the same percentage should require a valid write") { alerts.status == .deliveryError }
        let previouslySaved = try JSONDecoder().decode(QuotaAlertLedger.self, from: Data(contentsOf: saved))
        guard let data = try files.read(ledger, limit: 128 * 1024),
              try JSONDecoder().decode(QuotaAlertLedger.self, from: data) == previouslySaved, completions.count == 1 else {
            throw Failure(message: "The storage error was cleared without restoring the saved ledger")
        }
        read(150, 4)
        try wait("The next eligible notice should submit after successful storage") { completions.count == 2 }
        guard alerts.status == .deliveryError else {
            throw Failure(message: "Storage recovery discarded the last known delivery failure")
        }
        completions[1](true)
        try wait("A successful write and confirmed submission should restore active status") { alerts.status == .active }
        print("Notification storage failure, unknown data and callback ordering checks passed")
    }

    private static func testPermissionAndPersistentDelivery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = QuotaUsageFiles(directory: root.appendingPathComponent("Usage"))
        let ledgerFile = files.directory.appendingPathComponent("alerts.json")
        var permissionRequests: [Bool] = []
        var messages: [(title: String, body: String)] = []
        func notifier(allowed: Bool) -> QuotaUsageNotifications {
            QuotaUsageNotifications(files: files, checkPermission: { _, request, reply in
                permissionRequests.append(request)
                reply(allowed)
            }, submit: { request, reply in
                messages.append((request.content.title, request.content.body))
                reply(true)
            })
        }
        let start: TimeInterval = 1_800_000_000
        let reset: TimeInterval = start + 600
        let accountA = String(repeating: "a", count: 64)
        let accountB = String(repeating: "b", count: 64)
        func read(_ alerts: QuotaUsageNotifications, _ seconds: TimeInterval, _ percent: Int?,
                  account: String, resetsAt: TimeInterval? = nil, status: String = "ok", age: TimeInterval = 0) {
            let observed = start + seconds
            let window = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300,
                                     remaining_percent: percent, resets_at: resetsAt ?? reset)
            let snapshot = QuotaSnapshot(status: status, fetched_at: observed - age, windows: [window])
            alerts.accept(snapshot: snapshot, account: account, language: .english, now: observed)
        }
        func recorded(_ account: String, at offset: TimeInterval) -> Bool {
            guard let data = try? files.read(ledgerFile, limit: 128 * 1024),
                  let ledger = try? JSONDecoder().decode(QuotaAlertLedger.self, from: data) else { return false }
            return ledger.entries.contains { $0.window.account == account && $0.observedAt == start + offset }
        }

        var choices = QuotaAlertOptions()
        let denied = notifier(allowed: false)
        denied.configure(choices, activatedAt: nil)
        guard permissionRequests.isEmpty else { throw Failure(message: "Alerts asked for permission while disabled") }
        choices.enabled = true
        denied.configure(choices, activatedAt: Date(timeIntervalSince1970: start), requestPermission: true)
        try wait("Denied notifications must show the permission guidance") { denied.status == .permissionNeeded }
        read(denied, 0, 32, account: accountA)
        read(denied, 30, 4, account: accountA)
        try drainMainQueue()
        guard permissionRequests == [true], messages.isEmpty, !FileManager.default.fileExists(atPath: files.directory.path) else {
            throw Failure(message: "A denied notification created delivery or identity state")
        }

        let initial = notifier(allowed: true)
        initial.configure(choices, activatedAt: nil)
        try wait("The authorized fixture must wait for an account") { initial.status == .waitingForAccount }
        read(initial, 0, 32, account: accountA)
        read(initial, 30, 4, account: accountA)
        try wait("The first threshold should be submitted and persisted") { messages.count == 1 && recorded(accountA, at: 30) }

        let relaunched = notifier(allowed: true)
        relaunched.configure(choices, activatedAt: nil)
        try wait("Restart must reuse permission without requesting it") { relaunched.status == .waitingForAccount }
        read(relaunched, 60, 32, account: accountA)
        read(relaunched, 90, 4, account: accountA)
        try wait("The repeated crossing should be recorded") { recorded(accountA, at: 90) }
        read(relaunched, 120, 32, account: accountB)
        read(relaunched, 150, 4, account: accountB)
        try wait("A new account should have its own threshold") { recorded(accountB, at: 150) && messages.count >= 2 }
        guard messages.count == 2, messages.allSatisfy({ $0.body.contains("4%") }) else {
            throw Failure(message: "Restart repeated an already sent threshold or suppressed another account")
        }

        read(relaunched, 550, 0, account: accountA, age: 100)
        read(relaunched, 600, 0, account: accountA)
        read(relaunched, 610, 100, account: accountA, resetsAt: reset + 18_000, status: "unavailable")
        read(relaunched, 620, nil, account: accountA, resetsAt: reset + 18_000)
        read(relaunched, 630, 100, account: accountA, resetsAt: reset + 18_000)
        try wait("A valid response from the new cycle should notify") { recorded(accountA, at: 630) && messages.count >= 3 }
        read(relaunched, 660, 99, account: accountA, resetsAt: reset + 18_000)
        read(relaunched, 690, 4, account: accountA, resetsAt: reset + 18_000)
        try wait("The new cycle should allow the threshold again") { recorded(accountA, at: 690) && messages.count >= 4 }
        guard permissionRequests == [true, false, false], messages.count == 4,
              messages[2].title == "A new Codex quota period has started", messages[2].body.contains("100%"),
              messages[3].title == "Codex quota is low", messages[3].body.contains("4%") else {
            throw Failure(message: "A stale, unknown, expired or repeated reading sent an extra alert")
        }
        print("Permission denial, new-account delivery, restart deduplication and valid reset delivery checks passed")
    }

    private static func wait(_ message: String, until condition: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        if !condition() { throw Failure(message: message) }
    }

    private static func drainMainQueue() throws {
        var drained = false
        DispatchQueue.main.async { drained = true }
        try wait("Main queue did not process the fixture callbacks") { drained }
    }
}
