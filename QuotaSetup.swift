import AppKit

enum QuotaSetupInvitation {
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

enum QuotaSetupStatus: Equatable {
    case permission, openCodex, findingComposer, blocked, reading, unavailable, ready

    init(trusted: Bool, codexActive: Bool, aligned: Bool, visible: Bool, obstructed: Bool,
         hasQuota: Bool, quotaUnavailable: Bool) {
        if !trusted { self = .permission }
        else if !codexActive { self = .openCodex }
        else if !aligned || !visible { self = obstructed ? .blocked : .findingComposer }
        else if hasQuota { self = .ready }
        else { self = quotaUnavailable ? .unavailable : .reading }
    }

    var message: String {
        switch self {
        case .permission: return "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许「Codex 额度圆环」。授权后打开 Codex 的主会话。"
        case .openCodex: return "请打开 Codex，进入一条主会话。额度圆环会显示在输入框的原生圆环左边。"
        case .findingComposer: return "正在查找主会话的输入框。请让主会话留在前台，并确保输入框可见。"
        case .blocked: return "当前无法在主输入框旁显示。请试着收起右侧会话或拉宽 Codex 窗口。"
        case .reading: return "圆环已定位，正在读取额度。"
        case .unavailable: return "圆环已定位，暂时读不到额度。请检查 ChatGPT 登录状态和网络。"
        case .ready: return "额度圆环已显示在主会话输入框旁。"
        }
    }
}

final class QuotaSetupWindow: NSWindowController, NSWindowDelegate {
    private let message = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "", target: nil, action: nil)
    private var status: QuotaSetupStatus?
    var requestPermission: (() -> Void)?
    var openCodex: (() -> Void)?
    var refreshQuota: (() -> Void)?
    var onClose: (() -> Void)?

    init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 392, height: 152),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Codex 额度圆环设置"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: panel)
        panel.delegate = self

        let title = NSTextField(labelWithString: "在 Codex 中显示额度圆环")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        primary.target = self
        primary.action = #selector(performPrimaryAction)
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        let stack = NSStackView(views: [title, message, primary])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - 28))
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(_ status: QuotaSetupStatus) {
        guard self.status != status else { return }
        self.status = status
        message.stringValue = status.message
        primary.isHidden = false
        switch status {
        case .permission: primary.title = "启用辅助功能…"
        case .openCodex: primary.title = "打开 Codex"
        case .unavailable: primary.title = "重新读取额度"
        case .ready: primary.title = "完成"
        case .findingComposer, .blocked, .reading: primary.isHidden = true
        }
    }

    func showOpenError() {
        message.stringValue = "无法打开 Codex。请从「应用程序」手动打开已安装的 Codex 桌面版。"
    }

    @objc private func performPrimaryAction() {
        switch status {
        case .permission: requestPermission?()
        case .openCodex: openCodex?()
        case .unavailable: refreshQuota?()
        case .ready: close()
        default: break
        }
    }

    func windowWillClose(_ notification: Notification) { onClose?() }
}
