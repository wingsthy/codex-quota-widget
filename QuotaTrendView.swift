import SwiftUI

struct QuotaTrendView: View {
    let trend: QuotaTrend?
    let language: QuotaLanguage

    var body: some View {
        DisclosureGroup(language.text("用量趋势", "Quota history")) {
            if let trend {
                VStack(alignment: .leading, spacing: 8) {
                    if let observed = trend.observedToday {
                        Text(language.text("今日已观测消耗 \(observed)%", "Observed today: \(observed)% used"))
                    }
                    Text(language.text("本周期已用 \(trend.usedThisCycle)%", "This period: \(trend.usedThisCycle)% used"))
                    Text(language.text("预计重置 \(trend.resetsAt.formatted(.dateTime.month().day().hour().minute()))",
                                       "Resets \(trend.resetsAt.formatted(.dateTime.month().day().hour().minute()))"))
                    if let first = trend.points.first, let last = trend.points.last {
                        HStack(spacing: 5) {
                            VStack(alignment: .trailing) {
                                Text("100%")
                                Spacer()
                                Text("0%")
                            }.frame(height: 88).monospacedDigit()
                            chart(trend.points)
                        }.font(.caption2)
                        HStack {
                            Text(first.date, format: .dateTime.month().day().hour().minute())
                            Spacer()
                            if first.date != last.date {
                                Text(last.date, format: .dateTime.month().day().hour().minute())
                            }
                        }.font(.caption2).monospacedDigit()
                    }
                    if let prediction = trend.prediction {
                        if prediction.earlyBy > 0 {
                            let remaining = duration(prediction.remainingSeconds)
                            Text(language.text("本机估算 · 近期用量下预计还可使用 \(remaining)",
                                               "Local estimate · About \(remaining) left at the recent pace"))
                            if prediction.earlyBy >= 3_600 {
                                let early = duration(prediction.earlyBy)
                                Text(language.text("可能在重置前 \(early) 用尽", "May run out \(early) before reset"))
                            }
                        } else {
                            Text(language.text("本机估算 · 按近期用量，额度预计可用到重置",
                                               "Local estimate · Quota should last until reset at the recent pace"))
                        }
                    }
                }.padding(.top, 7)
            } else {
                Text(language.text("等待当前额度周期的有效记录。", "Waiting for verified observations in this period."))
                    .padding(.top, 7)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func chart(_ points: [QuotaTrend.Point]) -> some View {
        Canvas { context, size in
            guard let first = points.first, let last = points.last else { return }
            let width = max(1, size.width - 10)
            let height = max(1, size.height - 10)
            let duration = max(1, last.date.timeIntervalSince(first.date))
            let guides = Path { path in
                for fraction in [0.0, 0.5, 1.0] {
                    let y = 5 + fraction * height
                    path.move(to: CGPoint(x: 5, y: y))
                    path.addLine(to: CGPoint(x: 5 + width, y: y))
                }
            }
            context.stroke(guides, with: .color(.secondary.opacity(0.22)), lineWidth: 1)
            var path = Path()
            var dots = Path()
            var priorSegment: Int?
            for point in points {
                let x = 5 + point.date.timeIntervalSince(first.date) / duration * width
                let y = 5 + (1 - Double(point.percent) / 100) * height
                let coordinate = CGPoint(x: x, y: y)
                if priorSegment != point.segment {
                    path.move(to: coordinate)
                    dots.addEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
                } else {
                    path.addLine(to: coordinate)
                }
                priorSegment = point.segment
            }
            context.stroke(path, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            context.fill(dots, with: .color(.accentColor))
        }
        .frame(height: 88)
        .accessibilityHidden(true)
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let hours = max(1, Int((seconds / 3_600).rounded()))
        if hours < 24 { return language.text("\(hours) 小时", "\(hours)h") }
        return language.text("\(hours / 24) 天 \(hours % 24) 小时", "\(hours / 24)d \(hours % 24)h")
    }
}
