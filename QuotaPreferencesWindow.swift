import AppKit
import SwiftUI
import ServiceManagement

final class QuotaPreferencesWindow: NSWindowController, NSWindowDelegate {
    private enum Page: Hashable { case general, quota, appearance, advanced, about }

    private final class Model: ObservableObject {
        @Published var preferences: QuotaPreferences
        @Published var displayMode: QuotaDisplayMode
        @Published var loginStartup: Bool?
        @Published var writingLogin = false
        @Published var loginError = false
        @Published var loginNeedsApproval = false
        @Published var portalDraft = ""
        @Published var page = Page.general
        @Published var pause: QuotaDisplayPause = .none
        @Published var alerts: QuotaUsageNotifications.Status = .off
        @Published var history: QuotaHistoryStore.Status = .off
        @Published var confirmingHistoryDeletion = false

        init(_ preferences: QuotaPreferences, mode: QuotaDisplayMode) {
            self.preferences = preferences
            displayMode = mode
        }
    }

    private struct Settings: View {
        @AppStorage(QuotaGateway.dashboardKey) private var gatewayAddress = ""

        @ObservedObject var model: Model
        @ObservedObject var updates: QuotaUpdates
        let save: (QuotaPreferences) -> Void
        let changeMode: (QuotaDisplayMode) -> Void
        let changeStartup: (Bool) -> Void
        let appearance: () -> Void
        let status: () -> Void
        let releases: () -> Void
        let pause: (QuotaDisplayPause) -> Void
        let diagnostics: () -> Void
        let clearHistory: () -> Void

        private func t(_ chinese: String, _ english: String) -> String {
            model.preferences.language.text(chinese, english)
        }

        private func setting<T>(_ key: WritableKeyPath<QuotaPreferences, T>) -> Binding<T> {
            Binding(get: { model.preferences[keyPath: key] }, set: {
                var draft = model.preferences
                draft[keyPath: key] = $0
                save(draft)
            })
        }

        private func threshold(_ value: QuotaThreshold) -> Binding<Bool> {
            Binding(get: { model.preferences.alerts.thresholds.contains(value) }, set: { enabled in
                var updated = model.preferences
                if enabled { updated.alerts.thresholds.insert(value) }
                else { updated.alerts.thresholds.remove(value) }
                save(updated)
            })
        }

        private var quotaSettings: some View {
            Form {
                Group {
                    Picker(t("常驻额度", "Visible quota"), selection: setting(\.policy)) {
                        Text(t("默认周期", "Default period")).tag(QuotaDisplayPolicy.automatic)
                        Text(t("优先 5 小时", "Prefer 5-hour quota")).tag(QuotaDisplayPolicy.fiveHour)
                        Text(t("优先周额度", "Prefer weekly quota")).tag(QuotaDisplayPolicy.weekly)
                        Text(t("剩余比例最低", "Lowest remaining percentage")).tag(QuotaDisplayPolicy.lowest)
                        Text(t("双周期", "Both periods")).tag(QuotaDisplayPolicy.dual)
                    }
                    Text(t("空间缩小时，双周期依次缩为短日期和带周期标签的单项。完整数据在额度概览中。", "In narrow windows, both periods use a short date, then collapse to one labeled period. The overview shows both."))
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        Text(t("公司网关控制台", "Company gateway dashboard")).font(.headline)
                        TextField("https://…/dashboard", text: $model.portalDraft).textFieldStyle(.roundedBorder)
                        HStack {
                            Text(t("支持提供 /v1/usage 的网关。", "Supports gateways offering /v1/usage.")).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(t("保存", "Save")) { gatewayAddress = QuotaGateway.dashboard(model.portalDraft)?.absoluteString ?? "" }
                                .disabled(model.portalDraft == gatewayAddress || (!model.portalDraft.isEmpty && QuotaGateway.dashboard(model.portalDraft) == nil))
                        }
                    }.onAppear { model.portalDraft = gatewayAddress }
                    Divider()
                }
                Toggle(t("额度提醒", "Quota alerts"), isOn: setting(\.alerts.enabled))
                if model.preferences.alerts.enabled {
                    HStack(spacing: 14) {
                        ForEach(QuotaThreshold.allCases, id: \.self) { value in
                            Toggle("\(value.rawValue)%", isOn: threshold(value))
                        }
                    }
                    Toggle(t("新周期提醒", "Notify when a new period starts"), isOn: setting(\.alerts.cycleReset))
                    if let state = model.alerts.detail(in: model.preferences.language) {
                        Text(state).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Toggle(t("记录本地用量趋势", "Record quota history on this Mac"), isOn: setting(\.historyEnabled))
                Text(t("按所选 CLI 的用户和工作区保存有效记录，最多保留 30 天。", "Keep verified observations by CLI user and workspace for up to 30 days."))
                    .font(.caption).foregroundStyle(.secondary)
                if let state = model.history.detail(in: model.preferences.language) {
                    Text(state).font(.caption).foregroundStyle(.secondary)
                }
                Button(t("清除用量历史…", "Clear quota history…")) { model.confirmingHistoryDeletion = true }
                    .confirmationDialog(t("清除这台 Mac 上的全部用量历史？", "Clear all quota history on this Mac?"),
                                        isPresented: $model.confirmingHistoryDeletion, titleVisibility: .visible) {
                        Button(t("清除历史", "Clear history"), role: .destructive, action: clearHistory)
                        Button(t("取消", "Cancel"), role: .cancel) {}
                    }
            }.padding(20)
        }

        @ViewBuilder private var selectedPage: some View {
            switch model.page {
            case .general:
                Form {
                    Picker(t("显示方式", "Show quota in"), selection: Binding(get: { model.displayMode }, set: changeMode)) {
                        ForEach(QuotaDisplayMode.allCases, id: \.self) { mode in
                            Text(mode.title(in: model.preferences.language)).tag(mode)
                        }
                    }
                    if let login = model.loginStartup {
                        Toggle(t("登录 macOS 后启动", "Start at login"),
                               isOn: Binding(get: { login }, set: changeStartup))
                            .disabled(model.writingLogin)
                        if model.loginNeedsApproval {
                            Button(t("在登录项中允许启动", "Allow in Login Items")) { SMAppService.openSystemSettingsLoginItems() }
                                .buttonStyle(.link)
                        } else {
                            Text(t("从下次登录生效。", "Takes effect on your next login."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(t("登录启动由已安装的组件管理。", "Install the app to manage login startup."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.loginError {
                        Text(t("无法保存登录启动设置。", "Could not save the login startup setting."))
                            .foregroundStyle(.secondary)
                    }
                    Picker(t("语言", "Language"), selection: setting(\.language)) {
                        ForEach(QuotaLanguage.allCases, id: \.self) { language in
                            Text(language.title(in: model.preferences.language)).tag(language)
                        }
                    }
                }.padding(20)
            case .quota:
                ScrollView { quotaSettings }
            case .appearance:
                Form {
                    Picker(t("重置日期", "Reset date"), selection: setting(\.dateStyle)) {
                        Text(t("月/日", "Month/day")).tag(QuotaDateStyle.monthFirst)
                        Text(t("日/月", "Day/month")).tag(QuotaDateStyle.dayFirst)
                    }
                    Toggle(t("常驻重置时间仅显示日期", "Show only the reset date in the strip"),
                           isOn: setting(\.compactDates))
                    Button(t("字号、颜色与预览…", "Font, colors, and preview…"), action: appearance)
                    Button(t("恢复默认日期显示", "Restore default date display")) {
                        var draft = model.preferences
                        draft.dateStyle = .monthFirst
                        draft.compactDates = false
                        save(draft)
                    }
                }.padding(20)
            case .advanced:
                Form {
                    Text(t("辅助功能仅用于找到 Codex 主输入框。额度由所选 Codex CLI 读取。", "Accessibility locates the Codex composer. The selected Codex CLI reads quota."))
                        .foregroundStyle(.secondary)
                    Button(t("查看显示状态…", "Show status…"), action: status)
                    Button(t("导出脱敏诊断…", "Export sanitized diagnostics…"), action: diagnostics)
                    if model.pause == .none {
                        Button(t("暂停圆环 1 小时", "Pause the composer for one hour")) {
                            pause(.until(Date().addingTimeInterval(3_600)))
                        }.disabled(!model.displayMode.showsComposer)
                        Button(t("暂停至重启", "Pause until restart")) {
                            pause(.untilRestart)
                        }.disabled(!model.displayMode.showsComposer)
                    } else {
                        Button(t("恢复输入框圆环", "Resume the composer indicator")) { pause(.none) }
                    }
                }.padding(20)
            case .about:
                Form {
                    LabeledContent(t("版本", "Version"),
                                   value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                    Toggle(t("自动检查更新", "Check for updates automatically"), isOn: setting(\.autoCheckUpdates))
                    Text(t("启用后每天最多向 GitHub 查询一次。", "When enabled, checks GitHub at most once per day."))
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(t("检查更新", "Check for updates")) { updates.check(ifDue: false) }
                            .disabled(updates.status == .checking || updates.delivery.busy)
                        Button("GitHub Releases", action: releases)
                    }
                    switch updates.status {
                    case .idle: EmptyView()
                    case .checking: ProgressView().controlSize(.small).accessibilityLabel(t("检查中", "Checking"))
                    case .latest: Text(t("当前版本已是最新。", "You're up to date."))
                    case .failed: Text(t("暂时无法检查更新。", "Couldn't check for updates right now."))
                    case .release(let release):
                        HStack {
                            Text("\(release.tag) · \(release.architecture)").fontWeight(.semibold)
                            Link(t("查看版本说明", "Release notes"), destination: release.page)
                            if let installer = release.installer {
                                Link(t("下载 DMG", "Download DMG"), destination: installer.download)
                                Link("SHA-256", destination: installer.checksum)
                            }
                        }
                        if updates.availableUpdate != nil {
                            HStack(spacing: 8) {
                                if updates.delivery.busy {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Button(t("下载更新", "Download Update")) { updates.downloadUpdate() }
                                        .buttonStyle(.borderedProminent)
                                }
                                Group {
                                    switch updates.delivery {
                                    case .idle:
                                        Text(t("自动校验，确认后更新并重启。", "Verifies first. Confirm to update and restart."))
                                    case .downloading:
                                        Text(t("正在下载更新…", "Downloading update…"))
                                    case .verifying:
                                        Text(t("正在验证签名并打开更新…", "Checking signatures and opening update…"))
                                    case .networkError:
                                        Text(t("下载未完成，请稍后重试。", "Download interrupted. Try again later."))
                                    case .invalid:
                                        Text(t("无法验证更新，已停止。", "Verification failed. Update stopped."))
                                    case .openError:
                                        Text(t("未能完成更新，请查看系统提示。", "Check macOS alerts and retry."))
                                    }
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if release.installer == nil {
                            Text(t("有新版本，暂未提供适用于本机且附带校验文件的安装包。", "A newer release is available. A matching installer with a checksum is not available yet."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !release.summary.isEmpty {
                            ScrollView { Text(verbatim: release.summary).font(.caption).textSelection(.enabled) }
                                .frame(maxHeight: updates.availableUpdate == nil ? 95 : 52)
                        }
                    }
                }.padding(20)
            }
        }

        var body: some View {
            VStack(spacing: 8) {
                // Keep navigation in the content view of the AppKit panel.
                Picker(t("设置页面", "Settings page"), selection: $model.page) {
                    Text(t("通用", "General")).tag(Page.general)
                    Text(t("额度", "Quota")).tag(Page.quota)
                    Text(t("外观", "Appearance")).tag(Page.appearance)
                    Text(t("高级", "Advanced")).tag(Page.advanced)
                    Text(t("关于", "About")).tag(Page.about)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                selectedPage.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(12)
        }
    }

    private let model: Model
    var onClose: (() -> Void)?

    init(preferences: QuotaPreferences, mode: QuotaDisplayMode, updates: QuotaUpdates, save: @escaping (QuotaPreferences) -> Void,
         changeMode: @escaping (QuotaDisplayMode) -> Void, changeStartup: @escaping (Bool) -> Void,
         appearance: @escaping () -> Void, status: @escaping () -> Void, pause: @escaping (QuotaDisplayPause) -> Void,
         diagnostics: @escaping () -> Void, clearHistory: @escaping () -> Void) {
        model = Model(preferences, mode: mode)
        let contentSize = NSSize(width: 500, height: 315)
        let panel = QuotaClosableWindow(contentRect: NSRect(origin: .zero, size: contentSize),
                            styleMask: [.titled, .closable],
                            backing: .buffered, defer: false)
        panel.title = preferences.language.text("额度偏好设置", "Codex Quota Settings")
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: panel)
        panel.delegate = self
        let host = NSHostingController(rootView: Settings(model: model, updates: updates, save: save, changeMode: changeMode,
            changeStartup: changeStartup, appearance: appearance, status: status, releases: {
                guard let url = URL(string: "https://github.com/wingsthy/codex-quota-widget/releases") else { return }
                NSWorkspace.shared.open(url)
            }, pause: pause, diagnostics: diagnostics, clearHistory: clearHistory))
        host.sizingOptions = []
        panel.contentViewController = host
        // Attaching the hosting controller can replace the panel's initial size.
        panel.setContentSize(contentSize)
    }

    required init?(coder: NSCoder) { nil }

    func update(preferences: QuotaPreferences, mode: QuotaDisplayMode) {
        window?.title = preferences.language.text("额度偏好设置", "Codex Quota Settings")
        if model.preferences != preferences { model.preferences = preferences }
        if model.displayMode != mode { model.displayMode = mode }
    }

    func showLoginStartup(_ enabled: Bool?, busy: Bool = false, error: Bool = false, needsApproval: Bool = false) {
        model.loginNeedsApproval = needsApproval
        model.loginStartup = enabled
        model.writingLogin = busy
        model.loginError = error
    }

    func showPause(_ pause: QuotaDisplayPause) {
        if model.pause != pause { model.pause = pause }
    }

    func showAlerts(_ status: QuotaUsageNotifications.Status) {
        if model.alerts != status { model.alerts = status }
    }

    func showHistory(_ status: QuotaHistoryStore.Status) {
        if model.history != status { model.history = status }
    }

    func windowWillClose(_ notification: Notification) { onClose?() }
}
