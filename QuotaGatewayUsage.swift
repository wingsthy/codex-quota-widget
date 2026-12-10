import SwiftUI

enum QuotaGateway {
    static let dashboardKey = "quotaGatewayDashboard"

    // The public build ships without an organization or a credential.
    static func dashboard(_ input: String) -> URL? {
        guard let parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        return parts.url
    }

    static func endpoint(for dashboard: URL) -> URL? {
        guard let valid = self.dashboard(dashboard.absoluteString),
              var parts = URLComponents(url: valid, resolvingAgainstBaseURL: false) else { return nil }
        parts.path = "/v1/usage"
        return parts.url
    }

    struct Usage: Decodable {
        struct Limit: Decodable {
            let remaining: Decimal?
            let used: Decimal?
            let limit: Decimal?
        }
        struct Subscription: Decodable {
            let daily_usage_usd, daily_limit_usd: Decimal?
            let weekly_usage_usd, weekly_limit_usd: Decimal?
            let monthly_usage_usd, monthly_limit_usd: Decimal?
        }
        let mode: String?
        let isValid: Bool?
        let status: String?
        let quota: Limit?
        let balance: Decimal?
        let subscription: Subscription?

        func rows(in language: QuotaLanguage) -> [(String, String)] {
            func t(_ zh: String, _ en: String) -> String { language.text(zh, en) }
            func usd(_ amount: Decimal) -> String {
                amount.formatted(.currency(code: "USD").precision(.fractionLength(2...4)))
            }
            var rows: [(String, String)] = []
            if mode == "quota_limited" {
                if isValid == false || status == "expired" || status == "quota_exhausted" {
                    rows.append((t("状态", "Status"), status == "expired" ? t("已过期", "Expired") :
                        (status == "quota_exhausted" ? t("额度已用尽", "Quota exhausted") : t("不可用", "Inactive"))))
                }
                if let value = quota?.remaining { rows.append((t("剩余额度", "Remaining quota"), usd(value))) }
                if let value = quota?.used { rows.append((t("已使用", "Used"), usd(value))) }
                if let value = quota?.limit { rows.append((t("额度上限", "Limit"), usd(value))) }
            } else if let plan = subscription {
                for (label, used, limit) in [(t("今日", "Today"), plan.daily_usage_usd, plan.daily_limit_usd),
                                             (t("本周", "This week"), plan.weekly_usage_usd, plan.weekly_limit_usd),
                                             (t("本月", "This month"), plan.monthly_usage_usd, plan.monthly_limit_usd)] {
                    if let used, let limit, limit > 0 { rows.append((label, usd(used) + " / " + usd(limit))) }
                }
            } else if let balance { rows.append((t("钱包余额", "Wallet balance"), usd(balance))) }
            return rows
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    enum Failure: Error { case invalidKey, limited, unavailable }

    static func read(from dashboard: URL, key: String, configuration: URLSessionConfiguration = .ephemeral) async throws -> Usage {
        guard let url = endpoint(for: dashboard), !key.isEmpty,
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalidKey }
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: break
        case 401, 403: throw Failure.invalidKey
        case 429: throw Failure.limited
        default: throw Failure.unavailable
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 262_144 else { throw Failure.unavailable }
            data.append(byte)
        }
        return try JSONDecoder().decode(Usage.self, from: data)
    }
}

struct QuotaGatewayCard: View {
    let dashboard: URL
    let language: QuotaLanguage
    private final class PanelState: ObservableObject {
        @Published var key = ""
        @Published var expanded = false
        @Published var request: Task<Void, Never>?
        @Published var receipt: (QuotaGateway.Usage, Date)?
        @Published var message: String?
    }
    @StateObject private var panel = PanelState()
    private func t(_ chinese: String, _ english: String) -> String { language.text(chinese, english) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(t("公司网关", "Company gateway"), systemImage: "chart.bar").font(.headline)
                Spacer()
                Link(t("控制台 ↗", "Dashboard ↗"), destination: dashboard).font(.subheadline)
            }
            DisclosureGroup(isExpanded: $panel.expanded) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(t("仅本次发送至 ", "Sent once to ") + (QuotaGateway.endpoint(for: dashboard)?.absoluteString ?? ""))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        SecureField(t("网关 API Key", "Gateway API key"), text: $panel.key).onSubmit { query() }
                        Button(t("查询", "Check")) { query() }.disabled(panel.key.isEmpty || panel.request != nil)
                    }
                    if panel.request != nil { ProgressView().controlSize(.small) }
                    if let message = panel.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                    if let (usage, time) = panel.receipt {
                        let rows = usage.rows(in: language)
                        if rows.isEmpty { Text(t("网关未提供可显示的额度。", "No quota details were provided.")).font(.caption) }
                        ForEach(rows.indices, id: \.self) { i in
                            HStack { Text(rows[i].0); Spacer(); Text(rows[i].1).monospacedDigit() }
                        }
                        Text(t("查询于 ", "Checked at ") + time.formatted(date: .omitted, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.top, 5)
            } label: { Text(t("查询单个 Key 的用量", "Check usage for one key")) }
        }
        .padding(13)
        .background(Color(nsColor: .labelColor).opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
        .onDisappear { panel.request?.cancel(); panel.request = nil; panel.key = ""; panel.receipt = nil; panel.message = nil }
    }

    private func query() {
        let secret = panel.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard panel.request == nil, !secret.isEmpty else { return }
        panel.key = ""
        panel.message = nil
        panel.receipt = nil
        panel.request = Task { @MainActor in
            do {
                let value = try await QuotaGateway.read(from: dashboard, key: secret)
                guard !Task.isCancelled else { return }
                panel.receipt = (value, Date())
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? QuotaGateway.Failure {
                case .invalidKey: panel.message = t("网关未接受此 Key，请核对后重试。", "The gateway did not accept this key.")
                case .limited: panel.message = t("请求过于频繁，请稍后重试。", "Too many requests. Try again later.")
                default: panel.message = t("暂时无法读取用量，可打开控制台查看。", "Usage is unavailable. Open the dashboard to check.")
                }
            }
            panel.request = nil
        }
    }
}
