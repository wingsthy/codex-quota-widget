import SwiftUI

extension QuotaTrend {
    var hasChart: Bool {
        guard let first = points.first, let last = points.last else { return false }
        return last.date > first.date
    }
}

struct QuotaTrendView: View {
    let trend: QuotaTrend?
    let language: QuotaLanguage

    var compact = false

    var body: some View {
        if compact {
            if let trend, trend.hasChart { plot(trend.points).frame(width: 96, height: 36) }
        } else {
            details
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(language.text("剩余额度趋势", "Quota history"), systemImage: "chart.xyaxis.line")
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 0)
                if let observed = trend?.observedToday {
                    Text(language.text("今日记录用量 \(observed)%", "Observed today · \(observed)% used"))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if let trend, let first = trend.points.first, let last = trend.points.last, last.date > first.date {
                chart(trend.points)
                HStack(spacing: 8) {
                    Text(first.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                    Spacer(minLength: 0)
                    Text(last.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                }
                .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                if let prediction = trend.prediction {
                    Text(estimate(prediction)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(language.text("本周期有两次有效记录后会显示剩余额度曲线。",
                                   "The chart appears after two verified readings in this period."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func chart(_ points: [QuotaTrend.Point]) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .trailing, spacing: 0) {
                Text("100%")
                Spacer()
                Text("0%")
            }
            .font(.caption2).monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
            plot(points)
        }
        .frame(height: 76)
    }

    private func plot(_ points: [QuotaTrend.Point]) -> some View {
        Canvas { context, size in
            guard let first = points.first, let last = points.last else { return }
            let width = max(1, size.width - 10)
            let height = max(1, size.height - 10)
            let span = max(1, last.date.timeIntervalSince(first.date))
            let guides = Path { path in
                for fraction in [0.0, 0.5, 1.0] where !compact {
                    let y = 5 + fraction * height
                    path.move(to: CGPoint(x: 5, y: y))
                    path.addLine(to: CGPoint(x: 5 + width, y: y))
                }
            }
            context.stroke(guides, with: .color(.secondary.opacity(0.2)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            // Fill each observed segment separately. Never bridge periods without readings.
            var line = Path()
            var fill = Path()
            var dots = Path()
            var previous: QuotaTrend.Point?
            var end = CGPoint.zero
            for point in points {
                let x = 5 + point.date.timeIntervalSince(first.date) / span * width
                let y = 5 + (1 - Double(point.percent) / 100) * height
                let pos = CGPoint(x: x, y: y)
                if previous?.segment != point.segment {
                    if previous != nil {
                        fill.addLine(to: CGPoint(x: end.x, y: height + 5))
                        fill.closeSubpath()
                    }
                    line.move(to: pos)
                    fill.move(to: CGPoint(x: x, y: height + 5))
                    dots.addEllipse(in: CGRect(x: x - 2, y: y - 2, width: 4, height: 4))
                } else {
                    line.addLine(to: pos)
                }
                fill.addLine(to: pos)
                end = pos
                previous = point
            }
            fill.addLine(to: CGPoint(x: end.x, y: height + 5))
            fill.closeSubpath()
            context.fill(fill, with: .linearGradient(Gradient(colors: [.teal.opacity(0.2), .teal.opacity(0.01)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: height + 5)))
            context.stroke(line, with: .color(.teal), style: StrokeStyle(lineWidth: compact ? 1.6 : 2, lineCap: .round, lineJoin: .round))
            let r: CGFloat = compact ? 2.5 : 3.5
            dots.addEllipse(in: CGRect(x: end.x - r, y: end.y - r, width: 2 * r, height: 2 * r))
            context.fill(dots, with: .color(.teal))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language.text("剩余额度趋势，", "Remaining quota trend, ") + chartSummary(points))
    }

    func chartSummary(_ points: [QuotaTrend.Point]) -> String {
        guard let first = points.first, let last = points.last else { return "" }
        let summary = language.text("首条 \(first.percent)%，最新 \(last.percent)%",
                                    "First reading \(first.percent)%, latest \(last.percent)%")
        return first.segment == last.segment ? summary :
            summary + language.text("，中间有记录缺口", ", with gaps in observations")
    }

    private func estimate(_ prediction: QuotaTrend.Prediction) -> String {
        if prediction.earlyBy >= 3_600 {
            let early = duration(prediction.earlyBy)
            return language.text("本机估算 · 按近期用量，可能在重置前 \(early) 用尽",
                                 "Local estimate · May run out \(early) before reset at this pace")
        }
        if prediction.earlyBy > 0 {
            let remaining = duration(prediction.remainingSeconds)
            return language.text("本机估算 · 按近期用量，预计还可使用 \(remaining)",
                                 "Local estimate · About \(remaining) left at this pace")
        }
        return language.text("本机估算 · 按近期用量，额度预计可用到重置",
                             "Local estimate · Quota should last until reset at this pace")
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let hours = max(1, Int((seconds / 3_600).rounded()))
        if hours < 24 { return language.text("\(hours) 小时", "\(hours)h") }
        return language.text("\(hours / 24) 天 \(hours % 24) 小时", "\(hours / 24)d \(hours % 24)h")
    }
}
