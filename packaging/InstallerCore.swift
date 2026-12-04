import Foundation
import AppKit
import Darwin

struct InstallFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum CodexPreflight {
    static func check(environment: [String: String], timeout: TimeInterval = 5) throws {
        guard let path = environment["CODEX_QUOTA_CODEX"] else {
            throw InstallFailure(message: "找不到 Codex CLI。请先安装并登录 ChatGPT 桌面版，或按「CLI 安装帮助」安装独立 CLI。已安装在自定义目录时，可点「选择 Codex CLI…」。")
        }
        let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard path.hasPrefix("/"),
              (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: path) else {
            throw InstallFailure(message: "当前 Codex CLI 路径不可用，请重新选择可执行文件。")
        }
        let version = try run(path, ["--version"], environment: environment, timeout: timeout)
        guard version.status == 0, version.output.split(whereSeparator: \.isNewline).contains(where: {
            $0.range(of: #"^codex-cli [0-9][0-9A-Za-z.+-]*$"#, options: .regularExpression) != nil
        }) else {
            throw InstallFailure(message: "无法运行 Codex CLI。请确认选中的是 codex 可执行文件，并尝试在终端运行 codex --version。")
        }
        let login = try run(path, ["login", "status"], environment: environment, timeout: timeout)
        let status = login.output.lowercased()
        if login.status == 0 && status.contains("logged in using chatgpt") { return }
        if login.status == 0 && status.contains("api key") {
            throw InstallFailure(message: "当前 CLI 使用 API Key 登录。请用 ChatGPT 账号登录 Codex CLI 后重试。")
        }
        if status.contains("not logged in") {
            throw InstallFailure(message: "Codex CLI 尚未登录。请在终端运行 codex login，使用 ChatGPT 账号登录后重试。")
        }
        throw InstallFailure(message: "无法确认 Codex CLI 的 ChatGPT 登录状态。请在终端检查 codex login status 后重试。")
    }

    private static func run(_ path: String, _ arguments: [String], environment: [String: String],
                            timeout: TimeInterval) throws -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe(), ended = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        // Use the same explicit CLI path, PATH and account directory as the LaunchAgent.
        // A terminal's API key, language or Python environment cannot affect the check.
        let inherited = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "LOGNAME", "TMPDIR"].contains($0.key) }
        process.environment = inherited.merging(environment) { _, value in value }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() }
        catch { throw InstallFailure(message: "无法启动 Codex CLI，请重新选择可执行文件。") }
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if ended.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = ended.wait(timeout: .now() + 0.25)
            }
            throw InstallFailure(message: "Codex CLI 检查超时。请确认终端中的 CLI 能正常运行后重试。")
        }
        // Consume only a bounded prefix and never store, print or display raw CLI output.
        // Nonblocking read avoids waiting for EOF from a wrapper's child process.
        let handle = pipe.fileHandleForReading
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { return (process.terminationStatus, "") }
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        return (process.terminationStatus, String(decoding: bytes.prefix(max(0, count)), as: UTF8.self))
    }
}

struct UserInstallation {
    static let label = "com.wingsthy.codex.quotaoverlay"
    let home: URL
    let manageService: Bool
    var app: URL { home.appendingPathComponent("Applications/Codex Quota Overlay.app") }
    var agent: URL { home.appendingPathComponent("Library/LaunchAgents/\(Self.label).plist") }
    var support: URL { home.appendingPathComponent("Library/Application Support/Codex Quota Overlay") }
    private var domain: String { "gui/\(getuid())" }
    private let fm = FileManager.default

    @discardableResult
    static func run(_ executable: String, _ arguments: [String], allowFailure: Bool = false) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard allowFailure || process.terminationStatus == 0 else {
            // No environment, account content or keychain data is included.
            throw InstallFailure(message: "\(URL(fileURLWithPath: executable).lastPathComponent) 失败（\(process.terminationStatus)）：\(text.prefix(1200))")
        }
        return text
    }

    static func bundleInfo(_ app: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw InstallFailure(message: "应用信息无效。")
        }
        return info
    }

    static func verify(_ payload: URL, against existing: URL? = nil) throws {
        let info = try bundleInfo(payload)
        guard info["CFBundleIdentifier"] as? String == label,
              info["QuotaBundledPython"] as? Bool == true else {
            throw InstallFailure(message: "安装内容不是带私有 Python 的额度组件。")
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", payload.path])
        let python = payload.appendingPathComponent("Contents/Resources/Python/bin/python3")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw InstallFailure(message: "私有 Python 缺失，请重新下载安装包。")
        }
        if let existing {
            guard try bundleInfo(existing)["CFBundleIdentifier"] as? String == label else {
                throw InstallFailure(message: "目标位置存在其他应用，未替换。")
            }
            let text = try run("/usr/bin/codesign", ["-d", "-r-", existing.path])
            guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("designated => ") }) else {
                throw InstallFailure(message: "无法确认原应用签名，未替换原应用。")
            }
            let requirement = String(line.dropFirst("designated => ".count))
            do {
                try run("/usr/bin/codesign", ["--verify", "--strict", "--test-requirement", "=\(requirement)", payload.path])
            } catch {
                throw InstallFailure(message: "更新包与原应用签名身份不同。为保留原授权，安装已停止。")
            }
        }
    }

    private func previousAgent(_ data: Data?) -> [String: Any]? {
        data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }

    static func desktopCLI(in app: URL, verify: (URL) -> Bool) -> URL? {
        guard (try? bundleInfo(app)["CFBundleIdentifier"] as? String) == "com.openai.codex" else { return nil }
        let root = app.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let paths = ["Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex", "Contents/Resources/codex"]
        return paths.lazy.map { app.appendingPathComponent($0) }.first { path in
            let resolved = path.standardizedFileURL.resolvingSymlinksInPath()
            return resolved.path.hasPrefix(root)
                && (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && FileManager.default.isExecutableFile(atPath: path.path)
                && verify(resolved)
        }
    }

    private func installedDesktopCLI() -> URL? {
        let identifier = "com.openai.codex"
        let candidates = [NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
                          URL(fileURLWithPath: "/Applications/ChatGPT.app"),
                          URL(fileURLWithPath: "/Applications/Codex.app"),
                          home.appendingPathComponent("Applications/ChatGPT.app"),
                          home.appendingPathComponent("Applications/Codex.app")].compactMap { $0 }
        var seen = Set<URL>()
        for app in candidates where seen.insert(app.standardizedFileURL.resolvingSymlinksInPath()).inserted {
            let cli = Self.desktopCLI(in: app) { executable in
                // Verify OpenAI's Apple-issued signing identity before automatically running bundled code.
                let requirement = #"=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
                return (try? Self.run("/usr/bin/codesign", ["--verify", "--strict", "--test-requirement", requirement, executable.path])) != nil
            }
            if let cli { return cli }
        }
        return nil
    }

    func environment(previous: [String: Any]?, selectedCLI: String? = nil) -> [String: String] {
        let old = previous?["EnvironmentVariables"] as? [String: String] ?? [:]
        var env: [String: String] = [:]
        // Preserve explicit account/CLI selection. Never import host Python settings.
        for key in ["CODEX_QUOTA_CODEX", "CODEX_HOME"] {
            if let value = old[key], value.hasPrefix("/") { env[key] = value }
        }
        if let selectedCLI { env["CODEX_QUOTA_CODEX"] = selectedCLI }
        if env["CODEX_QUOTA_CODEX"] == nil {
            for path in [home.appendingPathComponent(".local/bin/codex").path, "/opt/homebrew/bin/codex", "/usr/local/bin/codex"] {
                if fm.isExecutableFile(atPath: path) { env["CODEX_QUOTA_CODEX"] = path; break }
            }
            if env["CODEX_QUOTA_CODEX"] == nil { env["CODEX_QUOTA_CODEX"] = installedDesktopCLI()?.path }
        }
        // npm launchers can require a node executable alongside codex. Finder
        // does not inherit the terminal's full PATH, so save the chosen directory.
        if let path = env["CODEX_QUOTA_CODEX"], path.hasPrefix("/") {
            let bin = URL(fileURLWithPath: path).deletingLastPathComponent().path
            let system = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            env["PATH"] = ([bin] + system.filter { $0 != bin }).joined(separator: ":")
        }
        return env
    }

    func checkCLI(selectedCLI: String? = nil) throws {
        let previous = previousAgent(try? Data(contentsOf: agent))
        try CodexPreflight.check(environment: environment(previous: previous, selectedCLI: selectedCLI))
    }

    private func agentData(environment: [String: String], firstInstall: Bool) throws -> Data {
        var arguments = [app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path]
        if firstInstall { arguments.append("--first-run-setup=\(UUID().uuidString)") }
        let plist: [String: Any] = [
            "Label": Self.label, "ProgramArguments": arguments,
            "RunAtLoad": true, "KeepAlive": ["SuccessfulExit": false], "ThrottleInterval": 30,
            "LimitLoadToSessionType": "Aqua", "EnvironmentVariables": environment
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// All verification and staging finish before stopping the current component.
    /// Settings, credentials, Signing and TCC are never changed.
    func install(payload: URL, selectedCLI: String? = nil) throws -> URL? {
        let existing = fm.fileExists(atPath: app.path) ? app : nil
        try Self.verify(payload, against: existing)
        let oldAgent = try? Data(contentsOf: agent)
        let environment = environment(previous: previousAgent(oldAgent), selectedCLI: selectedCLI)
        try CodexPreflight.check(environment: environment)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        let lock = support.appendingPathComponent("install.lock")
        do { try fm.createDirectory(at: lock, withIntermediateDirectories: false) }
        catch { throw InstallFailure(message: "已有安装正在进行；请等待完成。") }
        defer { try? fm.removeItem(at: lock) }
        guard (try? Data(contentsOf: agent)) == oldAgent else {
            throw InstallFailure(message: "检查期间启动配置有变化，请重新安装。")
        }
        try fm.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        let newAgent = try agentData(environment: environment, firstInstall: existing == nil)
        let stage = app.deletingLastPathComponent().appendingPathComponent(".quota-install-\(UUID().uuidString).app")
        defer { try? fm.removeItem(at: stage) }
        try Self.run("/usr/bin/ditto", [payload.path, stage.path])
        try Self.verify(stage, against: existing)
        let backup = existing.map { _ in URL(fileURLWithPath: app.path + ".backup-" + UUID().uuidString) }
        var stopped = false, moved = false, replaced = false
        let service = manageService ? try Self.run("/bin/launchctl", ["print", "\(domain)/\(Self.label)"], allowFailure: true) : ""
        if manageService {
            let managedPID = service.split(separator: "\n").compactMap { line -> Int32? in
                let parts = line.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "pid" else { return nil }
                return Int32(parts[1].trimmingCharacters(in: .whitespaces))
            }.first
            let unmanaged = NSRunningApplication.runningApplications(withBundleIdentifier: Self.label)
                .contains { $0.processIdentifier != managedPID }
            guard !unmanaged else {
                throw InstallFailure(message: "发现手动启动的旧额度组件，请先从它的右键菜单退出，再安装。未停止或替换原组件。")
            }
        }
        do {
            if manageService {
                if service.contains("state =") {
                    try Self.run("/bin/launchctl", ["bootout", "\(domain)/\(Self.label)"])
                    stopped = true
                }
            }
            if let backup { try fm.moveItem(at: app, to: backup); moved = true }
            try fm.moveItem(at: stage, to: app); replaced = true
            try newAgent.write(to: agent, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agent.path)
            if manageService {
                try Self.run("/bin/launchctl", ["bootstrap", domain, agent.path])
                try Self.run("/bin/launchctl", ["print", "\(domain)/\(Self.label)"])
            }
        } catch {
            if manageService { _ = try? Self.run("/bin/launchctl", ["bootout", "\(domain)/\(Self.label)"], allowFailure: true) }
            if replaced { try? fm.removeItem(at: app) }
            if moved, let backup { try? fm.moveItem(at: backup, to: app) }
            if let oldAgent { try? oldAgent.write(to: agent, options: .atomic) }
            else { try? fm.removeItem(at: agent) }
            if stopped, oldAgent != nil { _ = try? Self.run("/bin/launchctl", ["bootstrap", domain, agent.path]) }
            throw error
        }
        return backup
    }
}
