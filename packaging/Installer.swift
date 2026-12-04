import AppKit

@main
struct QuotaInstaller {
    static func main() {
        let payload = Bundle.main.resourceURL!.appendingPathComponent("Payload/Codex Quota Overlay.app")
        let installation = UserInstallation(home: FileManager.default.homeDirectoryForCurrentUser, manageService: true)
        let arguments = CommandLine.arguments
        var selectedCLI: String?
        if let index = arguments.firstIndex(of: "--codex") {
            guard arguments.indices.contains(index + 1), arguments[index + 1].hasPrefix("/") else {
                fputs("请为 --codex 提供 codex 可执行文件的绝对路径。\n", stderr)
                exit(2)
            }
            selectedCLI = arguments[index + 1]
        }
        if arguments.contains("--verify") {
            do { try UserInstallation.verify(payload, against: FileManager.default.fileExists(atPath: installation.app.path) ? installation.app : nil); print("安装内容和更新签名验证通过") }
            catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if arguments.contains("--check-cli") {
            do {
                try installation.checkCLI(selectedCLI: selectedCLI)
                print("Codex CLI 和 ChatGPT 登录检查通过")
            } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if arguments.contains("--install") {
            do {
                let backup = try installation.install(payload: payload, selectedCLI: selectedCLI)
                print("Installed: \(installation.app.path)")
                if let backup { print("Previous app retained: \(backup.path)") }
            } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        let app = NSApplication.shared
        let delegate = InstallerDelegate(payload: payload, installation: installation, selectedCLI: selectedCLI)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class InstallerDelegate: NSObject, NSApplicationDelegate {
    let payload: URL
    let installation: UserInstallation
    var window: NSWindow!
    var installing = false
    var selectedCLI: String?
    let status = NSTextField(wrappingLabelWithString: "")
    let selection = NSTextField(labelWithString: "自动查找 Codex CLI")
    let choose = NSButton(title: "选择 Codex CLI…", target: nil, action: nil)
    let cliHelp = NSButton(title: "CLI 安装帮助", target: nil, action: nil)
    let install = NSButton(title: "检查并安装", target: nil, action: nil)

    init(payload: URL, installation: UserInstallation, selectedCLI: String?) {
        self.payload = payload; self.installation = installation
        self.selectedCLI = selectedCLI
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 390), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "安装 Codex 额度圆环"
        window.isReleasedWhenClosed = false
        let title = NSTextField(labelWithString: "Codex 额度圆环")
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: "自签名 Beta · Apple 芯片 · macOS 13+ · 未公证\n\n安装到 ~/Applications，并设置当前用户登录启动。\n内置私有 Python，首次使用需允许辅助功能。\n支持独立 CLI 或桌面 App 自带的 Codex，安装前检查 ChatGPT 登录。")
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        install.target = self; install.action = #selector(performInstall)
        install.bezelStyle = .rounded; install.keyEquivalent = "\r"
        choose.target = self; choose.action = #selector(chooseCLI)
        choose.bezelStyle = .rounded
        cliHelp.target = self; cliHelp.action = #selector(openCLIHelp)
        cliHelp.bezelStyle = .rounded
        selection.lineBreakMode = .byTruncatingMiddle
        selection.font = .systemFont(ofSize: 12)
        updateCLISelection()
        status.font = .systemFont(ofSize: 12)
        status.maximumNumberOfLines = 4
        let actions = NSStackView(views: [install, choose, cliHelp])
        actions.spacing = 8
        let stack = NSStackView(views: [title, detail, selection, actions, status])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 28),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            selection.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        window.center(); window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateCLISelection() {
        selection.stringValue = selectedCLI ?? "自动查找 Codex CLI"
        selection.toolTip = selectedCLI
    }

    @objc func openCLIHelp() {
        NSWorkspace.shared.open(URL(string: "https://learn.chatgpt.com/docs/codex/cli")!)
    }

    @objc func chooseCLI() {
        let panel = NSOpenPanel()
        panel.message = "选择 codex 可执行文件。可在终端运行 command -v codex 查看路径。"
        panel.prompt = "选择"
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            self.selectedCLI = url.path
            self.updateCLISelection()
            self.status.stringValue = ""
            self.status.toolTip = nil
        }
    }

    @objc func performInstall() {
        installing = true
        window.standardWindowButton(.closeButton)?.isEnabled = false
        install.isEnabled = false
        choose.isEnabled = false
        status.stringValue = "正在检查 Codex CLI、登录和应用签名…"
        status.toolTip = nil
        let selectedCLI = self.selectedCLI
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { try installation.install(payload: payload, selectedCLI: selectedCLI) }
            DispatchQueue.main.async { [self] in
                installing = false
                window.standardWindowButton(.closeButton)?.isEnabled = true
                switch result {
                case .success(let backup):
                    if backup == nil {
                        status.stringValue = "安装完成。请在「Codex 额度圆环设置」中完成授权并确认圆环已显示。"
                        install.title = "打开设置窗口"
                        install.action = #selector(openSetup)
                        install.isEnabled = true
                    } else {
                        status.stringValue = "更新完成。打开 Codex 主会话即可查看额度圆环。"
                        install.title = "已安装"
                    }
                case .failure(let error):
                    status.stringValue = error.localizedDescription; status.toolTip = error.localizedDescription
                    install.isEnabled = true
                    choose.isEnabled = true
                }
            }
        }
    }

    @objc private func openSetup() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--show-setup"]
        NSWorkspace.shared.openApplication(at: installation.app, configuration: configuration) { [weak self] _, error in
            if error != nil {
                DispatchQueue.main.async {
                    self?.status.stringValue = "无法打开设置窗口。请从 ~/Applications 打开「Codex 额度圆环」，并查看系统是否提示允许打开。"
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { installing ? .terminateCancel : .terminateNow }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
