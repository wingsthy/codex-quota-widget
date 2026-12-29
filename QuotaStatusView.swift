import SwiftUI

extension QuotaLanguage {
    var statusLocale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .chinese: return Locale(identifier: "zh_CN")
        case .english: return Locale(identifier: "en_US")
        }
    }
}

/// Only the independent Show Status window uses these pages. The small
/// popovers and the first-run picker keep their own layout and actions.
extension QuotaSetupView {
    var statusPanel: some View {
        VStack(spacing: 0) {
            statusHeader
                .padding(.horizontal, 18).frame(minHeight: 46)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch presentation.statusPage {
                    case .home: statusHome
                    case .analysis: analysisPage
                    case .credits: creditPage
                    case .diagnostics:
                        diagnostics
                        displayModePicker
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14).statusCard()
                    }
                }
                .padding(.horizontal, 17)
                .padding(.vertical, 4).padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .id(presentation.statusPage)
            if presentation.statusPage == .home {
                Divider()
                statusFooter
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor).overlay(Color.black.opacity(0.035)))
        .environment(\.locale, overview.language.statusLocale)
        .task(id: shouldPrepareCredits && presentation.creditDetails == .idle) {
            // One task on the stable root. Navigating back does not start another read.
            if !Task.isCancelled, shouldPrepareCredits, presentation.creditDetails == .idle {
                action(.prepareCreditDetails)
            }
        }
    }

    @ViewBuilder private var statusHeader: some View {
        if presentation.statusPage == .home {
            HStack(spacing: 6) {
                Text(overview.planTitle ?? t("Codex 额度", "Codex Quota")).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                if let feedback = presentation.refreshFeedback {
                    Text(feedback.title(in: overview.language))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).help(feedback.title(in: overview.language))
                } else if let time = overview.updatedAt {
                    let prefix = overview.cached ? t("上次成功", "Last successful read") : t("更新于", "Updated")
                    Text("\(prefix) \(time.formatted(.dateTime.hour().minute()))")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .help(time.formatted(date: .abbreviated, time: .standard))
                }
                refreshButton
                    .disabled(presentation.refreshFeedback == .refreshing)
                    .accessibilityLabel(t("刷新额度", "Refresh quota"))
                    .help(t("刷新额度", "Refresh quota"))
                Button { action(.preferences) } label: {
                    Image(systemName: "gearshape").frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(t("偏好设置", "Settings"))
                .help(t("偏好设置", "Settings"))
            }
            .buttonStyle(.borderless)
        } else {
            ZStack(alignment: .leading) {
                Text(pageTitle).font(.headline).frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                Button { presentation.statusPage = .home } label: {
                    Label(t("返回", "Back"), systemImage: "chevron.left")
                }
                .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
                .keyboardShortcut(.cancelAction)
                if presentation.statusPage == .diagnostics {
                    Button { action(.diagnostics) } label: {
                        Label(t("诊断", "Diagnostics"), systemImage: "waveform.path.ecg").font(.subheadline)
                    }
                    .buttonStyle(.link)
                    .help(t("查看诊断和定位采集选项", "View diagnostics and placement capture options"))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
    }

    private var pageTitle: String {
        switch presentation.statusPage {
        case .analysis: return t("用量分析", "Usage analysis")
        case .credits: return t("重置券", "Quota resets")
        case .diagnostics: return t("运行状态", "Indicator details")
        case .home: return ""
        }
    }

    @ViewBuilder private var statusHome: some View {
        if overview.status == .permission {
            VStack(alignment: .leading, spacing: 8) {
                Label(t("输入框圆环需要辅助功能权限", "Composer access needed"), systemImage: "hand.raised")
                    .font(.headline)
                HStack {
                    Button(t("启用辅助功能…", "Enable Accessibility…")) { action(.authorize) }
                    Button(t("仅菜单栏", "Menu bar only")) { action(.displayMode(.menuBar)) }
                }
                Button(t("打开系统设置…", "Open System Settings…")) { action(.openAccessibilitySettings) }
                    .buttonStyle(.link).help(overview.status.message(in: overview.language))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 10).statusCard()
        } else if overview.paused {
            Button(t("恢复输入框圆环", "Resume composer indicator")) { action(.resume) }
        }
        if overview.apiKeyBilling {
            VStack(alignment: .leading, spacing: 8) {
                Label(t("API Key 模式", "API key mode"), systemImage: "key").font(.headline)
                Text(t("当前使用 API Key 登录，无法读取 ChatGPT 套餐额度。",
                       "API key sign-in does not provide ChatGPT plan quota."))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16).statusCard()
        } else if let window = presentation.statusWindow {
            if overview.cached { cacheNotice }
            VStack(spacing: 0) {
                QuotaStatusRing(window: window, appearance: overview.appearance, cached: overview.cached)
                ForEach(Array(overview.windows.enumerated()).filter { $0.offset != presentation.statusIndex }, id: \.offset) { index, window in
                    Divider().padding(.horizontal, 16)
                    secondaryRow(window, index: index)
                }
            }
            .statusCard()
            if !overview.cached {
                VStack(spacing: 0) {
                    if window.cycle != nil {
                        analysisRow(window)
                        Divider().padding(.leading, 44).padding(.trailing, 16)
                    }
                    creditRow
                }
                .statusCard()
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                emptyState
                if let retry = overview.retryAt, retry > Date() {
                    retryTime.padding(.horizontal, 15).padding(.bottom, 14)
                }
            }
            .statusCard()
        }
        if presentation.installingUpdate {
            Label(t("正在更新…", "Updating…"), systemImage: "arrow.triangle.2.circlepath")
                .font(.subheadline).foregroundStyle(.secondary)
        } else if let version = presentation.readyUpdate {
            HStack {
                Text(t("新版本 \(version) 已就绪", "Version \(version) is ready")).font(.subheadline)
                Spacer()
                Button(t("立即更新", "Update Now")) { action(.installUpdate) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .help(t("更新并重启额度圆环", "Update and restart the indicator"))
            }
            .padding(.horizontal, 12)
        }
    }

    private var cacheNotice: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(t("显示上次读数", "Using last reading"), systemImage: "clock.arrow.circlepath")
                .font(.headline)
            if let detail = overview.quotaFailure {
                Text(detail).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            retryTime
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13).background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var retryTime: some View {
        if let retry = overview.retryAt, retry > Date() {
            Text(t("预计重试 ", "Next retry around ") + retry.formatted(.dateTime.hour().minute().second()))
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func secondaryRow(_ window: QuotaOverviewWindow, index: Int) -> some View {
        let value = window.quotaPercent.map { percent in
            overview.cached ? t("上次剩余 \(percent)%", "Last remaining \(percent)%") : "\(percent)%"
        } ?? (window.resetDue ? t("待刷新", "Awaiting update") : overview.language.shortUnknown)
        let title = t("查看", "View ") + window.periodName
        return Button {
            presentation.inspectPeriod(index)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(window.periodName).fontWeight(.medium)
                    Text(window.resetDue ? t("等待新周期", "Waiting for new cycle") : window.statusCountdown)
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 4)
                Text(value).monospacedDigit().fontWeight(.semibold)
                    .foregroundStyle(secondaryTint(window))
                chevron
            }
            .padding(.horizontal, 16).frame(minHeight: 59).contentShape(Rectangle())
        }
        .buttonStyle(StatusRowStyle())
        .accessibilityLabel(title)
        .accessibilityValue(value + ", " + window.statusCountdown)
        .help(t("临时查看此周期，不改变偏好设置。", "View this period without changing your preference."))
    }

    private func secondaryTint(_ window: QuotaOverviewWindow) -> Color {
        guard !overview.cached, let percent = window.quotaPercent else { return .secondary }
        return percent >= 30 ? .primary : Color(nsColor: overview.appearance.progressColor(remainingPercent: percent))
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary).accessibilityHidden(true)
    }

    private func currentTrend(_ window: QuotaOverviewWindow) -> QuotaTrend? {
        guard overview.historyEnabled, !overview.cached, let key = window.historyKey,
              let trend = presentation.trends[key], trend.usedThisCycle == window.cycle?.used else { return nil }
        return trend
    }

    private func analysisRow(_ window: QuotaOverviewWindow) -> some View {
        let title = t("用量分析", "Usage analysis")
        let trend = currentTrend(window)
        let chart = QuotaTrendView(trend: trend, language: overview.language, compact: true)
        let caption = !overview.historyEnabled ? t("本期用量与时间进度", "Quota and time elapsed") :
            (trend?.hasChart == true ? t("本周期剩余额度趋势", "Remaining this cycle") :
                t("等待更多本机记录", "Waiting for more readings"))
        return Button { presentation.statusPage = .analysis } label: {
            HStack(spacing: 10) {
                Image(systemName: "chart.xyaxis.line").foregroundStyle(Color.accentColor).frame(width: 18)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.medium)
                    Text(caption).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                chart
                chevron
            }
            .padding(.horizontal, 16).frame(minHeight: 61).contentShape(Rectangle())
        }
        .buttonStyle(StatusRowStyle())
        .accessibilityLabel(title)
        .accessibilityValue(trend.flatMap { $0.hasChart ? chart.chartSummary($0.points) : nil } ?? caption)
    }

    @ViewBuilder private var analysisPage: some View {
        if !overview.cached, let window = presentation.statusWindow, let cycle = window.cycle {
            QuotaCycleView(window: window, cycle: cycle)
                .padding(16).statusCard()
            if overview.historyEnabled {
                QuotaTrendView(trend: currentTrend(window), language: overview.language)
                    .padding(16).statusCard()
            } else if overview.offersHistorySettings {
                historySettings
            }
        }
    }

    private var creditRow: some View {
        let label = t("重置券", "Quota resets")
        let count = presentation.creditCount
        let summary = presentation.statusCreditSummary(at: Date())
        return Button { action(.toggleCreditDetails) } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.counterclockwise.circle").foregroundStyle(.secondary).frame(width: 18)
                Text(label).fontWeight(.medium).fixedSize()
                Spacer(minLength: 0)
                Text(summary).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                if count != 0 { chevron }
            }
            .padding(.horizontal, 16).frame(minHeight: 52).contentShape(Rectangle())
        }
        .buttonStyle(StatusRowStyle())
        .disabled(count == 0)
        .accessibilityLabel(label).accessibilityValue(summary)
    }

    private var creditPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let count = presentation.creditCount {
                Text(t("\(count) 张可用", "\(count) available")).font(.headline)
            }
            creditDates
            if presentation.hasCreditDates {
                Text(t("进度条表示每张券剩余的有效期。", "Bars show the time left before each credit expires."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).statusCard()
    }

    private var statusFooter: some View {
        let state = overview.indicatorSummary
        return HStack(spacing: 12) {
            Button { presentation.statusPage = .diagnostics } label: {
                HStack(spacing: 6) {
                    Image(systemName: state.symbol).foregroundStyle(state.tint)
                    Text(state.label).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                    chevron
                }
                .font(.subheadline)
                .frame(minHeight: 32).contentShape(Rectangle())
            }
            .buttonStyle(StatusRowStyle())
            .accessibilityLabel(t("运行状态", "Indicator details"))
            .accessibilityValue(state.label)
            .help(t("查看运行状态和诊断", "View status and diagnostics"))
            Spacer(minLength: 0)
            StatusDisplayButton(mode: overview.mode, language: overview.language,
                                expanded: $presentation.choosingDisplayMode) {
                action(.displayMode($0))
            }
        }
        .padding(.horizontal, 18).frame(minHeight: 48)
    }
}

private struct StatusDisplayButton: View {
    let mode: QuotaDisplayMode
    let language: QuotaLanguage
    @Binding var expanded: Bool
    let select: (QuotaDisplayMode) -> Void

    var body: some View {
        let title = language.text("显示方式", "Show quota in")
        let current = mode.title(in: language)
        Button { expanded.toggle() } label: {
            HStack(spacing: 8) {
                Text(current)
                Image(systemName: "chevron.up").font(.caption2.weight(.semibold))
            }
        }
        .fixedSize()
        .accessibilityLabel(title)
        .accessibilityValue(current)
        .help(title)
        .popover(isPresented: $expanded, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(QuotaDisplayMode.allCases, id: \.self) { option in
                    Button {
                        expanded = false
                        if option != mode { select(option) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                                .opacity(option == mode ? 1 : 0).accessibilityHidden(true)
                            Text(option.title(in: language))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).frame(height: 29).contentShape(Rectangle())
                    }
                    .buttonStyle(StatusRowStyle())
                    .accessibilityAddTraits(option == mode ? .isSelected : [])
                }
            }
            .padding(7).fixedSize()
            .onExitCommand { expanded = false }
        }
    }
}

extension QuotaSetupOverview {
    var indicatorSummary: (label: String, symbol: String, tint: Color) {
        if status == .permission { return (placementLabel, "hand.raised", .orange) }
        if cached || (quotaFailure != nil && !hasUsableQuota && !apiKeyBilling) {
            let message = retryAt == nil ? readingLabel : language.text("等待重试", "Waiting to retry")
            return (message, "clock", .orange)
        }
        if status == .paused { return (placementLabel, "pause.circle", .secondary) }
        if [.blocked, .openCodex, .findingComposer].contains(status) {
            return (placementLabel, "info.circle", .secondary)
        }
        if !hasUsableQuota { return (readingLabel, "info.circle", .secondary) }
        if windows.contains(where: \.resetDue) {
            return (language.text("等待新周期", "Waiting for new cycle"), "clock", .secondary)
        }
        return (language.text("运行正常", "Running normally"), "checkmark.circle.fill", .green)
    }
}

extension QuotaSetupPresentation {
    func statusCreditSummary(at now: Date) -> String {
        let language = overview.language
        guard !overview.cached else { return language.text("等待更新", "Waiting for update") }
        let count = creditCount.map { language.text("\($0) 张", "\($0) available") }
        if creditCount == 0 { return language.text("0 张", "None available") }
        let hint: String
        switch creditDetails {
        case .loading, .idle:
            hint = language.text("读取中…", "Loading…")
        case .failed:
            hint = language.text("暂不可用", "Unavailable")
        case .loaded(let dates):
            let next = dates?.filter { $0.remainingDays(at: now) != nil }
                .min { ($0.expiresAt ?? .max) < ($1.expiresAt ?? .max) }
            if let next {
                let earliest = (creditCount ?? 0) > 1 && dates?.count == creditCount
                let relative = next.remainingLabel(at: now, language: language)
                if earliest, let number = creditCount {
                    return language.text("\(number) 张 · 最早 " + relative, "\(number) · First " + relative.lowercased())
                }
                hint = relative
            } else if let dates, !dates.isEmpty, dates.allSatisfy({ $0.expiresAt == nil }) {
                hint = language.text("长期有效", "No expiry")
            } else {
                return count ?? language.text("未提供", "Not provided")
            }
        }
        return [count, hint].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct StatusRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.primary.opacity(configuration.isPressed ? 0.08 : 0))
    }
}

private extension View {
    func statusCard() -> some View { modifier(StatusCard()) }
}

private struct StatusCard: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let fill = scheme == .dark ? Color.white.opacity(0.065) : Color(nsColor: .controlBackgroundColor)
        return content.background(fill, in: shape).clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.42 : 0.055),
                                        lineWidth: 0.5).allowsHitTesting(false))
    }
}
