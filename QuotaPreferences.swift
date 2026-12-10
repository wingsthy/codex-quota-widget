import Foundation

enum QuotaDisplayPause: Equatable {
    case none
    case until(Date)
    case untilRestart

    static let preferenceKey = "quotaPauseUntil"

    static func load(from defaults: UserDefaults, now: Date = Date()) -> Self {
        guard let date = defaults.object(forKey: preferenceKey) as? Date,
              date > now, date.timeIntervalSince(now) <= 3_600 else { return .none }
        return .until(date)
    }

    func save(to defaults: UserDefaults) {
        if case .until(let date) = self { defaults.set(date, forKey: Self.preferenceKey) }
        else { defaults.removeObject(forKey: Self.preferenceKey) }
    }
}

struct QuotaPreferences: Equatable {
    var policy: QuotaDisplayPolicy = .automatic
    var dateStyle: QuotaDateStyle = .monthFirst
    var compactDates = false
    var language: QuotaLanguage = .system
    var autoCheckUpdates = false
    var alerts = QuotaAlertOptions()
    var alertActivation: Date?
    var historyEnabled = false

    init(defaults: UserDefaults = .standard) {
        policy = defaults.string(forKey: "quotaPrimaryPeriod").flatMap(QuotaDisplayPolicy.init(rawValue:)) ?? .automatic
        dateStyle = defaults.string(forKey: "quotaResetDateStyle").flatMap(QuotaDateStyle.init(rawValue:)) ?? .monthFirst
        compactDates = defaults.bool(forKey: "quotaCompactDates")
        language = defaults.string(forKey: "quotaLanguage").flatMap(QuotaLanguage.init(rawValue:)) ?? .system
        autoCheckUpdates = defaults.bool(forKey: "quotaAutoCheckUpdates")
        alerts.enabled = defaults.bool(forKey: "quotaAlertsEnabled")
        if let thresholds = defaults.array(forKey: "quotaAlertThresholds") as? [Int] {
            alerts.thresholds = Set(thresholds.compactMap(QuotaThreshold.init(rawValue:)))
        }
        alerts.cycleReset = defaults.object(forKey: "quotaAlertCycleReset") as? Bool ?? true
        alertActivation = defaults.object(forKey: "quotaAlertActivation") as? Date
        historyEnabled = defaults.bool(forKey: "quotaLocalHistory")
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(policy.rawValue, forKey: "quotaPrimaryPeriod")
        defaults.set(dateStyle.rawValue, forKey: "quotaResetDateStyle")
        defaults.set(compactDates, forKey: "quotaCompactDates")
        defaults.set(language.rawValue, forKey: "quotaLanguage")
        defaults.set(autoCheckUpdates, forKey: "quotaAutoCheckUpdates")
        defaults.set(alerts.enabled, forKey: "quotaAlertsEnabled")
        defaults.set(alerts.thresholds.map(\.rawValue).sorted(), forKey: "quotaAlertThresholds")
        defaults.set(alerts.cycleReset, forKey: "quotaAlertCycleReset")
        defaults.set(alertActivation, forKey: "quotaAlertActivation")
        defaults.set(historyEnabled, forKey: "quotaLocalHistory")
    }
}
