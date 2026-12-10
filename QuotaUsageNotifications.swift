import Foundation
import UserNotifications

final class QuotaUsageNotifications: NSObject, UNUserNotificationCenterDelegate {
    typealias CheckPermission = (UNUserNotificationCenterDelegate, Bool, @escaping (Bool) -> Void) -> Void
    typealias Submit = (UNNotificationRequest, @escaping (Bool) -> Void) -> Void

    enum Status: Equatable {
        case off, checking, permissionNeeded, waitingForAccount, active, storageError, deliveryError

        func detail(in language: QuotaLanguage) -> String? {
            switch self {
            case .off: return nil
            case .checking: return language.text("正在检查通知权限…", "Checking notification permission…")
            case .permissionNeeded:
                return language.text("请在系统设置的「通知」中允许额度圆环发送通知。", "Allow Codex Quota Overlay in System Settings → Notifications.")
            case .waitingForAccount:
                return language.text("等待所选 CLI 确认用户和工作区。", "Waiting for the selected CLI to confirm the user and workspace.")
            case .active: return language.text("额度提醒已启用。", "Quota alerts are enabled.")
            case .storageError: return language.text("暂时无法保存提醒状态。", "Couldn't save alert state.")
            case .deliveryError: return language.text("未能发送额度提醒。请检查系统通知设置。",
                                                      "Couldn't send the quota notification. Check system notification settings.")
            }
        }
    }

    private let files: QuotaUsageFiles
    private let checkPermission: CheckPermission
    private let submit: Submit
    private let queue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.usage-alerts", qos: .utility)
    // Ledger state is accessed only on queue.
    private var ledger: QuotaAlertLedger?
    private var needsLedgerWrite = false
    private var options = QuotaAlertOptions()
    private var activation: TimeInterval?
    private var authorized = false
    private var permissionCheck = 0
    private var observation = 0
    private var submission = 0
    private var lastCompletedSubmission = 0
    private var deliveryFailed = false
    private var salt: String?
    private(set) var status = Status.off {
        didSet { if oldValue != status { onStatus?(status) } }
    }

    var onStatus: ((Status) -> Void)?
    var onIdentitySalt: ((String?) -> Void)?

    init(files: QuotaUsageFiles = .standard, checkPermission: @escaping CheckPermission = systemPermission,
         submit: @escaping Submit = systemSubmit) {
        self.files = files
        self.checkPermission = checkPermission
        self.submit = submit
    }

    func configure(_ choices: QuotaAlertOptions, activatedAt: Date?, requestPermission: Bool = false) {
        options = choices
        activation = activatedAt?.timeIntervalSince1970
        if !options.enabled {
            permissionCheck += 1
            authorized = false
            invalidateObservation()
            setSalt(nil)
            status = .off
            return
        }
        updatePermission(request: requestPermission)
    }

    func updatePermission(request: Bool = false) {
        guard options.enabled else { return }
        permissionCheck += 1
        let token = permissionCheck
        if !authorized { status = .checking }
        checkPermission(self, request) { [weak self] allowed in
            DispatchQueue.main.async { [weak self] in self?.applyPermission(allowed, token: token) }
        }
    }

    private func applyPermission(_ allowed: Bool, token: Int) {
        guard options.enabled, permissionCheck == token else { return }
        authorized = allowed
        if !allowed {
            invalidateObservation()
            setSalt(nil)
            status = .permissionNeeded
            return
        }
        guard salt == nil else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let key = try? self.files.identitySalt()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.options.enabled, self.permissionCheck == token else { return }
                self.setSalt(key)
                self.status = key == nil ? .storageError : .waitingForAccount
            }
        }
    }

    private static func systemPermission(_ delegate: UNUserNotificationCenterDelegate, _ request: Bool,
                                         _ respond: @escaping (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        func readSettings() {
            center.getNotificationSettings { settings in
                respond(settings.authorizationStatus == .authorized && settings.alertSetting != .disabled)
            }
        }
        if request { center.requestAuthorization(options: [.alert]) { _, _ in readSettings() } }
        else { readSettings() }
    }

    private static func systemSubmit(_ request: UNNotificationRequest, _ respond: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().add(request) { error in respond(error == nil) }
    }

    func invalidateObservation() {
        observation += 1
        deliveryFailed = false
        if authorized && salt != nil { status = .waitingForAccount }
    }

    func accept(snapshot: QuotaSnapshot, account: String?, language: QuotaLanguage, now: TimeInterval) {
        guard options.enabled, authorized, salt != nil else { return }
        guard let account else { invalidateObservation(); return }
        let samples = QuotaUsageSample.samples(snapshot, account: account, now: now)
        guard !samples.isEmpty else { return }
        let choices = options
        let enabledAt = activation
        let token = observation
        queue.async { [weak self] in
            guard let self else { return }
            let result = Result { try self.record(samples, choices: choices, enabledAt: enabledAt) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.authorized, self.options.enabled, token == self.observation else { return }
                switch result {
                case .failure: self.status = .storageError
                case .success(let alerts):
                    self.status = self.deliveryFailed ? .deliveryError : .active
                    alerts.forEach { self.deliver($0, language: language) }
                }
            }
        }
    }

    private func record(_ samples: [QuotaUsageSample], choices: QuotaAlertOptions,
                        enabledAt: TimeInterval?) throws -> [QuotaAlert] {
        let file = files.directory.appendingPathComponent("alerts.json")
        if ledger == nil {
            let bytes = try files.read(file, limit: 128 * 1024)
            let saved = try bytes.map { try JSONDecoder().decode(QuotaAlertLedger.self, from: $0) } ?? QuotaAlertLedger()
            guard saved.isValid else { throw CocoaError(.fileReadCorruptFile) }
            ledger = saved
        }
        guard var updated = ledger else { return [] }
        let alerts = samples.compactMap { sample in
            let prior = updated.entries.first { $0.window == sample.window }
            let baseline = enabledAt.map { date in prior.map { $0.observedAt < date } ?? true } ?? false
            return updated.add(sample, options: choices, establishesBaseline: baseline)
        }
        if updated != ledger || needsLedgerWrite {
            // Recovery must prove that writes work, even if quota returns to the saved value.
            needsLedgerWrite = true
            try files.write(JSONEncoder().encode(updated), to: file)
            ledger = updated
            needsLedgerWrite = false
        }
        return alerts
    }

    private func setSalt(_ value: String?) {
        guard salt != value else { return }
        salt = value
        onIdentitySalt?(value)
    }

    private func deliver(_ alert: QuotaAlert, language: QuotaLanguage) {
        let period = QuotaFormatter.windowLength(alert.window.minutes, language: language)
        let content = UNMutableNotificationContent()
        switch alert.kind {
        case .threshold(let threshold):
            guard options.thresholds.contains(threshold) else { return }
            content.title = language.text("Codex 额度不足", "Codex quota is low")
            content.body = language.text("\(period)额度剩余 \(alert.percent)%", "\(period) quota has \(alert.percent)% remaining")
        case .cycleReset:
            guard options.cycleReset else { return }
            content.title = language.text("Codex 额度已进入新周期", "A new Codex quota period has started")
            content.body = language.text("\(period)额度可用 \(alert.percent)%", "\(period) quota has \(alert.percent)% available")
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        submission += 1
        let currentSubmission = submission
        let token = observation
        submit(request) { [weak self] accepted in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.authorized, self.options.enabled, token == self.observation,
                      currentSubmission > self.lastCompletedSubmission else { return }
                self.lastCompletedSubmission = currentSubmission
                self.deliveryFailed = !accepted
                if self.status != .storageError { self.status = accepted ? .active : .deliveryError }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
