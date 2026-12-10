import Foundation
import AppKit
import Darwin
import CryptoKit
import Security

enum FirstOpenProcess {
    static func ownsInvocation(_ arguments: [String], token: UUID, installedExecutable: Bool) -> Bool {
        let requests = QuotaFirstOpen.requests(in: arguments)
        if !requests.isEmpty {
            return requests == [QuotaFirstOpen.argument(for: token)] && QuotaLaunchStatus.token(in: arguments) == nil
        }
        // Open Anyway can relaunch the installed app with only a Finder process serial number.
        return installedExecutable && (arguments.isEmpty ||
            (arguments.count == 1 && arguments[0].hasPrefix("-psn_")))
    }

    static func stop(bundleID: String, token: UUID, hash: String, executable: URL) throws {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            let pid = app.processIdentifier
            guard pid > 0, !app.isTerminated, let path = app.executableURL,
                  let arguments = arguments(of: pid),
                  ownsInvocation(arguments, token: token, installedExecutable:
                      path.resolvingSymlinksInPath() == executable.resolvingSymlinksInPath()),
                  codeHash(pid: pid) == hash else { continue }
            // AppKit keeps the identity of this application even if its PID is later reused.
            _ = app.forceTerminate()
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            func exited() -> Bool { app.isTerminated || (kill(pid, 0) != 0 && errno == ESRCH) }
            while !exited(), ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
            guard exited() else {
                throw InstallFailure("本次安装的首次打开进程尚未退出。", "This installation’s first-open process is still running.")
            }
        }
    }

    private static func arguments(of pid: pid_t) -> [String]? {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, (5...1_048_576).contains(size) else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&query, 3, &bytes, &size, nil, 0) == 0, (5...bytes.count).contains(size) else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard (1...1024).contains(count), let pathEnd = bytes[4..<size].firstIndex(of: 0) else { return nil }
        var index = pathEnd + 1
        while index < size, bytes[index] == 0 { index += 1 }
        // Read argv after argv[0]. Environment strings follow argc and are never decoded.
        var arguments: [String] = []
        for position in 0..<count {
            guard index < size, let end = bytes[index..<size].firstIndex(of: 0) else { return nil }
            if position > 0 {
                guard let argument = String(bytes: bytes[index..<end], encoding: .utf8) else { return nil }
                arguments.append(argument)
            }
            index = end + 1
        }
        return arguments
    }

    private static func codeHash(pid: pid_t) -> String? {
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else { return nil }
        return QuotaProcessSignature.validatedHash(of: guest)
    }
}

struct InstallationService {
    struct Status {
        let registered: Bool
        let pid: Int32?
        var program: String? = nil
    }
    let inspect: () throws -> Status
    let stop: () throws -> Void
    let start: (URL, Bool) throws -> Void
    let hasUnmanagedInstance: (Int32?) -> Bool
    let processMatches: (Int32, URL) -> Bool

    static func launchd(domain: String, label: String, strictInspection: Bool = false,
                        hasUnmanagedInstance: @escaping (Int32?) -> Bool,
                        processMatches: @escaping (Int32, URL) -> Bool) -> Self {
        let target = "\(domain)/\(label)"
        let inspect: () throws -> Status = {
            let text = try UserInstallation.run("/bin/launchctl", ["print", target], allowFailure: true)
            let registered = text.contains("state =")
            if strictInspection && !registered && !text.contains("Could not find service") {
                throw InstallFailure("无法确认登录启动项的状态。", "Could not verify the login service state.")
            }
            let pid = text.split(separator: "\n").compactMap { line -> Int32? in
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return parts.count == 2 && parts[0] == "pid" ? Int32(parts[1]) : nil
            }.first
            let program = text.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix("program = ") }.map { String($0.dropFirst("program = ".count)) }
            return .init(registered: registered, pid: pid, program: program)
        }
        return Self(inspect: inspect, stop: {
            let previousPID = try inspect().pid
            try UserInstallation.run("/bin/launchctl", ["bootout", target])
            if let previousPID, previousPID > 0 {
                func isAlive() -> Bool { kill(previousPID, 0) == 0 || errno == EPERM }
                let deadline = ProcessInfo.processInfo.systemUptime + 2
                while isAlive(), ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                guard !isAlive() else {
                    throw InstallFailure("受管进程尚未退出，无法安全替换应用。", "The managed process is still running. The app cannot be replaced safely.")
                }
            }
        }, start: { plist, startNow in
            let data = try Data(contentsOf: plist)
            guard let configuration = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  configuration["Label"] as? String == label else {
                throw InstallFailure("启动配置与服务标识不一致。", "The launch configuration does not match the service identifier.")
            }
            if startNow {
                try UserInstallation.run("/bin/launchctl", ["bootstrap", domain, plist.path])
                if !QuotaLoginStartup.enabled(in: configuration) {
                    try UserInstallation.run("/bin/launchctl", ["kickstart", target])
                }
            } else {
                try bootstrapIdle(configuration, domain: domain)
            }
        }, hasUnmanagedInstance: hasUnmanagedInstance, processMatches: processMatches)
    }

    private static func bootstrapIdle(_ configuration: [String: Any], domain: String) throws {
        // Preserve the previous job's idle state in this session. Its original
        // plist remains on disk for launchd to load on the next login.
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("quota-idle-launch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        var idle = configuration
        QuotaLoginStartup.configure(false, in: &idle)
        let plist = directory.appendingPathComponent("idle.plist")
        let data = try PropertyListSerialization.data(fromPropertyList: idle, format: .xml, options: 0)
        try data.write(to: plist, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plist.path)
        try UserInstallation.run("/bin/launchctl", ["bootstrap", domain, plist.path])
    }
}

enum InstallationStage: String {
    case stop = "停止原组件"
    case backup = "备份原应用"
    case replace = "替换应用"
    case firstOpen = "验证首次打开"
    case agent = "写入启动配置"
    case permissions = "设置启动配置权限"
    case bootstrap = "启动组件"
    case verify = "验证组件启动"
    case restoreApp = "恢复原应用"
    case restoreAgent = "恢复启动配置"
    case restoreService = "恢复原服务"
    case commit = "确认安装完成"
    case maintainBackups = "整理安装备份"

    func failure(in language: QuotaLanguage, causedBy error: Error) -> String {
        let english: String
        switch self {
        case .stop: english = "Could not stop the previous indicator."
        case .backup: english = "Could not back up the previous app."
        case .replace: english = "Could not replace the app."
        case .firstOpen: english = "Could not confirm the first open."
        case .agent: english = "Could not write the launch configuration."
        case .permissions: english = "Could not set launch configuration permissions."
        case .bootstrap: english = "Could not start the indicator."
        case .verify: english = "Could not verify startup."
        case .restoreApp: english = "Could not restore the previous app."
        case .restoreAgent: english = "Could not restore the launch configuration."
        case .restoreService: english = "Could not restore the previous service."
        case .commit: english = "Could not confirm installation."
        case .maintainBackups: english = "Could not finish backup maintenance."
        }
        return language.text("\(rawValue)失败。", english + " ") + language.message(for: error)
    }
}

struct InstallationResult {
    let backup: URL?
    let source: CodexCLIConfiguration.Source
    let status: QuotaLaunchStatus?
    let maintenanceWarning: QuotaText?
}

enum InstallationRecovery: Equatable {
    case none
    case rolledBack
    case committed(maintenanceWarning: QuotaText?)

    func message(in language: QuotaLanguage) -> String {
        switch self {
        case .none:
            return language.text("没有待恢复的安装。", "No interrupted installation to recover.")
        case .rolledBack:
            return language.text("已恢复上次中断安装前的状态。", "Restored the state before the interrupted installation.")
        case .committed(let warning):
            let message = language.text("上次升级已提交，已保留安装的版本。", "The previous upgrade had already committed. The installed version was kept.")
            if let warning { return message + "\n" + warning.displayed(in: language) }
            return message + language.text("备份整理已完成。", " Backup maintenance is complete.")
        }
    }
}

struct UserInstallation {
    struct SourceConfiguration {
        let python: String
        let preferSavedPython: Bool
        let cliOnPath: String?
        let accountDirectory: String?
    }

    static let label = "com.wingsthy.codex.quotaoverlay"
    let home: URL
    let manageService: Bool
    private let source: SourceConfiguration?
    var app: URL { home.appendingPathComponent("Applications/Codex Quota Overlay.app") }
    var agent: URL { home.appendingPathComponent("Library/LaunchAgents/\(Self.label).plist") }
    var support: URL { home.appendingPathComponent("Library/Application Support/Codex Quota Overlay") }
    private var domain: String { "gui/\(getuid())" }
    private let fm = FileManager.default

    init(home: URL, manageService: Bool, source: SourceConfiguration? = nil) {
        self.home = home
        self.manageService = manageService
        self.source = source
    }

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
            let command = URL(fileURLWithPath: executable).lastPathComponent
            let code = process.terminationStatus
            throw InstallFailure("\(command) 失败（\(code)）。\(text.prefix(1200))",
                                 "\(command) failed with exit code \(code). \(text.prefix(1200))")
        }
        return text
    }

    static func bundleInfo(_ app: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw InstallFailure("应用信息无效。", "The app’s bundle information is invalid.")
        }
        return info
    }

    static func verify(_ payload: URL, against existing: URL? = nil, bundled: Bool = true) throws {
        let info = try bundleInfo(payload)
        guard info["CFBundleIdentifier"] as? String == label,
              (info["QuotaBundledPython"] as? Bool == true) == bundled else {
            throw InstallFailure("安装内容与额度组件的运行时类型不匹配。", "The payload does not match the quota indicator’s expected runtime.")
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", payload.path])
        let python = payload.appendingPathComponent("Contents/Resources/Python/bin/python3")
        if bundled, !FileManager.default.isExecutableFile(atPath: python.path) {
            throw InstallFailure("私有 Python 缺失，请重新下载安装包。", "The bundled Python runtime is missing. Download the installer again.")
        }
        if let existing {
            guard try bundleInfo(existing)["CFBundleIdentifier"] as? String == label else {
                throw InstallFailure("目标位置存在其他应用，未替换。", "Another app occupies the installation destination. It was left in place.")
            }
            let text = try run("/usr/bin/codesign", ["-d", "-r-", existing.path])
            guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("designated => ") }) else {
                throw InstallFailure("无法确认原应用签名，未替换原应用。", "The existing app’s signature could not be verified. The existing app was left in place.")
            }
            let requirement = String(line.dropFirst("designated => ".count))
            do {
                try run("/usr/bin/codesign", ["--verify", "--strict", "--test-requirement", "=\(requirement)", payload.path])
            } catch {
                throw InstallFailure("更新包与原应用签名身份不同。为保留原授权，安装已停止。", "The update and existing app have different signing identities. Installation stopped to preserve existing permissions.")
            }
        }
    }

    private func verifyPayload(_ payload: URL, against previous: URL? = nil) throws {
        try Self.verify(payload, against: previous, bundled: source == nil)
    }

    private func previousAgent(_ data: Data?) -> [String: Any]? {
        data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }

    private func readerEnvironment(in data: Data?) -> [String: String] {
        previousAgent(data)?["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    var packagedDefaultSelection: CodexCLISelection {
        if fm.fileExists(atPath: app.path) || fm.fileExists(atPath: agent.path) || hasInterruptedInstallation {
            return .automatic
        }
        return .desktop
    }

    private func checkedCLI(selection: CodexCLISelection, previous: [String: String], firstInstall: Bool) throws -> CodexCLIConfiguration {
        var saved = previous
        if let account = source?.accountDirectory { saved["CODEX_HOME"] = account }
        let preferredDesktop: String?
        if case .automatic = selection, saved[CodexCLIConfiguration.sourceKey] == "desktop" {
            preferredDesktop = saved["CODEX_QUOTA_CODEX"]
        } else {
            preferredDesktop = nil
        }
        do {
            return try CodexCLIConfiguration.checked(selection: selection, previous: saved, allowBundledFallback: firstInstall,
                                                     standaloneAccount: source?.accountDirectory, standalone: {
                let locations = [home.appendingPathComponent(".local/bin/codex").path, "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
                return locations.first(where: fm.isExecutableFile(atPath:)) ?? source?.cliOnPath
            }, desktop: {
                CodexCLIConfiguration.installedDesktopCLI(home: home, preferredExecutable: preferredDesktop)?.path
            }, desktopReplacement: { failed in
                CodexCLIConfiguration.installedDesktopCLI(home: home, preferredExecutable: preferredDesktop, excluding: failed)?.path
            })
        } catch where source != nil {
            throw InstallFailure { language in
                language.message(for: error) + language.text(
                    "\n桌面账号使用 --desktop-cli，独立安装使用 --standalone-cli，自选路径设置 CODEX_QUOTA_CODEX。",
                    "\nUse --desktop-cli for the desktop login, --standalone-cli for a standalone installation, or CODEX_QUOTA_CODEX for a chosen path.")
            }
        }
    }

    @discardableResult
    func checkCLI(selection: CodexCLISelection? = nil) throws -> CodexCLIConfiguration.Source {
        let previous = try readInstalledFile(agent, limit: 64 * 1024)
        let fresh = !fm.fileExists(atPath: app.path)
        return try checkedCLI(selection: selection ?? packagedDefaultSelection, previous: readerEnvironment(in: previous?.data), firstInstall: fresh).source
    }

    private func agentData(environment: [String: String], firstInstall: Bool, token: UUID, loginStartup: Bool) throws -> Data {
        var arguments = [app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path]
        if firstInstall { arguments.append("--first-run-setup=\(UUID().uuidString)") }
        arguments.append(QuotaLaunchStatus.prefix + token.uuidString)
        var plist: [String: Any] = [
            "Label": Self.label, "ProgramArguments": arguments,
            "ThrottleInterval": 30,
            "LimitLoadToSessionType": "Aqua", "EnvironmentVariables": environment
        ]
        QuotaLoginStartup.configure(loginStartup, in: &plist)
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    private func launchService(strictInspection: Bool = false) -> InstallationService {
        InstallationService.launchd(domain: domain, label: Self.label, strictInspection: strictInspection, hasUnmanagedInstance: { pid in
            NSRunningApplication.runningApplications(withBundleIdentifier: Self.label)
                .contains { !$0.isTerminated && $0.processIdentifier != pid }
        }, processMatches: { pid, executable in
            guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
                  let url = running.executableURL else { return false }
            return url.resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path
        })
    }

    private struct LaunchConfirmationTimeout: QuotaLocalizedError {
        func message(in language: QuotaLanguage) -> String {
            language.text("组件未返回匹配版本的启动确认。请查看「控制台」中的 CodexQuotaOverlay 日志。",
                          "The indicator did not confirm startup with the expected version. Check CodexQuotaOverlay in Console.")
        }
    }

    private func waitForLaunch(_ service: InstallationService, token: UUID?, version: String?,
                               timeout: TimeInterval, firstInstall: Bool = false) throws -> QuotaLaunchStatus? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var previousPID: Int32?
        var firstVerified = 0.0
        repeat {
            let now = ProcessInfo.processInfo.systemUptime
            let serviceState = try service.inspect()
            let report = QuotaLaunchStatus.read(in: support)
            if serviceState.registered, let pid = serviceState.pid, pid > 0,
               service.processMatches(pid, executable),
               token == nil || (report?.token == token && report?.pid == pid && report?.version == version) {
                if pid != previousPID { previousPID = pid; firstVerified = now }
                if now - firstVerified >= min(0.7, timeout / 2) { return report }
            } else {
                previousPID = nil
            }
            Thread.sleep(forTimeInterval: min(0.1, timeout / 4))
        } while ProcessInfo.processInfo.systemUptime < deadline
        if firstInstall, getxattr(app.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 {
            throw InstallFailure("组件未返回匹配版本的启动确认。下载的圆环可能仍需 macOS 的首次打开许可。请查看「隐私与安全性」中的提示，或「控制台」中的 CodexQuotaOverlay 日志。",
                                 "The indicator did not confirm startup with the expected version. macOS may still be waiting for first-open approval for the downloaded indicator. Check Privacy & Security or the CodexQuotaOverlay log in Console.")
        }
        throw LaunchConfirmationTimeout()
    }

    private func retainVerifiedBackups(adding backup: ManagedBackup) -> QuotaText? {
        let index = support.appendingPathComponent("managed-backups.json")
        do {
            let previous = try readInstalledFile(index, limit: 64 * 1024, privateOnly: true)
            var tracked: [ManagedBackup] = []
            var skipped = false
            if let previous {
                do {
                    tracked = try JSONDecoder().decode([ManagedBackup].self, from: previous.data)
                } catch {
                    // An older token list cannot establish the identity of the current directories.
                    skipped = !(try JSONDecoder().decode([UUID].self, from: previous.data)).isEmpty
                }
            }
            var unique = Set<UUID>()
            tracked = tracked.filter {
                $0.token != backup.token && unique.insert($0.token).inserted && fm.fileExists(atPath: savedApp($0.token).path)
            }
            tracked.append(backup)
            // Record provenance before deleting anything. Older folders with
            // no record, including manual copies, are outside this policy.
            try writeInstalledFile(JSONEncoder().encode(tracked), to: index)
            var keptNewestFirst: [ManagedBackup] = []
            var keptRollback = false
            for entry in tracked.reversed() {
                let url = savedApp(entry.token)
                guard fm.fileExists(atPath: url.path) else { continue }
                do {
                    guard BackupDirectory(at: url) == entry.directory,
                          try appRecord(url) == entry.bundle else {
                        throw InstallFailure("备份目录或签名摘要与登记不一致。", "The backup directory or signature digest does not match its record.")
                    }
                    let bundled = try Self.bundleInfo(url)["QuotaBundledPython"] as? Bool == true
                    try Self.verify(url, against: app, bundled: bundled)
                    if !keptRollback {
                        keptRollback = true
                        keptNewestFirst.append(entry)
                    } else {
                        guard BackupDirectory(at: url) == entry.directory else {
                            throw InstallFailure("清理前备份目录已变化。", "The backup directory changed before cleanup.")
                        }
                        try fm.removeItem(at: url)
                    }
                } catch {
                    skipped = true
                    keptNewestFirst.append(entry)
                }
            }
            try writeInstalledFile(JSONEncoder().encode(Array(keptNewestFirst.reversed())), to: index)
            return skipped ? QuotaText("部分备份无法验证或清理，已保留。",
                                      "Some backups could not be verified or removed and were kept.") : nil
        } catch {
            return QuotaText("历史备份登记或清理未完成，已保留待核对的备份。",
                             "Backup tracking or cleanup could not finish. Unverified backups were kept.")
        }
    }

    fileprivate struct BundleRecord: Codable, Equatable {
        let version: String
        let hash: String
    }

    fileprivate struct BackupDirectory: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let createdSeconds: Int
        let createdNanoseconds: Int

        init?(at url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return nil }
            device = info.st_dev
            inode = info.st_ino
            createdSeconds = info.st_birthtimespec.tv_sec
            createdNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    struct ManagedBackup: Codable {
        let token: UUID
        fileprivate let directory: BackupDirectory
        fileprivate let bundle: BundleRecord
    }

    private struct PendingInstallation: Codable {
        // Version 1 can be rolled back. Version 2 has already committed and
        // must be rejected by older installers that only know how to roll back.
        var schemaVersion: Int
        let token: UUID
        let previousApp: BundleRecord?
        let previousAppDirectory: BackupDirectory?
        let newApp: BundleRecord
        let previousAgentHash: String?
        let previousPermissions: UInt16?
        let newAgentHash: String
        let serviceManaged: Bool
        let serviceRegistered: Bool
        let serviceRunning: Bool
        let awaitingFirstOpen: Bool?
    }

    private var pendingFile: URL { QuotaInstallLock.pendingFile(in: support) }
    var hasInterruptedInstallation: Bool { QuotaInstallLock.hasPendingInstallation(in: support) }
    private var executable: URL { app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay") }

    private func isManagedAgent(_ data: Data?) -> Bool {
        guard let plist = previousAgent(data), plist["Label"] as? String == Self.label,
              (plist["ProgramArguments"] as? [String])?.first == executable.path else { return false }
        return plist["Program"] == nil || plist["Program"] as? String == executable.path
    }

    private func stagedApp(_ token: UUID) -> URL { app.deletingLastPathComponent().appendingPathComponent(".quota-install-\(token).app") }
    private func savedApp(_ token: UUID) -> URL { URL(fileURLWithPath: app.path + ".backup-\(token)") }
    private func savedAgent(_ token: UUID) -> URL { agent.deletingLastPathComponent().appendingPathComponent(".quota-recovery-\(token).plist") }
    private func discardedApp(_ token: UUID) -> URL { app.deletingLastPathComponent().appendingPathComponent(".quota-discard-\(token).app") }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func readInstalledFile(_ url: URL, limit: Int, privateOnly: Bool = false) throws -> (data: Data, mode: UInt16)? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw InstallFailure("无法安全读取 \(url.lastPathComponent)。", "Could not safely read \(url.lastPathComponent).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              (0...Int64(limit)).contains(info.st_size), !privateOnly || info.st_mode & 0o077 == 0,
              let data = try handle.read(upToCount: limit + 1), data.count == info.st_size else {
            throw InstallFailure("无法核验 \(url.lastPathComponent) 的类型、归属或大小。", "Could not verify the type, owner, or size of \(url.lastPathComponent).")
        }
        return (data, info.st_mode & 0o777)
    }

    private func writeInstalledFile(_ data: Data, to url: URL, mode: UInt16 = 0o600) throws {
        var template = Array(url.deletingLastPathComponent().appendingPathComponent(".quota-write-XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let path = String(cString: template)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(path) }
        try handle.write(contentsOf: data)
        guard fchmod(fd, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try handle.synchronize()
        try handle.close()
        guard rename(path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func appRecord(_ url: URL) throws -> BundleRecord? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              let plist = try? Self.bundleInfo(url), plist["CFBundleIdentifier"] as? String == Self.label,
              let version = plist["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            throw InstallFailure("无法核验 \(url.lastPathComponent) 的应用标识、版本或归属。", "Could not verify the bundle ID, version, or ownership of \(url.lastPathComponent).")
        }
        try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", url.path])
        let signature = try Self.run("/usr/bin/codesign", ["-d", "--verbose=4", url.path])
        guard let line = signature.split(separator: "\n").first(where: { $0.hasPrefix("CDHash=") }) else {
            throw InstallFailure("无法核验 \(url.lastPathComponent) 的签名摘要。", "Could not verify the signature digest of \(url.lastPathComponent).")
        }
        return BundleRecord(version: version, hash: String(line.dropFirst("CDHash=".count)))
    }

    private func recoveryFailure(_ pending: PendingInstallation, stage: InstallationStage, cause: Error) -> InstallFailure {
        let oldBundle = savedApp(pending.token)
        let appBackup = fm.fileExists(atPath: oldBundle.path) ? oldBundle.path : nil
        let agentBackup = pending.previousAgentHash != nil ? savedAgent(pending.token).path : nil
        return InstallFailure { language in
            var lines = [language.text("回滚未完整完成。", "Rollback did not finish."),
                         stage.failure(in: language, causedBy: cause),
                         language.text("请保留恢复记录 \(pendingFile.path)，重新打开安装器重试。",
                                       "Keep the recovery record at \(pendingFile.path), then reopen the installer.")]
            if let appBackup { lines.append(language.text("原应用备份 \(appBackup)", "Previous app backup at \(appBackup)")) }
            lines.append(language.text("应用恢复位置 \(app.path)", "App restoration path \(app.path)"))
            if let agentBackup { lines.append(language.text("原启动配置备份 \(agentBackup)", "Previous launch configuration backup at \(agentBackup)")) }
            return lines.joined(separator: "\n")
        }
    }

    private func rollback(_ pending: PendingInstallation, payload: URL, service: InstallationService?,
                          timeout: TimeInterval, resuming: Bool = false,
                          fault: ((InstallationStage) throws -> Void)? = nil) throws {
        var step = InstallationStage.restoreApp
        do {
            guard pending.serviceManaged == (service != nil), !pending.serviceRunning || pending.serviceRegistered else {
                throw InstallFailure("恢复记录与安装环境不一致。", "The recovery record does not match this installation.")
            }
            let currentApp = try appRecord(app)
            let oldBundle = savedApp(pending.token)
            let backup = try appRecord(oldBundle)
            guard currentApp == nil || currentApp == pending.previousApp || currentApp == pending.newApp,
                  backup == nil || backup == pending.previousApp,
                  pending.previousApp == nil || currentApp == pending.previousApp || backup != nil else {
                throw InstallFailure("发现与恢复记录不一致的应用或备份。", "An app or backup does not match the recovery record.")
            }
            // Verify the recovery bundle against this signed installer before
            // trusting any paths described by the on-disk transaction.
            if backup != nil { try verifyPayload(payload, against: oldBundle) }
            if currentApp != nil { try verifyPayload(payload, against: app) }
            let replaceApp = currentApp != pending.previousApp || backup != nil

            step = .restoreAgent
            let currentAgent = try readInstalledFile(agent, limit: 64 * 1024)
            let saved = try readInstalledFile(savedAgent(pending.token), limit: 64 * 1024, privateOnly: true)
            let currentHash = currentAgent.map { Self.digest($0.data) }
            guard currentHash == nil || currentHash == pending.previousAgentHash || currentHash == pending.newAgentHash,
                  saved.map({ Self.digest($0.data) }) == pending.previousAgentHash,
                  (saved == nil) == (pending.previousPermissions == nil) else {
                throw InstallFailure("发现与恢复记录不一致的启动配置。", "The launch configuration does not match the recovery record.")
            }
            let replaceAgent = currentHash != pending.previousAgentHash || currentAgent?.mode != pending.previousPermissions
            if pending.serviceRegistered {
                guard pending.previousApp != nil, isManagedAgent(saved?.data) else {
                    throw InstallFailure("无法确认原启动配置只指向额度圆环。", "Could not verify that the previous launch configuration targets the quota indicator.")
                }
            }

            step = .stop
            if let service {
                if pending.awaitingFirstOpen == true, manageService {
                    try FirstOpenProcess.stop(bundleID: Self.label, token: pending.token, hash: pending.newApp.hash, executable: executable)
                }
                let current = try service.inspect()
                guard !service.hasUnmanagedInstance(current.pid),
                      current.pid.map({ service.processMatches($0, executable) }) != false else {
                    throw InstallFailure("发现无法确认归属的运行实例。请先退出该实例。", "A running instance could not be verified. Quit that instance first.")
                }
                if current.registered && (replaceApp || replaceAgent || !pending.serviceRegistered ||
                                          (current.pid == nil && pending.serviceRunning)) {
                    try fault?(step)
                    try service.stop()
                    guard try !service.inspect().registered else { throw InstallFailure("组件仍在运行。", "The indicator is still running.") }
                }
            }

            if replaceApp {
                step = .restoreApp
                try fault?(step)
                if currentApp != nil { try fm.moveItem(at: app, to: discardedApp(pending.token)) }
                if backup != nil { try fm.moveItem(at: oldBundle, to: app) }
                guard try appRecord(app) == pending.previousApp else { throw InstallFailure("恢复后的应用未通过签名摘要核验。", "The restored app failed signature digest verification.") }
            }
            if replaceAgent {
                step = .restoreAgent
                try fault?(step)
                if let saved, let mode = pending.previousPermissions {
                    try writeInstalledFile(saved.data, to: agent, mode: mode)
                } else if currentAgent != nil {
                    try fm.removeItem(at: agent)
                }
                let restored = try readInstalledFile(agent, limit: 64 * 1024)
                guard restored?.data == saved?.data, restored?.mode == pending.previousPermissions else {
                    throw InstallFailure("恢复后的启动配置与备份不一致。", "The restored launch configuration does not match the backup.")
                }
            }
            if let service, pending.serviceRegistered {
                step = .restoreService
                let beforeRestore = try service.inspect()
                if !beforeRestore.registered {
                    try fault?(step)
                    try service.start(agent, pending.serviceRunning)
                }
                if pending.serviceRunning {
                    let arguments = previousAgent(saved?.data)?["ProgramArguments"] as? [String] ?? []
                    let token = QuotaLaunchStatus.token(in: arguments)
                    let version = pending.previousApp?.version
                    do {
                        _ = try waitForLaunch(service, token: token, version: version, timeout: timeout)
                    } catch let failure as LaunchConfirmationTimeout where resuming && !replaceApp && !replaceAgent && token != nil {
                        // An earlier rollback may have restored and started the app without receiving its report.
                        let current = try service.inspect()
                        guard beforeRestore.registered, let pid = beforeRestore.pid,
                              current.registered, current.pid == pid, pid > 0,
                              !service.hasUnmanagedInstance(pid), service.processMatches(pid, executable) else { throw failure }
                        let report = QuotaLaunchStatus.read(in: support)
                        if report?.token != token || report?.pid != pid || report?.version != version {
                            try service.stop()
                            guard try !service.inspect().registered else {
                                throw InstallFailure("组件仍在运行。", "The indicator is still running.")
                            }
                            try service.start(agent, true)
                        }
                        _ = try waitForLaunch(service, token: token, version: version, timeout: timeout)
                    }
                } else {
                    let restored = try service.inspect()
                    guard restored.registered, restored.pid == nil else {
                        throw InstallFailure("原服务的待启动状态未恢复。请退出额度组件后重开安装器。", "The previous login service’s idle state was not restored. Quit the indicator and reopen the installer.")
                    }
                }
            }
            step = .commit
            try fm.removeItem(at: pendingFile)
        } catch {
            throw recoveryFailure(pending, stage: step, cause: error)
        }
        try? fm.removeItem(at: savedAgent(pending.token))
        if pending.awaitingFirstOpen == true { try? fm.removeItem(at: QuotaFirstOpen.receipt(in: support, token: pending.token)) }
        for leftover in [stagedApp(pending.token), discardedApp(pending.token)] {
            if (try? appRecord(leftover)) == pending.newApp { try? fm.removeItem(at: leftover) }
        }
    }

    private func recoverUnderLock(payload: URL, service: InstallationService?, timeout: TimeInterval) throws -> InstallationRecovery {
        guard let data = try readInstalledFile(pendingFile, limit: 4096, privateOnly: true)?.data else { return .none }
        guard let record = try? JSONDecoder().decode(PendingInstallation.self, from: data), [1, 2].contains(record.schemaVersion) else {
            throw InstallFailure("无法读取上次安装的恢复记录。请保留 \(pendingFile.path) 和原应用备份。", "Could not read the previous recovery record. Keep \(pendingFile.path) and the previous app backup.")
        }
        try verifyPayload(payload)
        if record.schemaVersion == 2 {
            return .committed(maintenanceWarning: try finishCommittedUpgrade(record, payload: payload))
        }
        try rollback(record, payload: payload, service: service, timeout: timeout, resuming: true)
        return .rolledBack
    }

    private func finishCommittedUpgrade(_ record: PendingInstallation, payload: URL) throws -> QuotaText? {
        let warning: QuotaText?
        do {
            guard let previous = record.previousApp, let directory = record.previousAppDirectory,
                  BackupDirectory(at: savedApp(record.token)) == directory, try appRecord(app) == record.newApp,
                  try appRecord(savedApp(record.token)) == previous else {
                throw InstallFailure("已提交应用或备份与恢复记录不一致。", "The committed app or backup does not match the recovery record.")
            }
            try verifyPayload(payload, against: app)
            warning = retainVerifiedBackups(adding: ManagedBackup(token: record.token, directory: directory, bundle: previous))
        } catch {
            warning = incompleteBackupMaintenance
        }
        try? fm.removeItem(at: savedAgent(record.token))
        // A retry is safe if the process dies after indexing or pruning.
        // The same token can be registered again without adding a duplicate.
        try fm.removeItem(at: pendingFile)
        return warning
    }

    private var incompleteBackupMaintenance: QuotaText {
        QuotaText("历史备份登记或清理未完成，已保留待核对的备份。",
                  "Backup tracking or cleanup could not finish. Unverified backups were kept.")
    }

    @discardableResult
    func recoverInterrupted(payload: URL, serviceOverride: InstallationService? = nil,
                            startupTimeout: TimeInterval = 8) throws -> InstallationRecovery {
        guard hasInterruptedInstallation else { return .none }
        let lock = try QuotaInstallLock(in: support)
        defer { withExtendedLifetime(lock) {} }
        return try recoverUnderLock(payload: payload, service: serviceOverride ?? (manageService ? launchService() : nil),
                                    timeout: startupTimeout)
    }

    func uninstall(serviceOverride: InstallationService? = nil) throws {
        let lock = try QuotaInstallLock(in: support)
        defer { withExtendedLifetime(lock) {} }
        try QuotaInstallLock.requireCompletedInstallation(in: support)
        let installed = try appRecord(app)
        let configuration = try readInstalledFile(agent, limit: 64 * 1024)
        let ownershipFailure = InstallFailure("登录启动项未指向当前安装的额度圆环，已停止卸载。",
                                              "The login entry does not point to this quota indicator installation. Uninstall stopped.")
        if let configuration, !isManagedAgent(configuration.data) {
            throw ownershipFailure
        }
        if let service = serviceOverride ?? (manageService ? launchService(strictInspection: true) : nil) {
            let status = try service.inspect()
            if status.registered {
                guard status.program == executable.path,
                      status.pid.map({ service.processMatches($0, executable) }) ?? true else { throw ownershipFailure }
                try service.stop()
                let deadline = ProcessInfo.processInfo.systemUptime + 2
                var registered = try service.inspect().registered
                while registered, ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                    registered = try service.inspect().registered
                }
                guard !registered else {
                    throw InstallFailure("登录启动项仍在退出，请稍后重试卸载。", "The login service is still exiting. Try uninstalling again shortly.")
                }
            }
        }
        if installed != nil { try quitDirectlyLaunchedApp() }
        guard try readInstalledFile(agent, limit: 64 * 1024)?.data == configuration?.data,
              try appRecord(app)?.hash == installed?.hash else {
            throw InstallFailure("卸载期间应用或登录启动项已变化，请重试。", "The app or login entry changed during uninstall. Try again.")
        }
        if configuration != nil { try fm.removeItem(at: agent) }
        if installed != nil { try fm.removeItem(at: app) }
    }

    private func quitDirectlyLaunchedApp() throws {
        let path = executable.resolvingSymlinksInPath().path
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.label).filter {
            !$0.isTerminated && $0.executableURL?.resolvingSymlinksInPath().path == path
        }
        for instance in running { _ = instance.terminate() }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        func remaining() -> Bool {
            running.contains {
                !$0.isTerminated && (kill($0.processIdentifier, 0) == 0 || errno == EPERM)
            }
        }
        while remaining(), ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
        guard !remaining() else {
            throw InstallFailure("额度圆环尚未退出，请从菜单退出后重试。", "The quota indicator is still running. Quit it from its menu and retry.")
        }
    }

    /// All verification and staging finish before stopping the current component.
    /// Settings, credentials, Signing and TCC are never changed.
    func install(payload: URL, selection: CodexCLISelection? = nil, serviceOverride: InstallationService? = nil,
                 startupTimeout: TimeInterval = 8, firstOpen: ((URL, UUID, () throws -> Bool) throws -> Void)? = nil,
                 fault: ((InstallationStage) throws -> Void)? = nil) throws -> InstallationResult {
        let lock = try QuotaInstallLock(in: support)
        defer { withExtendedLifetime(lock) {} }
        let service = serviceOverride ?? (manageService ? launchService() : nil)
        _ = try recoverUnderLock(payload: payload, service: service, timeout: startupTimeout)
        let existing = fm.fileExists(atPath: app.path) ? app : nil
        try verifyPayload(payload, against: existing)
        let oldApp = try appRecord(app)
        let oldAppDirectory = oldApp == nil ? nil : BackupDirectory(at: app)
        let oldAgent = try readInstalledFile(agent, limit: 64 * 1024)
        let previousEnvironment = readerEnvironment(in: oldAgent?.data)
        let cli = try checkedCLI(selection: selection ?? packagedDefaultSelection, previous: previousEnvironment, firstInstall: oldApp == nil)
        var environment = cli.environment
        if let source {
            let savedPython = previousEnvironment["CODEX_QUOTA_PYTHON"]
            let python = source.preferSavedPython ? (savedPython ?? source.python) : source.python
            guard python.hasPrefix("/"), fm.isExecutableFile(atPath: python) else {
                throw InstallFailure("找不到源码版的 Python。请设置 CODEX_QUOTA_PYTHON 指向可执行文件。",
                                     "The source installation’s Python was not found. Set CODEX_QUOTA_PYTHON to the executable.")
            }
            environment["CODEX_QUOTA_PYTHON"] = python
        }
        try fm.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        let token = UUID()
        let newAgent = try agentData(environment: environment, firstInstall: oldApp == nil, token: token,
                                     loginStartup: QuotaLoginStartup.enabled(in: previousAgent(oldAgent?.data)))
        let stage = stagedApp(token)
        defer { try? fm.removeItem(at: stage) }
        try Self.run("/usr/bin/ditto", [payload.path, stage.path])
        try verifyPayload(stage, against: payload)
        guard let incoming = try appRecord(stage) else {
            throw InstallFailure("安装包没有可验证的应用版本。", "The payload has no verifiable app version.")
        }
        let backup = oldApp.map { _ in savedApp(token) }
        let oldService = try service?.inspect()
        guard service?.hasUnmanagedInstance(oldService?.pid) != true else {
            throw InstallFailure("发现手动启动的旧额度组件，请先从它的右键菜单退出，再安装。", "An earlier indicator was started manually. Quit it from its shortcut menu before installing.")
        }
        if oldService?.registered == true, oldApp == nil || !isManagedAgent(oldAgent?.data) {
            throw InstallFailure("无法确认已注册组件的应用或启动配置，安装已停止。", "Could not verify the registered app or launch configuration. Installation stopped.")
        }
        if let pid = oldService?.pid, service?.processMatches(pid, executable) != true {
            throw InstallFailure("无法确认运行进程属于原组件，安装已停止。",
                                 "The running process could not be verified as the previous indicator. Installation stopped.")
        }
        let needsFirstOpen: Bool
        if service != nil && oldApp == nil {
            let size = getxattr(stage.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 || errno == ENOATTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            needsFirstOpen = size >= 0
        } else {
            needsFirstOpen = false
        }
        if needsFirstOpen && firstOpen == nil {
            throw InstallFailure("此安装包需要 macOS 首次打开确认。请打开图形安装器并点击安装按钮。",
                                 "This copy requires macOS first-open approval. Open the graphical installer and click the install button.")
        }

        let plistBackup = savedAgent(token)
        if let oldAgent { try writeInstalledFile(oldAgent.data, to: plistBackup) }
        var record = PendingInstallation(schemaVersion: 1, token: token, previousApp: oldApp,
            previousAppDirectory: oldAppDirectory, newApp: incoming,
            previousAgentHash: oldAgent.map { Self.digest($0.data) }, previousPermissions: oldAgent?.mode,
            newAgentHash: Self.digest(newAgent), serviceManaged: service != nil,
            serviceRegistered: oldService?.registered == true, serviceRunning: oldService?.pid != nil,
            awaitingFirstOpen: needsFirstOpen ? true : nil)
        do { try writeInstalledFile(JSONEncoder().encode(record), to: pendingFile) }
        catch {
            try? fm.removeItem(at: plistBackup)
            throw error
        }

        var stageName = InstallationStage.stop
        func perform(_ step: InstallationStage, _ work: () throws -> Void) throws {
            stageName = step
            try fault?(step)
            try work()
        }
        var status: QuotaLaunchStatus?
        do {
            if let service, oldService?.registered == true { try perform(.stop) { try service.stop() } }
            if let backup { try perform(.backup) { try fm.moveItem(at: app, to: backup) } }
            try perform(.replace) { try fm.moveItem(at: stage, to: app) }
            if needsFirstOpen, let firstOpen, let service {
                try perform(.firstOpen) {
                    let receipt = QuotaFirstOpen.receipt(in: support, token: token)
                    func confirmed() throws -> Bool {
                        try readInstalledFile(receipt, limit: 1)?.data == Data([1])
                    }
                    try firstOpen(app, token, confirmed)
                    let invalidReceipt = InstallFailure("未收到有效的首次打开回执，或安装目标已发生变化。",
                                                        "No valid first-open receipt was found, or the installation changed while waiting.")
                    guard try confirmed() else { throw invalidReceipt }
                    // The approval process writes its receipt just before exiting.
                    // Wait briefly without starting the managed service or stopping other processes.
                    let processStillRunning = InstallFailure("已收到首次打开回执，但额度圆环进程还在运行。请退出额度圆环后重开安装器。",
                                                             "First open was confirmed, but a quota indicator process is still running. Quit the indicator and reopen the installer.")
                    let deadline = ProcessInfo.processInfo.systemUptime + min(2, startupTimeout)
                    while service.hasUnmanagedInstance(nil) {
                        let remaining = deadline - ProcessInfo.processInfo.systemUptime
                        guard remaining > 0 else { throw processStillRunning }
                        Thread.sleep(forTimeInterval: min(0.05, remaining))
                    }
                    let currentAgent = try readInstalledFile(agent, limit: 64 * 1024)
                    guard try confirmed(), try appRecord(app) == incoming,
                          currentAgent?.data == oldAgent?.data, currentAgent?.mode == oldAgent?.mode else {
                        throw invalidReceipt
                    }
                    guard !service.hasUnmanagedInstance(nil) else { throw processStillRunning }
                }
            }
            try perform(.agent) { try writeInstalledFile(newAgent, to: agent) }
            try perform(.permissions) {
                guard let written = try readInstalledFile(agent, limit: 64 * 1024, privateOnly: true),
                      written.data == newAgent else { throw InstallFailure("启动配置写入校验失败。", "Could not verify the written launch configuration.") }
            }
            if let service {
                try perform(.bootstrap) { try service.start(agent, true) }
                try perform(.verify) {
                    status = try waitForLaunch(service, token: token, version: incoming.version,
                                               timeout: startupTimeout, firstInstall: oldApp == nil)
                }
            }
            try perform(.commit) {
                if status != nil, backup != nil {
                    // Preserve enough provenance to finish maintenance on
                    // restart without rolling back the verified installation.
                    var committed = record
                    committed.schemaVersion = 2
                    try writeInstalledFile(JSONEncoder().encode(committed), to: pendingFile)
                    record = committed
                } else {
                    try fm.removeItem(at: pendingFile)
                }
            }
        } catch {
            let original = InstallFailure { stageName.failure(in: $0, causedBy: error) }
            do { try rollback(record, payload: payload, service: service, timeout: startupTimeout, fault: fault) }
            catch { throw InstallFailure { original.message(in: $0) + "\n" + $0.message(for: error) } }
            let result = oldApp == nil ? QuotaText("已撤销本次安装。", "The installation was rolled back.") :
                QuotaText("原应用和启动配置已保留或恢复。", "The previous app and launch configuration were preserved or restored.")
            throw InstallFailure { original.message(in: $0) + "\n" + result.displayed(in: $0) }
        }
        if needsFirstOpen { try? fm.removeItem(at: QuotaFirstOpen.receipt(in: support, token: token)) }
        let maintenance: QuotaText?
        if record.schemaVersion == 2 {
            do {
                try fault?(.maintainBackups)
                maintenance = try finishCommittedUpgrade(record, payload: payload)
            } catch {
                maintenance = incompleteBackupMaintenance
            }
        } else {
            try? fm.removeItem(at: plistBackup)
            maintenance = nil
        }
        return InstallationResult(backup: backup, source: cli.source, status: status, maintenanceWarning: maintenance)
    }
}
