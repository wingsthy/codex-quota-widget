import AppKit

@main
struct QuotaInstaller {
    static func main() {
        let language = QuotaLanguage.system
        let payload = Bundle.main.resourceURL!.appendingPathComponent("Payload/Codex Quota Overlay.app")
        let installation = UserInstallation(home: FileManager.default.homeDirectoryForCurrentUser, manageService: true)
        let arguments = CommandLine.arguments
        if arguments.contains("--uninstall") {
            guard arguments.count == 2 else { exit(2) }
            do { try installation.uninstall(); print(language.text("额度圆环及其登录启动项已移除。", "Removed the quota indicator and its login entry.")) }
            catch { fputs(language.message(for: error) + "\n", stderr); exit(1) }
            return
        }
        let modeFlags = ["--codex", "--standalone-cli", "--desktop-cli"].filter { arguments.contains($0) }
        guard modeFlags.count <= 1 else {
            fputs(language.text("请只指定一种 CLI 来源。\n", "Specify only one CLI source.\n"), stderr)
            exit(2)
        }
        let selection: CodexCLISelection?
        if let index = arguments.firstIndex(of: "--codex") {
            guard arguments.indices.contains(index + 1), arguments[index + 1].hasPrefix("/") else {
                fputs(language.text("请为 --codex 提供 codex 可执行文件的绝对路径。\n", "Provide an absolute path to the codex executable for --codex.\n"), stderr)
                exit(2)
            }
            selection = .custom(arguments[index + 1])
        } else if modeFlags.first == "--desktop-cli" {
            selection = .desktop
        } else if modeFlags.first == "--standalone-cli" {
            selection = .standalone
        } else {
            selection = nil
        }
        if arguments.contains("--verify") {
            do { try UserInstallation.verify(payload, against: FileManager.default.fileExists(atPath: installation.app.path) ? installation.app : nil); print(language.text("安装内容和更新签名验证通过", "Installer payload and update signature verified.")) }
            catch { fputs("\(language.message(for: error))\n", stderr); exit(1) }
            return
        }
        if arguments.contains("--recover") {
            do {
                print(try installation.recoverInterrupted(payload: payload).message(in: language))
            } catch { fputs("\(language.message(for: error))\n", stderr); exit(1) }
            return
        }
        if arguments.contains("--check-cli") {
            do {
                let source = try installation.checkCLI(selection: selection)
                print(source.label(in: language) + language.text(" · Codex 已登录", " · Signed in to Codex"))
            } catch { fputs("\(language.message(for: error))\n", stderr); exit(1) }
            return
        }
        if arguments.contains("--install") {
            do {
                let result = try installation.install(payload: payload, selection: selection)
                print("Installed: \(installation.app.path)")
                if let backup = result.backup { print("Previous app retained: \(backup.path)") }
                print(result.source.label(in: language) + language.text(" · Codex 已登录", " · Signed in to Codex"))
                if let status = result.status { print(status.message(in: language)) }
                if let warning = result.maintenanceWarning { print(warning.displayed(in: language)) }
            } catch { fputs("\(language.message(for: error))\n", stderr); exit(1) }
            return
        }
        let app = NSApplication.shared
        let delegate = InstallerDelegate(payload: payload, installation: installation, initialSelection: selection, language: language)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class InstallerDelegate: NSObject, NSApplicationDelegate {
    let payload: URL
    let installation: UserInstallation
    var window: NSWindow!
    private var busy = false
    private let initialSelection: CodexCLISelection?
    private let language: QuotaLanguage
    private var customCLI: String?
    private let status = NSTextView()
    let sourceMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private let options = NSButton()
    private let sourceOptions = NSStackView()
    private let choose = NSButton()
    private let check = NSButton()
    private let cliHelp = NSButton()
    private let install = NSButton()
    private let privacySettings = NSButton()
    private let openIndicator = NSButton()
    private let cancelInstall = NSButton()
    private var firstOpenRequest: (app: URL, token: UUID, cancel: DispatchSemaphore)?

    init(payload: URL, installation: UserInstallation, initialSelection: CodexCLISelection?, language: QuotaLanguage) {
        self.payload = payload
        self.installation = installation
        self.initialSelection = initialSelection
        self.language = language
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 550, height: 430), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = language.text("安装 Codex 额度圆环", "Install Codex Quota Overlay")
        window.isReleasedWhenClosed = false
        let title = NSTextField(labelWithString: language.text("Codex 额度圆环", "Codex Quota Overlay"))
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        let instructions = installation.packagedDefaultSelection == .desktop
            ? language.text("先在 Codex 桌面版登录，再点击安装。装好后可在菜单栏查看额度，也可以开启辅助功能，让圆环跟随输入框。",
                            "Sign in to the Codex desktop app, then click Install. After setup, view quota in the menu bar or allow Accessibility to show the ring beside the composer.")
            : language.text("升级会沿用当前额度来源和显示设置。", "The update uses your current quota source and display settings.")
        let detail = NSTextField(wrappingLabelWithString: instructions + "\n\n" +
            language.text("安装到 ~/Applications，登录时启动。自签名 Beta · Apple 芯片 · macOS 13+ · 未公证",
                          "Installs in ~/Applications and starts at login. Self-signed Beta · Apple silicon · macOS 13+ · Not notarized"))
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        options.title = language.text("其他安装方式", "Other installation options")
        options.bezelStyle = .rounded
        options.setButtonType(.pushOnPushOff)
        options.target = self
        options.action = #selector(toggleOptions)
        check.title = language.text("检查登录", "Check sign-in")
        choose.title = language.text("选择 Codex CLI…", "Select Codex CLI…")
        cliHelp.title = language.text("CLI 安装帮助", "CLI help")
        install.target = self; install.action = #selector(performInstall)
        install.bezelStyle = .rounded; install.keyEquivalent = "\r"
        choose.target = self; choose.action = #selector(chooseCLI)
        choose.bezelStyle = .rounded
        check.target = self; check.action = #selector(checkLogin)
        check.bezelStyle = .rounded
        cliHelp.target = self; cliHelp.action = #selector(openCLIHelp)
        cliHelp.bezelStyle = .rounded
        sourceMenu.addItems(withTitles: [language.text("自动选择（优先沿用上次配置）", "Automatic (reuse previous settings)"), language.text("独立 CLI（默认账号目录）", "Standalone CLI (default account directory)"), language.text("客户端内置 CLI（默认账号目录）", "Bundled CLI (default account directory)")])
        sourceMenu.target = self
        sourceMenu.action = #selector(sourceChanged)
        switch initialSelection ?? installation.packagedDefaultSelection {
        case .automatic: sourceMenu.selectItem(at: 0)
        case .standalone: sourceMenu.selectItem(at: 1)
        case .desktop: sourceMenu.selectItem(at: 2)
        case .custom(let path): selectCustomCLI(path)
        }
        let sourceLabel = NSTextField(labelWithString: language.text("CLI 来源", "CLI source"))
        let sources = NSStackView(views: [sourceLabel, sourceMenu])
        sources.alignment = .centerY
        sources.spacing = 8
        status.font = .systemFont(ofSize: 12)
        status.isEditable = false
        status.isSelectable = true
        status.drawsBackground = false
        status.isVerticallyResizable = true
        status.autoresizingMask = [.width]
        status.textContainer?.widthTracksTextView = true
        let statusScroll = NSScrollView()
        statusScroll.drawsBackground = false
        statusScroll.hasVerticalScroller = true
        statusScroll.documentView = status
        openIndicator.title = language.text("打开额度圆环", "Open quota indicator")
        openIndicator.bezelStyle = .rounded
        openIndicator.target = self
        openIndicator.action = #selector(openForApproval)
        privacySettings.title = language.text("打开隐私与安全性", "Open Privacy & Security")
        privacySettings.bezelStyle = .rounded
        privacySettings.target = self
        privacySettings.action = #selector(openPrivacySettings)
        cancelInstall.title = language.text("取消安装", "Cancel installation")
        cancelInstall.bezelStyle = .rounded
        cancelInstall.target = self
        cancelInstall.action = #selector(cancelFirstOpen)
        let advancedActions = NSStackView(views: [check, choose, cliHelp])
        sourceOptions.orientation = .vertical
        sourceOptions.alignment = .leading
        sourceOptions.addArrangedSubview(sources)
        sourceOptions.addArrangedSubview(advancedActions)
        options.state = initialSelection == nil ? .off : .on
        updateSourceControls()
        let actions = NSStackView(views: [install, options, openIndicator, privacySettings, cancelInstall])
        actions.spacing = 8
        showFirstOpenActions(false)
        let stack = NSStackView(views: [title, detail, actions, sourceOptions, statusScroll])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 28),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stack.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor, constant: -24),
            statusScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 72)
        ])
        window.center(); window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        recoverInterruptedInstallation()
    }

    private func recoverInterruptedInstallation() {
        guard installation.hasInterruptedInstallation else { return }
        setBusy(true)
        showStatus(language.text("正在恢复上次中断的安装…", "Recovering the interrupted installation…"))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { try installation.recoverInterrupted(payload: payload) }
            DispatchQueue.main.async { [self] in
                setBusy(false)
                switch result {
                case .success(.none): showStatus("")
                case .success(let recovery): updateSourceControls(); showStatus(recovery.message(in: language))
                case .failure(let error): showStatus(language.message(for: error))
                }
            }
        }
    }

    @objc private func toggleOptions() {
        updateSourceControls()
        showStatus("")
    }

    private func updateSourceControls() {
        sourceOptions.isHidden = options.state == .off
        if options.state == .off {
            install.title = installation.packagedDefaultSelection == .desktop
                ? language.text("安装额度圆环", "Install Quota Indicator")
                : language.text("沿用现有配置升级", "Update using existing settings")
        } else {
            install.title = language.text("检查并安装", "Check and install")
        }
    }

    private var selectedSource: CodexCLISelection? {
        guard options.state == .on else { return nil }
        switch sourceMenu.indexOfSelectedItem {
        case 1: return .standalone
        case 2: return .desktop
        case 3: return customCLI.map(CodexCLISelection.custom) ?? .automatic
        default: return .automatic
        }
    }

    private func selectCustomCLI(_ path: String) {
        customCLI = path
        if sourceMenu.numberOfItems == 3 { sourceMenu.addItem(withTitle: language.text("自选 CLI", "Selected CLI")) }
        sourceMenu.selectItem(at: 3)
        sourceChanged()
    }

    @objc private func sourceChanged() {
        sourceMenu.toolTip = sourceMenu.indexOfSelectedItem == 3 ? customCLI : nil
        showStatus("")
    }

    private func showStatus(_ message: String) {
        status.string = message
        status.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func setBusy(_ value: Bool) {
        busy = value
        window.standardWindowButton(.closeButton)?.isEnabled = !value
        options.isEnabled = !value
        install.isEnabled = !value
        check.isEnabled = !value
        choose.isEnabled = !value
        sourceMenu.isEnabled = !value
    }

    private func showFirstOpenActions(_ visible: Bool) {
        install.isHidden = visible
        options.isHidden = visible
        sourceOptions.isHidden = visible || options.state == .off
        openIndicator.isHidden = !visible
        privacySettings.isHidden = !visible
        cancelInstall.isHidden = !visible
    }

    @objc func openCLIHelp() {
        NSWorkspace.shared.open(URL(string: "https://learn.chatgpt.com/docs/codex/cli")!)
    }

    @objc func chooseCLI() {
        let panel = NSOpenPanel()
        panel.message = language.text("选择 codex 可执行文件。可在终端运行 command -v codex 查看路径。", "Choose the codex executable. To locate it, run command -v codex in Terminal.")
        panel.prompt = language.text("选择", "Select")
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            self.selectCustomCLI(url.path)
        }
    }

    @objc private func checkLogin() {
        guard !busy else { return }
        let selection = selectedSource
        setBusy(true)
        showStatus(language.text("正在检查 Codex CLI 和登录…", "Checking the Codex CLI and sign-in…"))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { try installation.checkCLI(selection: selection) }
            DispatchQueue.main.async { [self] in
                setBusy(false)
                switch result {
                case .success(let source): showStatus(source.label(in: language) + language.text(" · Codex 已登录", " · Signed in to Codex"))
                case .failure(let error): showStatus(language.message(for: error))
                }
            }
        }
    }

    @objc func performInstall() {
        guard !busy else { return }
        let selection = selectedSource
        setBusy(true)
        showStatus(language.text("正在检查登录状态并验证安装包…", "Checking sign-in and verifying the installation package…"))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { try installation.install(payload: payload, selection: selection, firstOpen: awaitFirstOpen) }
            DispatchQueue.main.async { [self] in
                firstOpenRequest = nil
                showFirstOpenActions(false)
                setBusy(false)
                switch result {
                case .success(let installed):
                    options.isHidden = true
                    sourceOptions.isHidden = true
                    check.isEnabled = false
                    choose.isEnabled = false
                    sourceMenu.isEnabled = false
                    let source = language.text("额度来源 ", "Quota source ") + installed.source.label(in: language)
                    let result = installed.status?.message(in: language) ?? language.text("组件已完成安装。", "The indicator was installed.")
                    showStatus([source, result, installed.status?.detail(in: language), installed.maintenanceWarning?.displayed(in: language)].compactMap { $0 }.joined(separator: "\n"))
                    install.title = language.text("查看显示状态", "Show status")
                    install.action = #selector(openSetup)
                case .failure(let error):
                    showStatus(language.message(for: error))
                }
            }
        }
    }

    private func awaitFirstOpen(at app: URL, token: UUID, confirmed: () throws -> Bool) throws {
        let cancel = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [self] in
            firstOpenRequest = (app, token, cancel)
            showFirstOpenActions(true)
            openIndicator.isEnabled = true
            openForApproval()
        }
        let deadline = DispatchTime.now() + .seconds(180)
        while DispatchTime.now() < deadline {
            if try confirmed() {
                DispatchQueue.main.async { [self] in
                    firstOpenRequest = nil
                    showFirstOpenActions(false)
                    showStatus(language.text("已确认首次打开，正在验证组件启动…", "First open confirmed. Verifying indicator startup…"))
                }
                return
            }
            if cancel.wait(timeout: min(deadline, .now() + .milliseconds(250))) == .success {
                throw InstallFailure("已取消首次打开。", "First open was cancelled.")
            }
        }
        throw InstallFailure("等待首次打开超时。请再次点击安装按钮。", "First open timed out. Click the install button to try again.")
    }

    @objc private func openForApproval() {
        guard let request = firstOpenRequest, openIndicator.isEnabled else { return }
        openIndicator.isEnabled = false
        showStatus(language.text("正在等待 macOS 打开「Codex Quota Overlay」。如果提示无法验证开发者，请核对下载来源与校验值，点「打开隐私与安全性」，找到该圆环并选择「仍要打开」。若安装器仍在等待，请返回点「打开额度圆环」。若系统报告已损坏或含恶意软件，请取消安装。",
                                 "Waiting for macOS to open Codex Quota Overlay. If the developer can’t be verified, check the download source and checksum. Choose Open Privacy & Security, find Codex Quota Overlay, and select Open Anyway. If setup is still waiting, return and click Open quota indicator. Cancel if macOS reports damage or malware."))
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [QuotaFirstOpen.argument(for: request.token)]
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.openApplication(at: request.app, configuration: configuration)
        // Launch Services may defer its callback until the system prompt closes.
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            guard let self, self.firstOpenRequest?.cancel === request.cancel else { return }
            self.openIndicator.isEnabled = true
        }
    }

    @objc private func openPrivacySettings() {
        let privacy = URL(string: "x-apple.systempreferences:com.apple.preference.security")!
        if !NSWorkspace.shared.open(privacy) {
            showStatus(language.text("请从苹果菜单打开「系统设置 → 隐私与安全性」，找到 Codex Quota Overlay 的首次打开提示。",
                                     "Open System Settings from the Apple menu, choose Privacy & Security, and look for the first-open notice for Codex Quota Overlay."))
        }
    }

    @objc private func cancelFirstOpen() {
        firstOpenRequest?.cancel.signal()
        firstOpenRequest = nil
        showFirstOpenActions(false)
        showStatus(language.text("正在撤销本次安装…", "Rolling back the installation…"))
    }

    @objc private func openSetup() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--show-setup"]
        NSWorkspace.shared.openApplication(at: installation.app, configuration: configuration) { [weak self] _, error in
            if error != nil {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.showStatus(self.language.text("无法打开显示状态。请从 ~/Applications 打开「Codex 额度圆环」，并查看系统是否提示允许打开。", "Could not open the status window. Open Codex Quota Overlay from ~/Applications and follow any macOS prompts."))
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { busy ? .terminateCancel : .terminateNow }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
