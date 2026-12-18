import AppKit
import SwiftUI

enum QuotaDisplayMode: String, CaseIterable {
    case composer, menuBar, both

    static let preferenceKey = "quotaDisplayMode"
    static func load(from defaults: UserDefaults, distribution: QuotaDistribution = .current) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? (distribution == .direct ? .menuBar : .composer)
    }

    var showsComposer: Bool { self != .menuBar }
    var showsMenuBar: Bool { self != .composer }
    func title(in language: QuotaLanguage) -> String {
        switch self {
        case .composer: return language.text("仅输入框", "Composer only")
        case .both: return language.text("输入框与菜单栏", "Composer and menu bar")
        case .menuBar: return language.text("仅菜单栏", "Menu bar only")
        }
    }
}

struct QuotaClickTracker {
    let origin: NSPoint
    private(set) var dragged = false

    mutating func update(to point: NSPoint) {
        if hypot(point.x - origin.x, point.y - origin.y) >= 4 { dragged = true }
    }
}

struct QuotaManualRelocation {
    enum Feedback: Equatable {
        case checking, aligned, obstructed, notFound, interrupted
        func title(in language: QuotaLanguage) -> String {
            switch self {
            case .checking: return language.text("正在重新定位…", "Locating the composer…")
            case .aligned: return language.text("已重新定位到主输入框。", "Found the main composer.")
            case .obstructed: return language.text("主输入框旁的目标位置被遮挡或空间不足。", "There is no visible space next to the main composer.")
            case .notFound: return language.text("暂未找到主输入框旁的可用位置。", "No position found next to the main composer.")
            case .interrupted: return language.text("主会话已变化。请回到 Codex 主会话再试。", "The main chat changed. Return to it and try again.")
            }
        }
    }
    private(set) var feedback: Feedback?
    private var request: UUID?
    private var queued = false
    var isChecking: Bool { feedback == .checking }

    static func alignmentFeedback(ordered: Bool, visible: Bool, timedOut: Bool = false) -> Feedback? {
        guard ordered else { return .notFound }
        if visible { return .aligned }
        return timedOut ? .obstructed : nil
    }

    mutating func begin() -> Bool {
        guard !isChecking else { return false }
        request = UUID()
        queued = true
        feedback = .checking
        return true
    }

    mutating func take() -> UUID? {
        guard queued else { return nil }
        queued = false
        return request
    }

    @discardableResult
    mutating func finish(_ result: Feedback, matching completed: UUID? = nil) -> Bool {
        guard isChecking, completed == nil || completed == request else { return false }
        request = nil
        queued = false
        feedback = result
        return true
    }

    mutating func reset() { self = Self() }
}

enum QuotaSetupInvitation {
    enum Presentation: Equatable { case silent, firstRun, status }

    static func useMenuOverview(distribution: QuotaDistribution, mode: QuotaDisplayMode,
                                statusRequested: Bool) -> Bool {
        distribution == .direct && mode == .menuBar && !statusRequested
    }

    static func usableMenuAnchor(_ rect: CGRect?, on screens: [CGRect]) -> Bool {
        guard let rect, !rect.isEmpty else { return false }
        return screens.contains { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) }
    }

    static func presentation(arguments: [String], defaults: UserDefaults, preview: Bool,
                             automaticLaunch: Bool, imageHandoff: Bool = false) -> Presentation {
        if preview { return .silent }
        // A receipt requested by a user opening the DMG must not hide the overview.
        if imageHandoff || arguments.contains("--show-setup") { return .status }
        if consume(arguments: arguments, defaults: defaults) { return .firstRun }
        return automaticLaunch || QuotaLaunchStatus.token(in: arguments) != nil ? .silent : .status
    }

    static func consume(arguments: [String], defaults: UserDefaults) -> Bool {
        let prefix = "--first-run-setup="
        let key = "shownSetupInstallation"
        guard let argument = arguments.first(where: { $0.hasPrefix(prefix) }),
              let installation = UUID(uuidString: String(argument.dropFirst(prefix.count))),
              defaults.string(forKey: key) != installation.uuidString else { return false }
        defaults.set(installation.uuidString, forKey: key)
        return true
    }
}

enum QuotaAccessibilitySettings {
    static let paneURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    static func paneName(in language: QuotaLanguage, osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> String {
        if osMajorVersion >= 27 {
            return language.text("设备控制和数据访问", "Device Control and Data Access")
        }
        return language.text("辅助功能", "Accessibility")
    }
}

enum QuotaSetupStatus: Equatable {
    case permission, openCodex, findingComposer, blocked, reading, unavailable, ready, menuBarOnly, paused

    init(placement: QuotaLaunchStatus.Placement, hasQuota: Bool, quotaUnavailable: Bool) {
        switch placement {
        case .menuBarOnly: self = .menuBarOnly
        case .paused: self = .paused
        case .needsPermission: self = .permission
        case .waitingForCodex: self = .openCodex
        case .locating: self = .findingComposer
        case .obstructed: self = .blocked
        case .aligned: self = hasQuota ? .ready : (quotaUnavailable ? .unavailable : .reading)
        }
    }

    var message: String { message(in: .chinese) }

    func message(in language: QuotaLanguage) -> String {
        switch self {
        case .permission:
            let pane = QuotaAccessibilitySettings.paneName(in: language)
            return language.text("辅助功能用于定位主输入框。请在「系统设置 → 隐私与安全性 → \(pane)」中允许「Codex 额度圆环」，然后切回 Codex 主会话。额度由所选 CLI 读取，诊断日志保存在本机。",
                                 "Accessibility locates the main composer. Allow Codex Quota Overlay in System Settings → Privacy & Security → \(pane), then return to a main Codex chat. The selected CLI reads quota. Diagnostic logs stay on this Mac.")
        case .openCodex: return language.text("请打开 Codex 或切回前台，进入一条主会话。额度圆环会显示在输入框的原生圆环左边。", "Open a main Codex chat. The indicator appears to the left of the built-in ring in the composer.")
        case .findingComposer: return language.text("正在查找主会话的输入框。请让主会话留在前台，并确保输入框可见。", "Looking for the main composer. Keep the chat in front and the composer visible.")
        case .blocked: return language.text("当前无法在主输入框旁显示。请试着收起右侧会话或拉宽 Codex 窗口。", "Close the side chat or widen the Codex window to make room next to the composer.")
        case .reading: return language.text("圆环已定位，正在读取额度。", "The indicator is positioned and reading quota.")
        case .unavailable: return language.text("圆环已定位，暂时读不到额度。请检查 ChatGPT 登录状态和网络。", "The indicator is positioned. Check your ChatGPT sign-in and network connection to read quota.")
        case .ready: return language.text("额度圆环已显示在主会话输入框旁。", "The quota indicator is visible next to the main composer.")
        case .menuBarOnly: return language.text("仅菜单栏模式可直接查看额度，无需辅助功能授权。", "Menu bar only mode can show quota without Accessibility access.")
        case .paused: return language.text("输入框圆环已暂停。恢复后会重新检查主会话的位置。", "The composer indicator is paused. Resuming checks the current main composer.")
        }
    }
}

struct QuotaOverviewWindow: Equatable {
    let title: String
    let bucketLabel: String?
    let quotaPercent: Int?
    let remainingTimePercent: Int?
    let resetDate: Date?
    let remainingMinutes: Int?
    let resetDue: Bool
    let language: QuotaLanguage
    let dailyBudget: QuotaDailyBudget?
    let historyKey: QuotaHistoryDisplayKey?

    init(_ window: QuotaWindow, now: Date, language: QuotaLanguage = .chinese) {
        self.language = language
        dailyBudget = QuotaDailyBudget(window: window, at: now)
        historyKey = QuotaHistoryDisplayKey(window)
        switch window.window_minutes {
        case 300: title = language.text("5 小时额度", "5-hour quota")
        case 10080: title = language.text("每周额度", "Weekly quota")
        default:
            let general = language.text("额度", "Quota")
            title = (window.window_minutes ?? 0) > 0 ? QuotaFormatter.windowLength(window.window_minutes, language: language) + language.text("额度", " quota") : general
        }
        bucketLabel = window.bucket == "codex" ? nil : window.label ?? window.bucket
        let state = window.displayState(at: now)
        resetDate = state.resetDate
        resetDue = state.resetDue
        quotaPercent = state.remainingPercent
        if let secondsLeft = state.secondsLeft, secondsLeft > 0 {
            remainingMinutes = Int(exactly: ceil(secondsLeft / 60))
            remainingTimePercent = window.window_minutes.flatMap {
                guard $0 > 0 else { return nil }
                return Int(ceil(min(1, secondsLeft / (Double($0) * 60)) * 100))
            }
        } else {
            remainingMinutes = nil
            remainingTimePercent = nil
        }
    }

    var abovePace: Bool {
        guard let quotaPercent, let remainingTimePercent else { return false }
        return quotaPercent < remainingTimePercent
    }

    var timeUntilReset: String {
        if resetDue { return language.text("待刷新", "Awaiting update") }
        guard let minutes = remainingMinutes else { return language.text("重置时间未知", "Reset time unknown") }
        if minutes >= 1440 { return language.text("还有 \(minutes / 1440) 天 \(minutes % 1440 / 60) 小时", "Resets in \(minutes / 1440)d \(minutes % 1440 / 60)h") }
        if minutes >= 60 { return language.text("还有 \(minutes / 60) 小时 \(minutes % 60) 分钟", "Resets in \(minutes / 60)h \(minutes % 60)m") }
        return language.text("还有 \(minutes) 分钟", "Resets in \(minutes)m")
    }
}

struct QuotaSetupOverview: Equatable {
    private static let planNames = ["free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro",
                                    "prolite": "Pro Lite", "pro_lite": "Pro Lite", "pro-lite": "Pro Lite",
                                    "team": "Team", "business": "Business", "enterprise": "Enterprise", "edu": "Edu"]
    let status: QuotaSetupStatus
    let trusted: Bool
    let codexActive: Bool
    private let placement: QuotaLaunchStatus.Placement
    let windows: [QuotaOverviewWindow]
    let planTitle: String?
    let updatedAt: Date?
    let cached: Bool
    let resetsAvailable: Int?
    let lastResetCount: Int?
    let apiKeyBilling: Bool
    let quotaFailure: String?
    let retryAt: Date?
    let checkingAccount: Bool
    let canRepairSource: Bool
    let needsDesktopSignIn: Bool
    let mode: QuotaDisplayMode
    let paused: Bool
    let appearance: QuotaAppearance
    let language: QuotaLanguage
    let quotaSource: String?
    let historyEnabled: Bool

    init(trusted: Bool, codexActive: Bool, aligned: Bool, obstructed: Bool,
         snapshot: QuotaSnapshot? = nil, cached: Bool = false, lastResetCount: Int? = nil,
         quotaFailure: String? = nil, apiKeyBilling: Bool = false, canRepairSource: Bool = false,
         appearance: QuotaAppearance = .standard, mode: QuotaDisplayMode = .composer, now: Date = Date(),
         retryAt: Date? = nil, paused: Bool = false, language: QuotaLanguage = .chinese, quotaSource: String? = nil,
         historyEnabled: Bool = false, checkingAccount: Bool = false, needsDesktopSignIn: Bool = false) {
        self.trusted = trusted
        self.codexActive = codexActive
        placement = QuotaLaunchStatus.Placement(showsComposer: mode.showsComposer, paused: paused,
                                                trusted: trusted, codexActive: codexActive,
                                                confirmedVisible: aligned, obstructed: obstructed)
        self.cached = cached
        self.apiKeyBilling = apiKeyBilling
        self.quotaFailure = quotaFailure
        self.retryAt = retryAt
        self.checkingAccount = checkingAccount
        self.canRepairSource = canRepairSource
        self.needsDesktopSignIn = needsDesktopSignIn
        self.mode = mode
        self.paused = paused
        self.appearance = appearance
        self.language = language
        self.quotaSource = quotaSource
        self.historyEnabled = historyEnabled
        windows = snapshot?.windows.map { QuotaOverviewWindow($0, now: now, language: language) } ?? []
        updatedAt = snapshot.map { Date(timeIntervalSince1970: $0.fetched_at) }
        resetsAvailable = cached ? nil : snapshot?.reset_credits_available
        self.lastResetCount = cached && snapshot != nil ? lastResetCount : nil
        planTitle = snapshot?.plan_type.flatMap { Self.planNames[$0.lowercased()] }.map { "ChatGPT " + $0 }
        status = QuotaSetupStatus(placement: placement,
                                  hasQuota: windows.contains { $0.quotaPercent != nil },
                                  quotaUnavailable: quotaFailure != nil)
    }

    var aligned: Bool { placement == .aligned }

    var creditRetryLabel: String {
        if let retryAt, retryAt > Date() { return QuotaRefreshFeedback.retryAt(retryAt).title(in: language) }
        return language.text("暂时无法读取", "Temporarily unavailable")
    }

    var placementLabel: String {
        switch placement {
        case .menuBarOnly: return mode.title(in: language)
        case .paused: return language.text("已暂停", "Paused")
        case .aligned: return language.text("已定位", "Positioned")
        case .needsPermission: return language.text("等待授权", "Needs permission")
        case .waitingForCodex: return language.text("等待 Codex 主会话", "Waiting for a Codex chat")
        case .obstructed: return language.text("暂时无法显示", "No visible space")
        case .locating: return language.text("正在查找输入框", "Finding composer")
        }
    }

    var readingLabel: String {
        if apiKeyBilling { return language.text("API Key 模式", "API key mode") }
        if cached && hasUsableQuota { return language.text("使用上次读数", "Using last reading") }
        if hasUsableQuota { return language.text("已读取", "Available") }
        if checkingAccount { return language.text("等待账号同步", "Waiting for account sync") }
        if windows.contains(where: \.resetDue) { return language.text("等待新周期", "Waiting for new cycle") }
        if quotaFailure != nil { return language.text("暂不可用", "Unavailable") }
        if !windows.isEmpty { return language.text("额度未知", "Quota unknown") }
        return language.text("等待更新", "Waiting for update")
    }

    var hasUsableQuota: Bool { windows.contains { $0.quotaPercent != nil } }
    var canRelocate: Bool { mode.showsComposer && !paused && trusted && codexActive }
}

enum QuotaRefreshFeedback: Equatable {
    case refreshing
    case updated
    case cooldown
    case retryAt(Date)
    case reconnecting
    case attention(String)

    var title: String { title(in: .chinese) }

    func title(in language: QuotaLanguage) -> String {
        switch self {
        case .refreshing: return language.text("刷新中…", "Refreshing…")
        case .updated: return language.text("已刷新", "Refreshed")
        case .cooldown: return language.text("请稍后刷新", "Try again shortly")
        case .retryAt(let date):
            let time = date.formatted(.dateTime.hour().minute().second())
            return language.text("预计 \(time) 重试", "Retry around \(time)")
        case .reconnecting: return language.text("正在连接额度来源…", "Connecting to quota source…")
        case .attention(let message): return message
        }
    }

    var symbol: String {
        switch self {
        case .refreshing: return "arrow.clockwise"
        case .updated: return "checkmark"
        case .cooldown, .retryAt, .reconnecting: return "clock"
        case .attention: return "exclamationmark.circle"
        }
    }

    var tint: NSColor {
        switch self {
        case .refreshing: return .controlAccentColor
        case .updated: return .systemGreen
        case .cooldown, .retryAt, .reconnecting: return .secondaryLabelColor
        case .attention: return .systemOrange
        }
    }
}

final class QuotaSetupPresentation: ObservableObject {
    enum CreditDetails: Equatable {
        case idle, loading(UUID), loaded([QuotaResetCredit]?), failed
    }
    @Published var choosingDisplayMode = false
    @Published var showInstallTip = false
    @Published var readyUpdate: String?
    @Published var installingUpdate = false
    @Published var statusWindowOpen = false
    @Published var openPopover: QuotaOverviewSurface?
    @Published private(set) var awaitingComposerAccess = false

    // Only the explicit menu action can begin a request. Until access is
    // granted the saved mode stays menu-only and no placement work starts.
    enum ComposerRequest { case prompt, settings, enable, ignore }

    func requestComposer(_ trusted: () -> Bool) -> ComposerRequest {
        guard overview.mode == .menuBar, !overview.paused else { return .ignore }
        if trusted() {
            cancelComposerRequest()
            return .enable
        }
        if awaitingComposerAccess { return .settings }
        awaitingComposerAccess = true
        return .prompt
    }

    func completeComposerRequestIfReady(_ trusted: () -> Bool) -> Bool {
        guard awaitingComposerAccess, trusted() else { return false }
        cancelComposerRequest()
        return true
    }

    func cancelComposerRequest() {
        if awaitingComposerAccess { awaitingComposerAccess = false }
    }

    @Published private(set) var creditDetails = CreditDetails.idle
    @Published private(set) var creditDetailsExpanded = false

    private var creditAccount: String?
    private var prefetchID: UUID?
    private var nextPrefetch = Date.distantPast
    private var detailCount: Int?
    private var reuseUntil = Date.distantPast
    private var expiryAdjustment: (through: Date, remaining: Int)?

    func collapseCreditDetails() {
        if creditDetailsExpanded { creditDetailsExpanded = false }
    }

    func observeCreditSnapshot(_ snapshot: QuotaSnapshot, now: Date = Date()) {
        if let account = snapshot.verifiedUsageAccount {
            if let creditAccount, creditAccount != account { clearCreditDetails() }
            creditAccount = account
        }
        observeCreditCount(snapshot.reset_credits_available, now: now,
                           sampledAt: Date(timeIntervalSince1970: snapshot.fetched_at))
    }

    func clearCreditDetails() {
        creditAccount = nil
        nextPrefetch = .distantPast
        invalidateCreditRows(collapse: true)
    }

    private func invalidateCreditRows(collapse: Bool) {
        if collapse { collapseCreditDetails() }
        prefetchID = nil
        expiryAdjustment = nil
        discardCreditRows()
    }

    private func discardCreditRows() {
        detailCount = nil
        reuseUntil = .distantPast
        if let prefetchID { creditDetails = .loading(prefetchID) }
        else if creditDetails != .idle { creditDetails = .idle }
    }

    // Only a new summary may override the count adjusted for expired rows.
    // Redrawing the same snapshot must not bring expired credits back.
    func observeCreditCount(_ count: Int?, now: Date = Date(), sampledAt: Date? = nil) {
        if count == 0 { invalidateCreditRows(collapse: true); return }
        if case .loaded(let rows?) = creditDetails, !rows.isEmpty {
            var latestExpiry = Date.distantPast
            let valid = rows.filter { row in
                guard let expiry = row.expiresAt, Double(expiry) <= now.timeIntervalSince1970 else { return true }
                latestExpiry = max(latestExpiry, Date(timeIntervalSince1970: Double(expiry)))
                return false
            }
            if valid.count != rows.count {
                let remaining = max(0, (detailCount ?? rows.count) - (rows.count - valid.count))
                expiryAdjustment = (latestExpiry, remaining)
                detailCount = remaining
                creditDetails = .loaded(valid)
                if valid.isEmpty {
                    reuseUntil = min(reuseUntil, now.addingTimeInterval(60))
                    collapseCreditDetails()
                }
            }
        }
        if now >= reuseUntil {
            switch creditDetails {
            case .loaded, .failed: discardCreditRows()
            default: break
            }
        }
        if let sampledAt, let adjustment = expiryAdjustment, count != nil {
            guard sampledAt >= adjustment.through else { return }
            expiryAdjustment = nil
        }
        if let count, let previous = detailCount, count != previous {
            if prefetchID != nil {
                // A renewal keeps the old rows visible until its summary arrives.
                // Drop mismatched rows but keep the in-flight ID for the matching reply.
                discardCreditRows()
                detailCount = count
            } else if case .loading = creditDetails {
                // The detailed query publishes its new count immediately before its rows.
                detailCount = count
            } else {
                invalidateCreditRows(collapse: false)
            }
        } else if let count {
            detailCount = count
        }
    }

    var creditCount: Int? {
        if overview.resetsAvailable == 0 { return 0 }
        if let adjustment = expiryAdjustment, let sampledAt = overview.updatedAt,
           sampledAt < adjustment.through { return adjustment.remaining }
        if case .loaded(let rows?) = creditDetails, !rows.isEmpty || detailCount == 0 {
            return detailCount ?? rows.count
        }
        return overview.resetsAvailable ?? overview.lastResetCount
    }

    var canReadCredits: Bool {
        !overview.windows.isEmpty && !overview.cached && creditCount != 0
    }

    var lastKnownResets: Int? {
        overview.cached ? creditCount : nil
    }

    var hasCreditDates: Bool {
        if case .loaded(let rows?) = creditDetails { return !rows.isEmpty }
        return false
    }

    func showsCreditDates(in surface: QuotaOverviewSurface) -> Bool {
        if overview.cached { return hasCreditDates }
        switch surface {
        case .composer: return (creditCount ?? 0) > 0
        case .menuBar: return canReadCredits || (creditCount ?? 0) > 0
        case .statusWindow: return false // The full window has its own disclosure.
        }
    }

    // Only called with a live foreground reading. A closed panel has no current
    // overview, so use the feed count instead of the last displayed account.
    func prefetchCreditDetails(count: Int?, now: Date = Date(), load: (UUID) -> Void) {
        guard let count, count > 0, now >= nextPrefetch, prefetchID == nil else { return }
        observeCreditCount(nil, now: now)
        guard expiryAdjustment == nil else { return }
        switch creditDetails {
        case .idle: break
        case .loaded where hasCreditDates && reuseUntil.timeIntervalSince(now) <= 60: break
        default: return
        }
        // Renew during the final minute without replacing valid rows with a spinner.
        let id = UUID()
        prefetchID = id
        nextPrefetch = now.addingTimeInterval(540)
        detailCount = count
        if !hasCreditDates { creditDetails = .loading(id) }
        load(id)
    }

    func prepareCreditDetails(now: Date = Date(), load: (UUID) -> Void) {
        guard !overview.cached else { return }
        observeCreditCount(nil, now: now)
        let count = creditCount
        guard (count ?? 0) > 0 || ((openPopover == .menuBar || statusWindowOpen) && canReadCredits) else { return }
        switch creditDetails {
        case .loading, .loaded: return
        case .idle, .failed:
            let id = UUID()
            if let count { detailCount = count }
            creditDetails = .loading(id)
            load(id)
        }
    }

    func toggleCreditDetails(load: (UUID) -> Void) {
        guard (creditCount ?? 0) > 0 else { return }
        creditDetailsExpanded.toggle()
        if creditDetailsExpanded { prepareCreditDetails(load: load) }
    }

    func finishCreditDetails(_ id: UUID, result: CreditDetails, now: Date = Date()) {
        guard creditDetails == .loading(id) || prefetchID == id else { return }
        if prefetchID == id {
            prefetchID = nil
            observeCreditCount(nil, now: now)
            if hasCreditDates, result == .failed { return }
        }
        if case .loaded(let dates) = result {
            // Never choose arbitrary credits when the server lists more than it
            // reports available. Recheck on the same schedule as missing dates.
            if let dates, let count = detailCount, dates.count > count {
                reuseUntil = now.addingTimeInterval(60)
                creditDetails = .loaded(nil)
                return
            }
            if detailCount == nil, let dates, !dates.isEmpty { detailCount = dates.count }
            reuseUntil = now.addingTimeInterval(dates?.isEmpty == false ? 600 : 60)
        } else if result == .failed {
            reuseUntil = now.addingTimeInterval(30)
        }
        creditDetails = result
        // A credit may expire between the reader response and main-thread delivery.
        if case .loaded = result { observeCreditCount(nil, now: now) }
    }
    @Published var overview = QuotaSetupOverview(trusted: false, codexActive: false, aligned: false, obstructed: false)
    @Published var openError = false
    @Published var refreshFeedback: QuotaRefreshFeedback?
    @Published var sourceRepairMessage: String?
    @Published var repairingSource = false
    @Published var relocation: QuotaManualRelocation.Feedback?
    @Published private(set) var trends: [QuotaHistoryDisplayKey: QuotaTrend] = [:]
    private var trendAccount: String?

    func update(_ value: QuotaSetupOverview, now: Date = Date()) {
        if value.mode != .menuBar || value.paused { cancelComposerRequest() }
        // A failed detail request must not block the mounted menu after quota recovers.
        if overview.cached, !value.cached, !value.windows.isEmpty, creditDetails == .failed {
            invalidateCreditRows(collapse: false)
        }
        let changed = overview.updatedAt != value.updatedAt || overview.resetsAvailable != value.resetsAvailable
        observeCreditCount(changed ? value.resetsAvailable : nil, now: now, sampledAt: value.updatedAt)
        guard overview != value else { return }
        if overview.status != value.status { openError = false }
        overview = value
    }

    func showRefreshFeedback(_ value: QuotaRefreshFeedback?) {
        if refreshFeedback != value { refreshFeedback = value }
    }

    func showTrends(_ value: [QuotaHistoryDisplayKey: QuotaTrend], account: String? = nil) {
        trendAccount = value.isEmpty ? nil : account
        if trends != value { trends = value }
    }

    func retainTrends(for snapshot: QuotaSnapshot, now: Date) {
        guard !trends.isEmpty else { return }
        guard let account = snapshot.verifiedUsageAccount, account == trendAccount else {
            showTrends([:])
            return
        }
        let samples = QuotaUsageSample.samples(snapshot, account: account, now: now.timeIntervalSince1970)
        let previous = Dictionary(grouping: trends) { entry in
            QuotaUsageWindowID(account: account, bucket: entry.key.bucket, minutes: entry.key.minutes)
        }
        let retained: [(QuotaHistoryDisplayKey, QuotaTrend)] = samples.compactMap { sample in
            let key = QuotaHistoryDisplayKey(sample)
            let used = 100 - sample.percent
            if let current = trends[key], current.usedThisCycle == used { return (key, current) }
            guard let matches = previous[sample.window], matches.count == 1, let prior = matches.first,
                  prior.value.usedThisCycle == used,
                  QuotaUsageSample.isResetTimeAdjustment(from: prior.key.reset, to: key.reset, minutes: key.minutes)
            else { return nil }
            let trend = prior.value
            let prediction = trend.prediction.map { estimate in
                QuotaTrend.Prediction(remainingSeconds: estimate.remainingSeconds,
                                      earlyBy: max(0, key.reset - sample.observedAt - estimate.remainingSeconds))
            }
            return (key, QuotaTrend(points: trend.points, observedToday: trend.observedToday, usedThisCycle: used,
                                    resetsAt: Date(timeIntervalSince1970: key.reset), prediction: prediction))
        }
        showTrends(Dictionary(uniqueKeysWithValues: retained), account: account)
    }

    func showSourceRepair(_ message: String?, busy: Bool) {
        if sourceRepairMessage != message { sourceRepairMessage = message }
        if repairingSource != busy { repairingSource = busy }
    }
}

enum QuotaSetupAction {
    case installUpdate
    case prepareCreditDetails, toggleCreditDetails, enableComposer, cancelComposer
    case refresh, authorize, openAccessibilitySettings, openCodex, preferences, repairSource, relocate, showStatus, displayMode(QuotaDisplayMode), resume
}

enum QuotaOverviewSurface { case composer, menuBar, statusWindow }

private struct QuotaSetupView: View {
    @AppStorage(QuotaGateway.dashboardKey) private var gatewayAddress = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var presentation: QuotaSetupPresentation
    let location: QuotaOverviewSurface
    private var compact: Bool { location == .composer }
    var firstRun = false
    let action: (QuotaSetupAction) -> Void

    private var overview: QuotaSetupOverview { presentation.overview }
    private func t(_ chinese: String, _ english: String) -> String { overview.language.text(chinese, english) }
    private var lightMenu: Bool { location == .menuBar && colorScheme == .light }
    private var surface: Color {
        if lightMenu { return Color(red: 242 / 255, green: 242 / 255, blue: 247 / 255) }
        return Color(nsColor: .labelColor).opacity(compact && colorScheme == .light ? 0.028 : 0.045)
    }
    private var separator: some View {
        Divider().opacity(lightMenu && contrast == .standard ? 0.72 : 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, compact ? 12 : 20).padding(.vertical, compact ? 8 : 15)
            separator
            if location == .menuBar && presentation.showInstallTip {
                Label(t("点击菜单栏圆环查看额度。只有在输入框旁显示圆环时，才需要辅助功能权限。",
                        "Click the menu bar ring to check quota. Only the composer ring needs Accessibility access."),
                      systemImage: "menubar.rectangle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                separator
            }
            if firstRun {
                VStack(alignment: .leading, spacing: 6) {
                    Text(t("显示方式", "Show quota in")).font(.subheadline).foregroundStyle(.secondary)
                    displayModePicker.pickerStyle(.segmented).labelsHidden()
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                separator
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if location == .statusWindow, overview.status == .permission { diagnostics }
                    if overview.apiKeyBilling, let portal = QuotaGateway.dashboard(gatewayAddress), location != .statusWindow {
                        Link(t("查看网关用量 ↗", "View gateway usage ↗"), destination: portal)
                    } else if overview.apiKeyBilling, QuotaGateway.dashboard(gatewayAddress) == nil {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(t("API Key 用量", "API key usage"), systemImage: "chart.bar").font(.headline)
                            Text(t("此账号使用 API Key。公司网关的用量和余额请在网关的用量页面查看。", "This account uses an API key. For a company gateway, check its usage page for usage and balance."))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(13)
                            .background(surface, in: RoundedRectangle(cornerRadius: 11))
                    } else if overview.windows.isEmpty && !overview.apiKeyBilling { emptyState }
                    ForEach(Array(overview.windows.enumerated()), id: \.offset) { _, window in
                        quotaCard(window)
                    }
                    if !overview.windows.isEmpty {
                        resetCredits
                    }
                    if location == .statusWindow, !firstRun, let portal = QuotaGateway.dashboard(gatewayAddress) {
                        QuotaGatewayCard(dashboard: portal, language: overview.language).id(portal)
                    }
                    if location == .statusWindow, overview.status != .permission { diagnostics }
                }
                .padding(.horizontal, compact ? 10 : 20)
                .padding(.vertical, compact ? 8 : 14)
            }
            separator
            footer.padding(.horizontal, compact ? 12 : 20).padding(.vertical, compact ? 6 : 11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if location == .statusWindow { Color(nsColor: .windowBackgroundColor) }
            else if compact && colorScheme == .light { Color(nsColor: .textBackgroundColor) }
            else if lightMenu {
                // Keep the system material visible without letting a dark desktop tint the header.
                Color.white.opacity(reduceTransparency || contrast == .increased ? 1 : 0.8)
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(compact ? t("剩余额度", "Quota remaining") : t("额度概览", "Quota overview"))
                    .font(compact ? .headline : .system(size: 23, weight: .semibold))
                if !compact, let plan = overview.planTitle {
                    Text(plan).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let feedback = presentation.refreshFeedback {
                Text(feedback.title(in: overview.language))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Group {
                if lightMenu && contrast == .standard {
                    refreshButton.buttonStyle(LightMenuRefreshStyle())
                } else {
                    refreshButton
                }
            }
            .controlSize(compact ? .small : .large)
            .disabled(presentation.refreshFeedback == .refreshing)
            .accessibilityLabel(t("刷新额度", "Refresh quota"))
            .help(t("刷新额度", "Refresh quota"))
        }
    }

    private var refreshButton: some View {
        Button { action(.refresh) } label: {
            Group {
                if presentation.refreshFeedback == .refreshing, !reduceMotion {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else {
                    let feedback = presentation.refreshFeedback
                    Image(systemName: feedback?.symbol ?? "arrow.clockwise")
                        .foregroundStyle(feedback.map { Color(nsColor: $0.tint) } ?? Color.primary)
                }
            }
            .frame(width: 16, height: 16)
        }
    }

    private struct LightMenuRefreshStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            RefreshLabel(configuration: configuration)
        }

        private struct RefreshLabel: View {
            let configuration: ButtonStyleConfiguration
            private var hovering = State(initialValue: false)

            init(configuration: ButtonStyleConfiguration) {
                self.configuration = configuration
            }

            var body: some View {
                let opacity = configuration.isPressed ? 0.15 : (hovering.wrappedValue ? 0.09 : 0.05)
                configuration.label
                    .frame(width: 44, height: 28)
                    .background(Color.primary.opacity(opacity), in: Capsule())
                    .contentShape(Capsule())
                    .onHover { hovering.wrappedValue = $0 }
            }
        }
    }

    @ViewBuilder private var resetCredits: some View {
        if location == .statusWindow, !firstRun, !overview.cached, let count = presentation.creditCount, count > 0 {
            let expanded = presentation.creditDetailsExpanded
            let label = expanded ? t("收起到期时间", "Hide expiration dates") : t("查看到期时间", "Show expiration dates")
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { action(.toggleCreditDetails) }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "arrow.counterclockwise.circle").foregroundStyle(.secondary)
                        Text(t("可用重置次数", "Resets available")).fontWeight(.medium)
                        Spacer()
                        Text(verbatim: String(count))
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.1), in: Capsule())
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 13).padding(.vertical, 11).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(label)
                .accessibilityValue(t("可用 \(count) 次", "\(count) resets available"))
                .help(label)
                if expanded {
                    VStack(alignment: .leading, spacing: 6) {
                        separator
                        Text(t("到期日期", "Expiration dates")).font(.caption).foregroundStyle(.secondary)
                            .padding(.top, 3)
                        creditDates
                    }
                    .padding(.leading, 35).padding(.trailing, 14).padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
            .background(surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .task(id: presentation.statusWindowOpen && presentation.creditDetails == .idle) {
                // A mounted status row can warm its dates before the first click.
                if !Task.isCancelled, presentation.statusWindowOpen, presentation.creditDetails == .idle { action(.prepareCreditDetails) }
            }
        } else {
            let historical = presentation.lastKnownResets
            let count = presentation.creditCount
            let showDates = presentation.showsCreditDates(in: location)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(historical == nil ? t("可用重置次数", "Resets available") : t("上次可用重置次数", "Last known resets"),
                          systemImage: "arrow.counterclockwise.circle")
                    Spacer()
                    if let count {
                        Text(verbatim: t("\(count) 次", "\(count)")).monospacedDigit().fontWeight(.semibold)
                    } else if !showDates {
                        Text(overview.cached ? overview.creditRetryLabel : t("未提供", "Not provided"))
                            .foregroundStyle(.secondary)
                    }
                }
                if showDates {
                    separator
                    creditDates
                }
            }
            .padding(13).background(surface, in: RoundedRectangle(cornerRadius: 11))
            .task(id: shouldPrepareCredits && presentation.creditDetails == .idle) {
                if !Task.isCancelled, shouldPrepareCredits,
                   presentation.creditDetails == .idle { action(.prepareCreditDetails) }
            }
        }
    }

    private var shouldPrepareCredits: Bool {
        guard presentation.canReadCredits else { return false }
        if location == .statusWindow { return !firstRun && presentation.statusWindowOpen }
        return presentation.openPopover == location && presentation.showsCreditDates(in: location)
    }

    @ViewBuilder private var creditDates: some View {
        switch presentation.creditDetails {
        case .idle, .loading:
            VStack(spacing: 6) {
                ForEach(0..<min(presentation.creditCount ?? 1, 2), id: \.self) { _ in
                    HStack {
                        Capsule().frame(width: 87, height: 7)
                        Spacer()
                        Capsule().frame(width: 34, height: 7)
                    }
                    .foregroundStyle(Color.secondary.opacity(0.18)).frame(height: 19)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(t("正在读取到期时间", "Loading expiration dates"))
        case .failed:
            HStack {
                Text(t("暂时无法读取", "Dates unavailable")).foregroundStyle(.secondary)
                Spacer()
                Button(t("重试", "Retry")) { action(.prepareCreditDetails) }.buttonStyle(.link)
            }.font(.subheadline)
        case .loaded(let dates):
            if let dates, !dates.isEmpty {
                ForEach(Array(dates.enumerated()), id: \.offset) { index, credit in
                    if index > 0 { separator.accessibilityHidden(true) }
                    let now = Date()
                    let validity = credit.remainingValidityPercent(at: now)
                    let relative = credit.remainingLabel(at: now, language: overview.language)
                    VStack(alignment: .leading, spacing: 3) {
                        if let validity, let days = credit.remainingDays(at: now) {
                            progress(validity, tint: Color(nsColor: overview.appearance.resetCreditColor(remainingDays: days)))
                                .padding(.bottom, 4)
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if let expiry = credit.expiresAt {
                                let date = Date(timeIntervalSince1970: TimeInterval(expiry))
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.subheadline.weight(.medium)).monospacedDigit()
                            } else {
                                Text(t("重置券", "Reset credit")).font(.subheadline.weight(.medium))
                            }
                            Spacer(minLength: 0)
                            Text(relative).font(.caption).foregroundStyle(.secondary)
                        }
                        if location == .statusWindow, let granted = credit.grantedAt {
                            let date = Date(timeIntervalSince1970: TimeInterval(granted)).formatted(date: .abbreviated, time: .omitted)
                            Text(t("发放于 \(date)", "Granted \(date)")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(t("重置券 \(index + 1)", "Credit \(index + 1)"))
                    .accessibilityValue([
                        credit.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .shortened) },
                        relative,
                        validity.map { t("剩余有效期 \($0)%", "\($0)% of validity remaining") },
                        credit.grantedAt.map { t("发放于 ", "Granted ") + Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .omitted) }
                    ].compactMap { $0 }.joined(separator: ", "))
                }
                if dates.count < (presentation.creditCount ?? 0) {
                    Text(t("其余重置券未提供到期日期。", "No dates provided for the remaining credits."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(t("未提供到期日期", "No expiration dates provided")).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 5) {
            let title = overview.checkingAccount ? overview.readingLabel :
                (overview.quotaFailure == nil ? t("等待读取额度", "Waiting for quota") : t("暂时读不到额度", "Quota unavailable"))
            Label(title,
                  systemImage: "gauge.with.dots.needle.33percent")
                .font(.headline)
            if location != .menuBar, overview.checkingAccount {
                Text(t("正在等所选 Codex CLI 返回当前账号的读数。", "Waiting for the selected Codex CLI to return quota for its current account."))
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if location != .menuBar || QuotaDistribution.current == .direct, let detail = overview.quotaFailure {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            if overview.needsDesktopSignIn && (location != .statusWindow || overview.status != .openCodex) {
                Button(t("打开 Codex", "Open Codex")) { action(.openCodex) }
                if location != .statusWindow && presentation.openError {
                    Text(t("请从「应用程序」打开 Codex。", "Open Codex from Applications.")).font(.caption)
                }
            }
            if location != .menuBar, overview.canRepairSource {
                Button(t("重新选择额度来源…", "Choose quota source…")) { action(.repairSource) }
                    .disabled(presentation.repairingSource)
            }
            if location != .menuBar, let message = presentation.sourceRepairMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(15).background(surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func quotaCard(_ window: QuotaOverviewWindow) -> some View {
        let tint = window.quotaPercent.map { Color(nsColor: overview.appearance.progressColor(remainingPercent: $0)) }
            ?? Color.secondary
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(window.title).font(.headline)
                    if let bucket = window.bucketLabel {
                        Text(bucket).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if window.abovePace && !overview.cached {
                    Label {
                        Text(t("消耗偏快", "Above pace")).foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(Color(nsColor: .systemOrange))
                    }
                    .font(.caption.weight(.medium))
                    .help(t("剩余额度比例低于本周期剩余时间比例", "The remaining quota is below the proportion of time left in this period."))
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(window.quotaPercent.map { "\($0)%" } ?? "—")
                    .font(.system(size: 29, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(window.quotaPercent == 0 ? tint : Color.primary)
                Text(window.quotaPercent == nil && !window.resetDue ? t("剩余额度未知", "Remaining quota unknown") : t("剩余额度", "Quota remaining"))
                    .font(.subheadline).foregroundStyle(.secondary)
                Spacer()
            }
            progress(window.quotaPercent, tint: tint)
            if let time = window.remainingTimePercent {
                HStack {
                    Label(t("周期剩余时间", "Time remaining"), systemImage: "clock")
                    Spacer()
                    Text("\(time)%").monospacedDigit()
                }
                .font(.subheadline).foregroundStyle(.secondary)
                progress(time, tint: Color(nsColor: .systemBlue))
            }
            HStack {
                Text(window.timeUntilReset)
                Spacer()
                if let date = window.resetDate {
                    Label {
                        Text(date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                            .monospacedDigit()
                    } icon: {
                        Image(systemName: "calendar")
                    }
                    .help(t("重置时间", "Reset time"))
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let budget = window.dailyBudget, !overview.cached {
                separator
                Label(budget.title(in: overview.language), systemImage: "calendar.badge.clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if location == .statusWindow, overview.historyEnabled, !overview.cached, !window.resetDue, let key = window.historyKey {
                separator
                QuotaTrendView(trend: presentation.trends[key], language: overview.language)
            }
        }
        .padding(14)
        .background(surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func progress(_ value: Int?, tint: Color) -> some View {
        GeometryReader { proxy in
            Capsule().fill(Color(nsColor: .separatorColor).opacity(0.35))
                .overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: proxy.size.width * CGFloat(value ?? 0) / 100)
                }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(t("圆环状态", "Indicator status")).font(.headline)
            statusRow(t("组件", "Component"), value: t("已启动", "Running"), healthy: true)
            statusRow(t("辅助功能", "Accessibility"), value: overview.paused ? t("定位已暂停", "Paused") :
                        (overview.mode.showsComposer ? (overview.trusted ? t("已授权", "Allowed") : t("待授权", "Needs permission")) : t("无需授权", "Optional")),
                      healthy: overview.trusted && overview.mode.showsComposer)
            statusRow(t("主会话定位", "Composer position"), value: overview.placementLabel, healthy: overview.aligned)
            statusRow(t("额度读取", "Quota reading"), value: overview.readingLabel,
                      healthy: overview.apiKeyBilling || (overview.hasUsableQuota && !overview.cached))
            if let source = overview.quotaSource {
                statusRow(t("额度来源", "Quota source"), value: source, healthy: false)
                    .help(t("此项标注读取额度的 CLI。CLI 登录状态可能与 Codex App 不同。", "This identifies the CLI used to read quota. Its sign-in may differ from the Codex app."))
            }
            if presentation.openError {
                Text(t("无法打开 Codex。请从「应用程序」打开 Codex 桌面版。", "Could not open Codex. Open the desktop app from Applications.")).font(.caption).foregroundStyle(.secondary)
            } else if [.permission, .openCodex, .findingComposer, .blocked, .menuBarOnly, .paused].contains(overview.status) {
                Text(overview.status.message(in: overview.language)).font(.caption).foregroundStyle(.secondary)
            }
            if overview.cached, let detail = overview.quotaFailure {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            if overview.status == .permission {
                HStack {
                    Button(t("启用辅助功能…", "Enable Accessibility…")) { action(.authorize) }
                    if !firstRun { Button(t("仅菜单栏", "Menu bar only")) { action(.displayMode(.menuBar)) } }
                }
                Button(t("打开系统设置…", "Open System Settings…")) { action(.openAccessibilitySettings) }
                    .buttonStyle(.link)
            } else if overview.status == .openCodex {
                Button(t("打开 Codex", "Open Codex")) { action(.openCodex) }
            }
            if overview.paused { Button(t("恢复输入框圆环", "Resume composer indicator")) { action(.resume) } }
            if overview.canRelocate {
                Button(presentation.relocation == .checking ? t("正在定位…", "Finding composer…") : t("重新定位", "Locate composer")) { action(.relocate) }
                    .disabled(presentation.relocation == .checking)
            }
            if let feedback = presentation.relocation, overview.mode.showsComposer {
                Text(feedback.title(in: overview.language)).font(.caption).foregroundStyle(.secondary)
            }
            if overview.quotaFailure != nil, !overview.canRepairSource, !overview.apiKeyBilling {
                Button(t("重试读取额度", "Retry quota request")) { action(.refresh) }
                    .disabled(presentation.refreshFeedback == .refreshing)
            }
            if let retry = overview.retryAt {
                Label {
                    Text(t("预计重试 ", "Next retry around ") + retry.formatted(.dateTime.hour().minute().second()))
                } icon: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func statusRow(_ label: String, value: String, healthy: Bool) -> some View {
        HStack {
            Text(label)
            Spacer()
            Label(value, systemImage: healthy ? "checkmark.circle.fill" : "circle.dotted")
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.multicolor)
        }
        .font(.subheadline)
    }

    private var displayModePicker: some View {
        Picker(t("显示方式", "Show quota in"), selection: Binding(get: { overview.mode }, set: { action(.displayMode($0)) })) {
            ForEach(QuotaDisplayMode.allCases, id: \.self) { mode in
                Text(mode.title(in: overview.language)).tag(mode)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            let waiting = location == .menuBar && presentation.awaitingComposerAccess
            if waiting {
                Label(t("等待辅助功能授权", "Access needed"), systemImage: "accessibility")
                    .font(.caption).foregroundStyle(.secondary)
                    .help(QuotaSetupStatus.permission.message(in: overview.language))
            } else if !firstRun, presentation.installingUpdate {
                Label(t("正在更新…", "Updating…"), systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !firstRun, let version = presentation.readyUpdate {
                Button(t("立即更新", "Update Now")) { action(.installUpdate) }
                    .controlSize(.small).buttonStyle(.borderedProminent).fixedSize()
                    .help(t("更新到 \(version) 并重启额度圆环", "Update to \(version) and restart the indicator"))
            } else if let time = overview.updatedAt {
                let prefix = overview.cached ? t("上次成功", "Last successful read") : t("更新于", "Updated")
                Text("\(prefix) \(time.formatted(.dateTime.hour().minute().second()))")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 0)
            if location == .statusWindow {
                if !firstRun {
                    Button { presentation.choosingDisplayMode.toggle() } label: {
                        HStack(spacing: 6) {
                            Text(overview.mode.title(in: overview.language))
                            Image(systemName: "chevron.up").font(.caption2)
                        }
                    }
                    .controlSize(.small).fixedSize()
                    .help(t("显示方式", "Show quota in"))
                    .popover(isPresented: $presentation.choosingDisplayMode, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(QuotaDisplayMode.allCases, id: \.self) { mode in
                                Button {
                                    presentation.choosingDisplayMode = false
                                    if mode != overview.mode { action(.displayMode(mode)) }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                            .opacity(overview.mode == mode ? 1 : 0)
                                            .accessibilityHidden(true)
                                        Text(mode.title(in: overview.language))
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 8).frame(height: 29)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(overview.mode == mode ? .isSelected : [])
                            }
                        }
                        .padding(7).fixedSize()
                        .onExitCommand { presentation.choosingDisplayMode = false }
                    }
                }
                Button { action(.preferences) } label: {
                    Image(systemName: "gearshape").frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(t("偏好设置", "Settings"))
                .help(t("偏好设置", "Settings"))
            } else {
                if waiting {
                    Button(t("取消", "Cancel")) { action(.cancelComposer) }
                        .font(.caption).buttonStyle(.borderless)
                    Button(t("前往设置", "Open Settings")) { action(.enableComposer) }
                        .controlSize(.small).buttonStyle(.borderedProminent)
                } else if location == .menuBar, overview.mode == .menuBar, !overview.paused,
                          QuotaDistribution.current == .direct {
                    Button(t("也在输入框旁显示…", "Show in Composer…")) { action(.enableComposer) }
                        .font(.caption).controlSize(.small)
                        .help(t("需要辅助功能权限来定位主输入框。授权后切回 Codex 即可。", "Uses Accessibility to locate the main composer. Return to Codex after granting access."))
                }
                Button(t("显示状态", "Show Status")) { action(.showStatus) }
                    .font(.caption).foregroundStyle(.secondary)
                    .controlSize(waiting ? .small : .regular)
            }
        }
    }
}

final class QuotaClosableWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if isKeyWindow, attachedSheet == nil, event.type == .keyDown, modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class QuotaSetupWindow: NSWindowController, NSWindowDelegate {
    private let presentation: QuotaSetupPresentation
    private var layoutWindowCount: Int?
    var onClose: (() -> Void)?

    init(presentation: QuotaSetupPresentation, firstRun: Bool = false, action: @escaping (QuotaSetupAction) -> Void) {
        self.presentation = presentation
        let window = QuotaClosableWindow(contentRect: NSRect(x: 0, y: 0, width: 432, height: 350),
                                       styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = presentation.overview.language.text("圆环显示状态", "Indicator status")
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: window)
        window.delegate = self
        let host = NSHostingController(rootView: QuotaSetupView(presentation: presentation, location: .statusWindow, firstRun: firstRun, action: action))
        host.sizingOptions = []
        window.contentViewController = host
    }

    required init?(coder: NSCoder) { nil }

    func layout(for overview: QuotaSetupOverview, on screen: NSScreen?) {
        guard let window else { return }
        window.title = overview.language.text("圆环显示状态", "Indicator status")
        guard layoutWindowCount != overview.windows.count else { return }
        layoutWindowCount = overview.windows.count
        let bounds = (window.isVisible ? window.screen : screen ?? NSScreen.main)?.visibleFrame
        let desiredHeight = overview.windows.isEmpty ? 430 : min(700, 390 + 158 * overview.windows.count)
        let height = min(CGFloat(desiredHeight), max(240, (bounds?.height ?? 740) - 56))
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        window.setContentSize(NSSize(width: 432, height: height))
        if let bounds {
            let x = window.isVisible ? topLeft.x : bounds.midX - window.frame.width / 2
            let y = window.isVisible ? topLeft.y : bounds.maxY - 26
            window.setFrameTopLeftPoint(NSPoint(
                x: min(max(bounds.minX, x), bounds.maxX - window.frame.width),
                y: min(max(bounds.minY + window.frame.height, y), bounds.maxY)
            ))
        }
    }

    override func showWindow(_ sender: Any?) {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window?.makeKeyAndOrderFront(sender)
        presentation.statusWindowOpen = true
    }

    func windowWillClose(_ notification: Notification) {
        presentation.choosingDisplayMode = false
        presentation.statusWindowOpen = false
        onClose?()
    }
}

private final class QuotaOverviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class QuotaOverviewPopover: NSObject {
    private let panel = QuotaOverviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                           backing: .buffered, defer: true)
    private let presentation: QuotaSetupPresentation
    private let action: (QuotaSetupAction) -> Void
    private var location: QuotaOverviewSurface?
    private var previousButtonFeedback: NSCell.StyleMask = []
    private weak var anchor: NSView? {
        didSet {
            guard oldValue !== anchor else { return }
            if let oldButton = oldValue as? NSStatusBarButton {
                oldButton.highlight(false)
                oldButton.state = .off
                (oldButton.cell as? NSButtonCell)?.showsStateBy = previousButtonFeedback
            }
            if let button = anchor as? NSStatusBarButton {
                // Mouse-up clears the momentary highlight. Let AppKit draw the
                // selected background from the button state for the whole visit.
                if let cell = button.cell as? NSButtonCell {
                    previousButtonFeedback = cell.showsStateBy
                    cell.showsStateBy.insert(.changeBackgroundCellMask)
                }
                button.state = .on
                button.highlight(true)
            }
        }
    }
    private weak var previousKeyWindow: NSWindow?
    private var prefersAbove = false
    private var windowCount = 0
    private var clickMonitors: [Any] = []
    private static let transitionKey = "quota.menu.transition"
    private var closingID: UUID?
    private var menuOrigin = CGPoint.zero
    var isShown: Bool { anchor != nil && panel.isVisible }
    var anchorView: NSView? { anchor }

    func closeIfShown(relativeTo view: NSView) -> Bool {
        guard isShown, anchor === view else { return false }
        dismissFromInput()
        return true
    }

    init(presentation: QuotaSetupPresentation, action: @escaping (QuotaSetupAction) -> Void) {
        self.presentation = presentation
        self.action = action
        super.init()
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    private func setContent(for surface: QuotaOverviewSurface) {
        guard location != surface else { return }
        location = surface
        let shape = RoundedRectangle(cornerRadius: 14)
        let content = QuotaSetupView(presentation: presentation, location: surface, action: action)
            .background(.regularMaterial, in: shape)
            .clipShape(shape)
            .onExitCommand { [weak self] in self?.dismissFromInput() }
        let host = NSHostingController(rootView: content)
        host.sizingOptions = []
        if surface == .menuBar { host.view.wantsLayer = true }
        panel.contentViewController = host
    }

    // Build the first SwiftUI hierarchy offscreen, without setting the anchor,
    // activating the window, or enabling the menu's credit-detail task.
    func prepareMenu(for button: NSStatusBarButton) {
        guard location == nil, button.window != nil else { return }
        setContent(for: .menuBar)
        layout(windowCount: presentation.overview.windows.count, relativeTo: button)
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    func show(relativeTo view: NSView, preferredEdge: NSRectEdge, windowCount: Int) {
        guard let window = view.window else { return }
        if view is NSStatusBarButton, window.screen == nil { return }
        let opening = !isShown
        let wasVisible = panel.isVisible
        let surface: QuotaOverviewSurface = view is NSStatusBarButton ? .menuBar : .composer
        let switchingSurface = location != surface
        if opening && !wasVisible { previousKeyWindow = NSApp.keyWindow }
        if opening || anchor?.window !== window { observeAnchor(window) }
        anchor = view
        presentation.openPopover = surface
        setContent(for: surface)
        prefersAbove = (preferredEdge == .maxY) != view.isFlipped
        layout(windowCount: windowCount)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let reveal = surface == .menuBar && !reduceMotion && (opening || switchingSurface)
        if opening || switchingSurface {
            closingID = nil
            panel.animationBehavior = surface == .menuBar || reduceMotion ? .none : .utilityWindow
            panel.ignoresMouseEvents = false
            if !reveal { panel.contentView?.layer?.removeAnimation(forKey: Self.transitionKey) }
        }
        // Ordering a new hosting view can take several frames. Only start its
        // clock once the window is ready. Never blank an interrupted close.
        if reveal && !wasVisible { panel.alphaValue = 0 }
        if opening {
            panel.orderFrontRegardless()
            panel.makeKey()
            observeDismissal()
        }
        if reveal && anchor === view {
            animateMenu(opening: true)
        }
        if reveal && !wasVisible { panel.alphaValue = 1 }
    }

    // Animate the hosted surface, keeping window geometry and hit targets fixed.
    // Replacing the keyed animation lets a second press reverse it mid-flight.
    private func animateMenu(opening: Bool) {
        guard let layer = panel.contentView?.layer else {
            if !opening { finishClosing() }
            return
        }
        let current = layer.animation(forKey: Self.transitionKey) == nil ? nil : layer.presentation()
        let from = current?.opacity ?? (opening ? 0 : 1)
        let to: Float = opening ? 1 : 0
        let shrink: CGFloat = 0.024
        let compactScale = 1 - shrink
        let startScale = current?.transform.m11 ?? (opening ? compactScale : 1)
        let endScale: CGFloat = opening ? 1 : compactScale
        // Once the opacity has settled, a reversal can still have travel left.
        let remaining = max(CGFloat(abs(to - from)), abs(endScale - startScale) / shrink)
        guard remaining > 0.01 else {
            layer.removeAnimation(forKey: Self.transitionKey)
            if !opening { finishClosing() }
            return
        }

        // AppKit owns the backing layer's anchor point. Translate the scale
        // around the actual button, including when the panel hugs a screen edge.
        let pivotY = layer.superlayer?.isGeometryFlipped == true ? layer.bounds.height - menuOrigin.y : menuOrigin.y
        var compact = CATransform3DMakeScale(compactScale, compactScale, 1)
        compact.m41 = shrink * (menuOrigin.x - layer.position.x)
        compact.m42 = shrink * (pivotY - layer.position.y)
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: current?.transform ?? (opening ? compact : CATransform3DIdentity))
        scale.toValue = NSValue(caTransform3D: opening ? CATransform3DIdentity : compact)
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = from
        opacity.toValue = to
        let animation = CAAnimationGroup()
        // Pin the local start time so attaching the panel to the render server
        // cannot restart a transition already sampled by a second press.
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil)
        // Readable text first, then a soft stop. On exit start fading immediately
        // and let most of the contraction happen when the text is already dim.
        let travel = Double(min(1, remaining)).squareRoot()
        scale.duration = (opening ? 0.195 : 0.095) * travel
        scale.timingFunction = opening ? CAMediaTimingFunction(controlPoints: 0.20, 0.70, 0.25, 1)
                                       : CAMediaTimingFunction(controlPoints: 0.40, 0, 0.75, 0.55)
        opacity.duration = (opening ? 0.095 : 0.090) * travel
        opacity.timingFunction = opening ? CAMediaTimingFunction(controlPoints: 0.20, 0.46, 0.32, 1)
                                         : CAMediaTimingFunction(controlPoints: 0.22, 0.27, 0.54, 1)
        opacity.fillMode = .forwards
        animation.duration = scale.duration
        animation.animations = [scale, opacity]
        CATransaction.begin()
        if !opening {
            let id = UUID()
            closingID = id
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.closingID == id else { return }
                self.finishClosing()
            }
        }
        layer.add(animation, forKey: Self.transitionKey)
        CATransaction.commit()
    }

    func layout(windowCount: Int) {
        guard let anchor else { return }
        layout(windowCount: windowCount, relativeTo: anchor)
    }

    private func layout(windowCount: Int, relativeTo anchor: NSView) {
        self.windowCount = windowCount
        guard let location, let window = anchor.window,
              let screen = window.screen ?? (location == .composer ? NSScreen.main : nil) else { return }
        let target = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let gap: CGFloat = 8
        let composer = location == .composer
        let idealHeight = windowCount == 0 ? (composer ? 192 : 220)
            : (composer ? 144 : 200) + 198 * min(2, windowCount)
        let creditHeight = windowCount > 0 && presentation.showsCreditDates(in: location)
            ? (composer ? 52 : 44) * min(2, presentation.creditCount ?? 2) : 0
        let width = min(composer ? 352 : 420, bounds.width)
        let tipHeight = !composer && presentation.showInstallTip ? 54 : 0
        let height = min(CGFloat(idealHeight + creditHeight + tipHeight), bounds.height)
        let x = min(max(bounds.minX, target.midX - width / 2), bounds.maxX - width)
        let y: CGFloat
        if composer {
            let above = bounds.maxY - target.maxY - gap
            let below = target.minY - bounds.minY - gap
            let preferred = prefersAbove ? above : below
            let other = prefersAbove ? below : above
            let useAbove = preferred >= height || preferred >= other ? prefersAbove : !prefersAbove
            y = useAbove ? target.maxY + gap : target.minY - gap - height
        } else {
            // A new status item slides vertically into its slot. Use the stable
            // menu bar edge, falling back to the button for auto-hidden bars.
            let reserved = bounds.maxY + gap < screen.frame.maxY
            y = (reserved ? bounds.maxY : target.minY - gap) - height
            menuOrigin = CGPoint(x: target.midX - x, y: height)
        }
        let frame = NSRect(x: x, y: min(max(bounds.minY, y), bounds.maxY - height), width: width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: isShown) }
    }

    private func observeAnchor(_ window: NSWindow) {
        let center = NotificationCenter.default
        center.removeObserver(self)
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(anchorChanged(_:)), name: name, object: window)
        }
    }

    @objc private func anchorChanged(_ notification: Notification) {
        if notification.name == NSWindow.willCloseNotification || anchor?.window?.isVisible != true { close() }
        else { layout(windowCount: windowCount) }
    }

    private func observeDismissal() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let outside = NSEvent.addGlobalMonitorForEvents(matching: buttons, handler: { [weak self] event in
            guard let self else { return }
            let point = event.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
            self.dismissForClick(event.type, at: point, in: nil)
        }) {
            clickMonitors.append(outside)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: buttons.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                let targetsPanel = event.window === self.panel || (event.window == nil && NSApp.keyWindow === self.panel)
                guard event.keyCode == 53, targetsPanel else { return event }
                self.dismissFromInput()
                return nil
            }
            let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
            self.dismissForClick(event.type, at: point, in: event.window)
            return event
        }) {
            clickMonitors.append(local)
        }
    }

    // A menu bar click can arrive through the system's window before the
    // status item's action. Leave that click to the button to toggle exactly once.
    func dismissForClick(_ type: NSEvent.EventType, at screenPoint: NSPoint, in eventWindow: NSWindow?) {
        if eventWindow === panel { return }
        if type == .leftMouseDown, let anchor, let window = anchor.window,
           eventWindow === window || anchor is NSStatusBarButton,
           window.convertToScreen(anchor.convert(anchor.bounds, to: nil)).contains(screenPoint) { return }
        dismissFromInput()
    }

    @objc private func foregroundChanged(_ notification: Notification) {
        // Our own activation can arrive after the startup overview is on screen.
        if let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           application.processIdentifier == getpid() {
            return
        }
        dismissFromInput()
    }

    private func dismissFromInput() { dismiss(animate: location == .menuBar) }
    func close() { dismiss(animate: false) }

    private func dismiss(animate: Bool) {
        guard panel.isVisible || anchor != nil || !clickMonitors.isEmpty else { return }
        if animate && closingID != nil { return }
        for monitor in clickMonitors { NSEvent.removeMonitor(monitor) }
        clickMonitors.removeAll()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        presentation.openPopover = nil
        anchor = nil
        if animate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.ignoresMouseEvents = true
            animateMenu(opening: false)
        } else {
            finishClosing()
        }
    }

    private func finishClosing() {
        closingID = nil
        let previous = previousKeyWindow
        previousKeyWindow = nil
        panel.orderOut(nil)
        panel.contentView?.layer?.removeAnimation(forKey: Self.transitionKey)
        if presentation.showInstallTip { presentation.showInstallTip = false }
        if NSApp.isActive, NSApp.keyWindow == nil, let previous, previous.isVisible, previous.canBecomeKey {
            previous.makeKey()
        }
    }
}
