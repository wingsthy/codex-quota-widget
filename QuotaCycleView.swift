import SwiftUI

/// Compare percentages from the same window and the same display instant.
struct QuotaCycleComparison: Equatable {
    let remaining: Int
    let elapsed: Int
    var used: Int { 100 - remaining }
    var difference: Int { used - elapsed }

    init?(state: QuotaWindowDisplayState, minutes: Int?, timeLeft: Int?) {
        guard let remaining = state.remainingPercent, !state.resetDue,
              let minutes, minutes > 0, let seconds = state.secondsLeft,
              seconds > 0, seconds <= Double(minutes) * 60 + 60,
              let timeLeft, (0...100).contains(timeLeft) else { return nil }
        self.remaining = remaining
        elapsed = 100 - timeLeft
    }

    func paceLabel(in language: QuotaLanguage) -> String {
        if remaining == 0 { return language.text("额度已用完", "Quota exhausted") }
        if difference == 0 { return language.text("进度持平", "On pace") }
        let points = abs(difference)
        let unit = points == 1 ? "pt" : "pts"
        return difference > 0
            ? language.text("用量超前 \(points) 个百分点", "\(points) \(unit) above pace")
            : language.text("用量低于进度 \(points) 个百分点", "\(points) \(unit) below pace")
    }
}

/// A single active period in Show Status. Both the ring and the other
/// periods use the same reset-aware readings as the compact popovers.
struct QuotaStatusRing: View {
    let window: QuotaOverviewWindow
    let appearance: QuotaAppearance
    let cached: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    private func t(_ zh: String, _ en: String) -> String { window.language.text(zh, en) }

    var body: some View {
        HStack(spacing: 21) {
            if let value = window.quotaPercent {
                ring(value)
            } else {
                Image(systemName: window.resetDue ? "clock.arrow.circlepath" : "questionmark.circle")
                    .font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
                    .frame(width: 104, height: 104).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(window.periodName).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    .lineLimit(2).help(window.periodName)
                if window.resetDue {
                    Text(t("等待新周期", "Waiting for new cycle")).font(.title3.weight(.semibold))
                } else {
                    if window.quotaPercent == nil {
                        Text(t("剩余额度未知", "Remaining quota unknown")).font(.headline)
                    } else if window.quotaPercent == 0 && !cached {
                        Text(t("额度已用完", "Quota exhausted")).font(.subheadline.weight(.medium)).foregroundStyle(.red)
                    }
                    Text(window.statusCountdown).font(.system(size: 18, weight: .semibold))
                        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    if let date = window.resetDate {
                        Text(date.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(window.language.statusLocale)))
                            .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22).padding(.vertical, 21)
    }

    private func ring(_ value: Int) -> some View {
        let tint = cached ? Color.secondary : Color(nsColor: appearance.progressColor(remainingPercent: value))
        let label = cached ? t("上次剩余", "Last remaining") : t("剩余", "Remaining")
        let spoken = cached ? t("上次剩余 \(value)%", "Last remaining, \(value)%")
                            : t("剩余额度 \(value)%", "Quota remaining, \(value)%")
        return ZStack {
            Circle().stroke(Color.primary.opacity(contrast == .increased ? 0.2 : 0.1), lineWidth: 8)
            if value == 100 {
                Circle().stroke(tint, lineWidth: 8)
            } else if value > 0 {
                // Inset both ends to leave the 12 o'clock gap clear of the rounded caps.
                let cap = 4 / (CGFloat.pi * 94)
                let length = CGFloat(value) / 100
                if length > 2 * cap {
                    Circle().trim(from: cap, to: length - cap)
                        .stroke(tint, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                } else {
                    Circle().fill(tint).frame(width: 8, height: 8).offset(y: -47)
                        .rotationEffect(.degrees(180 * Double(length)))
                }
            }
            VStack(spacing: 2) {
                Text("\(value)%")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(cached || value == 0 ? tint : Color.primary)
                    .lineLimit(1).minimumScaleFactor(0.80)
                Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: 78)
        }
        .frame(width: 94, height: 94).padding(5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }
}

extension QuotaOverviewWindow {
    var periodName: String {
        bucketLabel.map { "\(title) · \($0)" } ?? title
    }

    var statusCountdown: String {
        guard language.isChinese, !resetDue, let minutes = remainingMinutes else { return timeUntilReset }
        if minutes >= 1440 { return "\(minutes / 1440) 天 \(minutes % 1440 / 60) 小时后重置" }
        if minutes >= 60 { return "\(minutes / 60) 小时 \(minutes % 60) 分钟后重置" }
        return "\(minutes) 分钟后重置"
    }
}

/// Comparison and budget belong together on the analysis page.
struct QuotaCycleView: View {
    let window: QuotaOverviewWindow
    let cycle: QuotaCycleComparison
    @Environment(\.colorSchemeContrast) private var contrast
    private func t(_ zh: String, _ en: String) -> String { window.language.text(zh, en) }
    private var track: Color { Color.primary.opacity(contrast == .increased ? 0.18 : 0.08) }
    private var paceTint: Color {
        if cycle.remaining == 0 { return .red }
        if cycle.difference > 0 { return .orange }
        return cycle.difference == 0 ? .secondary : .teal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(window.periodName).font(.headline)
                Spacer(minLength: 4)
                Text(t("剩余 \(cycle.remaining)%", "\(cycle.remaining)% remaining"))
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            measure(t("本期已用", "Quota used"), value: cycle.used, color: Color(nsColor: .systemTeal))
            measure(t("时间进度", "Time elapsed"), value: cycle.elapsed, color: Color(nsColor: .systemBlue))
            pace
            if cycle.remaining > 0, let budget = window.dailyBudget {
                Label(budget.title(in: window.language), systemImage: "calendar")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var pace: some View {
        let symbol = cycle.remaining == 0 ? "exclamationmark.circle.fill" :
            (cycle.difference == 0 ? "equal" : (cycle.difference > 0 ? "arrow.up.right" : "arrow.down.right"))
        return HStack(spacing: 5) {
            Image(systemName: symbol).font(.caption.weight(.bold)).foregroundStyle(paceTint)
                .accessibilityHidden(true)
            Text(cycle.paceLabel(in: window.language)).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(paceTint.opacity(0.12), in: Capsule())
        .help(t("已用额度比例减去已过时间比例。正值表示用量高于均匀进度。",
                "Quota used minus time elapsed, in percentage points. A positive gap means faster usage."))
    }

    private func measure(_ label: String, value: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("\(value)%").monospacedDigit().fontWeight(.medium)
            }
            .font(.subheadline)
            GeometryReader { proxy in
                Capsule().fill(track).overlay(alignment: .leading) {
                    Capsule().fill(color).frame(width: proxy.size.width * CGFloat(value) / 100)
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}
