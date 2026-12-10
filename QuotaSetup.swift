import AppKit
import SwiftUI

enum QuotaDisplayMode: String, CaseIterable {
    case composer, both, menuBar

    static let preferenceKey = "quotaDisplayMode"
    static func load(from defaults: UserDefaults) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .composer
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

    static func presentation(arguments: [String], defaults: UserDefaults, preview: Bool,
                             automaticLaunch: Bool) -> Presentation {
        if preview { return .silent }
        if arguments.contains("--show-setup") { return .status }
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
    let quotaFailure: String?
    let retryAt: Date?
    let checkingAccount: Bool
    let canRepairSource: Bool
    let mode: QuotaDisplayMode
    let paused: Bool
    let appearance: QuotaAppearance
    let language: QuotaLanguage
    let quotaSource: String?
    let historyEnabled: Bool

    init(trusted: Bool, codexActive: Bool, aligned: Bool, obstructed: Bool,
         snapshot: QuotaSnapshot? = nil, cached: Bool = false, quotaFailure: String? = nil, canRepairSource: Bool = false,
         appearance: QuotaAppearance = .standard, mode: QuotaDisplayMode = .composer, now: Date = Date(),
         retryAt: Date? = nil, paused: Bool = false, language: QuotaLanguage = .chinese, quotaSource: String? = nil,
         historyEnabled: Bool = false, checkingAccount: Bool = false) {
        self.trusted = trusted
        self.codexActive = codexActive
        placement = QuotaLaunchStatus.Placement(showsComposer: mode.showsComposer, paused: paused,
                                                trusted: trusted, codexActive: codexActive,
                                                confirmedVisible: aligned, obstructed: obstructed)
        self.cached = cached
        self.quotaFailure = quotaFailure
        self.retryAt = retryAt
        self.checkingAccount = checkingAccount
        self.canRepairSource = canRepairSource
        self.mode = mode
        self.paused = paused
        self.appearance = appearance
        self.language = language
        self.quotaSource = quotaSource
        self.historyEnabled = historyEnabled
        windows = snapshot?.windows.map { QuotaOverviewWindow($0, now: now, language: language) } ?? []
        updatedAt = snapshot.map { Date(timeIntervalSince1970: $0.fetched_at) }
        resetsAvailable = cached ? nil : snapshot?.reset_credits_available
        planTitle = snapshot?.plan_type.flatMap { Self.planNames[$0.lowercased()] }.map { "ChatGPT " + $0 }
        status = QuotaSetupStatus(placement: placement,
                                  hasQuota: windows.contains { $0.quotaPercent != nil },
                                  quotaUnavailable: quotaFailure != nil)
    }

    var aligned: Bool { placement == .aligned }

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
    case attention(String)

    var title: String { title(in: .chinese) }

    func title(in language: QuotaLanguage) -> String {
        switch self {
        case .refreshing: return language.text("刷新中…", "Refreshing…")
        case .updated: return language.text("已刷新", "Refreshed")
        case .cooldown: return language.text("请稍后刷新", "Try again shortly")
        case .attention(let message): return message
        }
    }

    var symbol: String {
        switch self {
        case .refreshing: return "arrow.clockwise"
        case .updated: return "checkmark"
        case .cooldown: return "clock"
        case .attention: return "exclamationmark.circle"
        }
    }

    var tint: NSColor {
        switch self {
        case .refreshing: return .controlAccentColor
        case .updated: return .systemGreen
        case .cooldown: return .secondaryLabelColor
        case .attention: return .systemOrange
        }
    }
}

final class QuotaSetupPresentation: ObservableObject {
    @Published var overview = QuotaSetupOverview(trusted: false, codexActive: false, aligned: false, obstructed: false)
    @Published var openError = false
    @Published var refreshFeedback: QuotaRefreshFeedback?
    @Published var sourceRepairMessage: String?
    @Published var repairingSource = false
    @Published var relocation: QuotaManualRelocation.Feedback?
    @Published private(set) var trends: [QuotaHistoryDisplayKey: QuotaTrend] = [:]
    private var trendAccount: String?

    func update(_ value: QuotaSetupOverview) {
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
    case refresh, authorize, openAccessibilitySettings, openCodex, preferences, repairSource, relocate, showStatus, displayMode(QuotaDisplayMode), resume
}

private struct QuotaSetupView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var presentation: QuotaSetupPresentation
    let compact: Bool
    var firstRun = false
    let action: (QuotaSetupAction) -> Void

    private var overview: QuotaSetupOverview { presentation.overview }
    private func t(_ chinese: String, _ english: String) -> String { overview.language.text(chinese, english) }
    private var surface: Color { Color(nsColor: .labelColor).opacity(0.045) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 20).padding(.vertical, 15)
            Divider()
            if firstRun {
                VStack(alignment: .leading, spacing: 6) {
                    Text(t("显示方式", "Show quota in")).font(.subheadline).foregroundStyle(.secondary)
                    displayModePicker.pickerStyle(.segmented).labelsHidden()
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if overview.status == .permission { diagnostics }
                    if overview.windows.isEmpty { emptyState }
                    ForEach(Array(overview.windows.enumerated()), id: \.offset) { _, window in
                        quotaCard(window)
                    }
                    if let count = overview.resetsAvailable {
                        HStack {
                            Label(t("可用重置次数", "Resets available"), systemImage: "arrow.counterclockwise.circle")
                            Spacer()
                            Text(verbatim: t("\(count) 次", "\(count)")).monospacedDigit().fontWeight(.semibold)
                        }
                        .padding(13).background(surface, in: RoundedRectangle(cornerRadius: 11))
                    }
                    if overview.status != .permission { diagnostics }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(compact ? Color.clear : Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(t("额度概览", "Quota overview")).font(.system(size: 23, weight: .semibold))
                if let plan = overview.planTitle {
                    Text(plan).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let feedback = presentation.refreshFeedback {
                Text(feedback.title(in: overview.language))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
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
            .controlSize(.large)
            .disabled(presentation.refreshFeedback == .refreshing)
            .accessibilityLabel(t("刷新额度", "Refresh quota"))
            .help(t("刷新额度", "Refresh quota"))
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 5) {
            let title = overview.checkingAccount ? overview.readingLabel :
                (overview.quotaFailure == nil ? t("等待读取额度", "Waiting for quota") : t("暂时读不到额度", "Quota unavailable"))
            Label(title,
                  systemImage: "gauge.with.dots.needle.33percent")
                .font(.headline)
            if overview.checkingAccount {
                Text(t("正在等所选 Codex CLI 返回当前账号的读数。", "Waiting for the selected Codex CLI to return quota for its current account."))
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if let detail = overview.quotaFailure {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            if overview.canRepairSource {
                Button(t("重新选择额度来源…", "Choose quota source…")) { action(.repairSource) }
                    .disabled(presentation.repairingSource)
            }
            if let message = presentation.sourceRepairMessage {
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
                Divider()
                Label(budget.title(in: overview.language), systemImage: "calendar.badge.clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if overview.historyEnabled, !overview.cached, !window.resetDue, let key = window.historyKey {
                Divider()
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
                      healthy: overview.hasUsableQuota && !overview.cached)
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
            if overview.quotaFailure != nil, !overview.canRepairSource {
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
        VStack(alignment: .leading, spacing: 8) {
            if !compact && !firstRun {
                displayModePicker.pickerStyle(.menu)
            }
            HStack {
                if let time = overview.updatedAt {
                    let prefix = overview.cached ? t("上次成功", "Last successful read") : t("更新于", "Updated")
                    Text("\(prefix) \(time.formatted(.dateTime.hour().minute().second()))").monospacedDigit()
                }
                Spacer()
                if compact {
                    Button(t("显示状态…", "Show status…")) { action(.showStatus) }
                } else {
                    Button(t("偏好设置…", "Settings…")) { action(.preferences) }
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

final class QuotaSetupWindow: NSWindowController, NSWindowDelegate {
    private var layoutWindowCount: Int?
    var onClose: (() -> Void)?

    init(presentation: QuotaSetupPresentation, firstRun: Bool = false, action: @escaping (QuotaSetupAction) -> Void) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 432, height: 350),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = presentation.overview.language.text("圆环显示状态", "Indicator status")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: panel)
        panel.delegate = self
        let host = NSHostingController(rootView: QuotaSetupView(presentation: presentation, compact: false, firstRun: firstRun, action: action))
        host.sizingOptions = []
        panel.contentViewController = host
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

    func windowWillClose(_ notification: Notification) { onClose?() }
}

private final class QuotaOverviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class QuotaOverviewPopover: NSObject {
    private let panel = QuotaOverviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                           backing: .buffered, defer: true)
    private weak var anchor: NSView?
    private weak var previousKeyWindow: NSWindow?
    private var prefersAbove = false
    private var windowCount = 0
    private var clickMonitors: [Any] = []
    var isShown: Bool { panel.isVisible }
    var anchorView: NSView? { anchor }

    init(presentation: QuotaSetupPresentation, action: @escaping (QuotaSetupAction) -> Void) {
        super.init()
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let shape = RoundedRectangle(cornerRadius: 14)
        let content = QuotaSetupView(presentation: presentation, compact: true, action: action)
            .background(.regularMaterial, in: shape)
            .clipShape(shape)
            .onExitCommand { [weak self] in self?.close() }
        let host = NSHostingController(rootView: content)
        host.sizingOptions = []
        panel.contentViewController = host
    }

    func show(relativeTo view: NSView, preferredEdge: NSRectEdge, windowCount: Int) {
        guard let window = view.window else { return }
        let opening = !isShown
        if opening { previousKeyWindow = NSApp.keyWindow }
        if opening || anchor?.window !== window { observeAnchor(window) }
        anchor = view
        prefersAbove = (preferredEdge == .maxY) != view.isFlipped
        layout(windowCount: windowCount)
        if opening {
            panel.animationBehavior = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .none : .utilityWindow
            panel.orderFrontRegardless()
            panel.makeKey()
            observeDismissal()
        }
    }

    func layout(windowCount: Int) {
        self.windowCount = windowCount
        guard let anchor, let window = anchor.window, let screen = window.screen ?? NSScreen.main else { return }
        let target = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let gap: CGFloat = 8
        let idealHeight = windowCount == 0 ? 360 : min(565, 285 + 145 * windowCount)
        let width = min(350, bounds.width)
        let height = min(CGFloat(idealHeight), bounds.height)
        let above = bounds.maxY - target.maxY - gap
        let below = target.minY - bounds.minY - gap
        let preferred = prefersAbove ? above : below
        let other = prefersAbove ? below : above
        let useAbove = preferred >= height || preferred >= other ? prefersAbove : !prefersAbove
        let x = min(max(bounds.minX, target.midX - width / 2), bounds.maxX - width)
        let y = useAbove ? target.maxY + gap : target.minY - gap - height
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
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let outside = NSEvent.addGlobalMonitorForEvents(matching: buttons, handler: { [weak self] _ in self?.close() }) {
            clickMonitors.append(outside)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: buttons.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                let targetsPanel = event.window === self.panel || (event.window == nil && NSApp.keyWindow === self.panel)
                guard event.keyCode == 53, targetsPanel else { return event }
                self.close()
                return nil
            }
            guard event.window !== self.panel else { return event }
            if let anchor = self.anchor, let window = event.window, window === anchor.window,
               anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) { return event }
            self.close()
            return event
        }) {
            clickMonitors.append(local)
        }
    }

    @objc private func foregroundChanged() { close() }

    func close() {
        guard isShown || anchor != nil || !clickMonitors.isEmpty else { return }
        for monitor in clickMonitors { NSEvent.removeMonitor(monitor) }
        clickMonitors.removeAll()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        anchor = nil
        let previous = previousKeyWindow
        previousKeyWindow = nil
        panel.orderOut(nil)
        if NSApp.isActive, NSApp.keyWindow == nil, let previous, previous.isVisible, previous.canBecomeKey {
            previous.makeKey()
        }
    }
}
