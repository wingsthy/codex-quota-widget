import AppKit
import Foundation
import Darwin

struct InstallFailure: QuotaLocalizedError {
    private let text: QuotaText

    init(_ chinese: String, _ english: String) { text = QuotaText(chinese, english) }

    init(_ render: (QuotaLanguage) -> String) {
        self.init(render(.chinese), render(.english))
    }

    func message(in language: QuotaLanguage) -> String { text.displayed(in: language) }
}

enum CodexPreflight {
    enum Failure: QuotaLocalizedError {
        case missing, invalidPath, invalidExecutable, cannotLaunch, timeout, signedOut, apiKey, unknownLogin

        var executableUnavailable: Bool {
            switch self {
            case .invalidExecutable, .cannotLaunch: return true
            default: return false
            }
        }

        func message(in language: QuotaLanguage) -> String {
            switch self {
            case .missing: return language.text("找不到 Codex CLI。请安装并登录 Codex 桌面客户端，或指定已安装的独立 CLI 可执行文件。",
                                               "Codex CLI was not found. Install and sign in to the Codex desktop app, or select a standalone CLI.")
            case .invalidPath: return language.text("当前 Codex CLI 路径不可用，请重新选择可执行文件。", "The Codex CLI path is unavailable. Select the executable again.")
            case .invalidExecutable: return language.text("无法运行 Codex CLI。请确认选中的是 codex 可执行文件。", "Could not run Codex CLI. Check that you selected the codex executable.")
            case .cannotLaunch: return language.text("无法启动 Codex CLI，请重新选择可执行文件。", "Could not start Codex CLI. Select the executable again.")
            case .timeout: return language.text("Codex CLI 检查超时，请稍后重试。", "The Codex CLI check timed out. Try again later.")
            case .signedOut: return language.text("Codex CLI 尚未登录。请运行 codex login，使用 ChatGPT 账号登录后重试。", "Codex CLI is signed out. Run codex login, sign in with your ChatGPT account, then try again.")
            case .apiKey: return language.text("当前 CLI 使用 API Key 登录。请选择使用 ChatGPT 账号登录的 CLI。", "This CLI uses an API key. Select a CLI signed in with ChatGPT.")
            case .unknownLogin: return language.text("无法确认 Codex CLI 的 ChatGPT 登录状态。请检查后重试。", "Could not verify Codex CLI sign-in. Check the ChatGPT login and try again.")
            }
        }
    }

    static func check(environment: [String: String], timeout: TimeInterval = 5, allowAPIKey: Bool = true) throws {
        guard let path = environment["CODEX_QUOTA_CODEX"] else {
            throw Failure.missing
        }
        let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard path.hasPrefix("/"),
              (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: path) else {
            throw Failure.invalidPath
        }
        let version = try run(path, ["--version"], environment: environment, timeout: timeout)
        guard version.status == 0, version.output.split(whereSeparator: \.isNewline).contains(where: {
            $0.range(of: #"^codex-cli [0-9][0-9A-Za-z.+-]*$"#, options: .regularExpression) != nil
        }) else {
            throw Failure.invalidExecutable
        }
        let login = try run(path, ["login", "status"], environment: environment, timeout: timeout)
        let status = login.output.lowercased()
        if login.status == 0 && status.contains("logged in using chatgpt") { return }
        if login.status == 0 && status.contains("logged in using an api key") {
            if allowAPIKey { return }
            throw Failure.apiKey
        }
        if status.contains("not logged in") {
            throw Failure.signedOut
        }
        throw Failure.unknownLogin
    }

    static func run(_ path: String, _ arguments: [String], environment: [String: String],
                            timeout: TimeInterval) throws -> (status: Int32, output: String) {
        let pipe = Pipe()
        defer { withExtendedLifetime(pipe) {} }
        // Use the same explicit CLI path, PATH and account directory as the LaunchAgent.
        // A terminal's API key, language or Python environment cannot affect the check.
        let inherited = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "LOGNAME", "TMPDIR"].contains($0.key) }
        let launchEnvironment = inherited.merging(environment) { _, value in value }
        let fd = pipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { throw Failure.cannotLaunch }
        let pid = try spawn(path, arguments, environment: launchEnvironment, outputFD: pipe.fileHandleForWriting.fileDescriptor)
        let deadline = DispatchTime.now() + timeout
        try? pipe.fileHandleForWriting.close()
        let exit = PreflightExit(pid: pid)

        let output = OutputPrefix()
        let drained = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.preflight-output", qos: .utility)
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setEventHandler {
            while !reader.isCancelled {
                switch output.read(from: fd) {
                case .progress: continue
                case .waiting: return
                case .closed: reader.cancel(); return
                }
            }
        }
        reader.setCancelHandler { drained.signal() }
        reader.activate()

        let status = Result { try exit.finish(by: deadline) }
        reader.cancel()
        drained.wait()
        return (try status.get(), output.finish(from: fd))
    }

    private static func spawn(_ path: String, _ arguments: [String], environment: [String: String],
                              outputFD: Int32) throws -> pid_t {
        let argvStrings = [path] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        guard (argvStrings + envStrings).allSatisfy({ !$0.utf8.contains(0) }) else { throw Failure.cannotLaunch }
        var argv = argvStrings.map { strdup($0) }
        var envp = envStrings.map { strdup($0) }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard argv.allSatisfy({ $0 != nil }), envp.allSatisfy({ $0 != nil }) else { throw Failure.cannotLaunch }
        argv.append(nil)
        envp.append(nil)

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.cannotLaunch }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(truncatingIfNeeded: POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else { throw Failure.cannotLaunch }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.cannotLaunch }
        defer { posix_spawn_file_actions_destroy(&actions) }
        // The child-only directory action is available in both older and current SDKs.
        guard posix_spawn_file_actions_addchdir_np(&actions, "/") == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, outputFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, outputFD, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, outputFD) == 0 else { throw Failure.cannotLaunch }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, &argv, &envp) == 0 else { throw Failure.cannotLaunch }
        return pid
    }

    private final class PreflightExit: @unchecked Sendable {
        private let pid: pid_t
        private let observed = DispatchGroup()
        private var exited = false

        init(pid: pid_t) {
            self.pid = pid
            observed.enter()
            DispatchQueue.global(qos: .utility).async { [self] in
                var info = siginfo_t()
                var result: Int32
                repeat { result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) }
                while result == -1 && errno == EINTR
                exited = result == 0
                observed.leave()
            }
        }

        func finish(by deadline: DispatchTime) throws -> Int32 {
            let timedOut = observed.wait(timeout: deadline) == .timedOut
            if timedOut {
                kill(-pid, SIGTERM)
            }
            let observedExit = !timedOut || observed.wait(timeout: .now() + 0.25) == .success
            if observedExit && !exited {
                throw Failure.cannotLaunch
            }
            // WNOWAIT keeps the leader's PID reserved while signalling its process group,
            // including when the wrapper already exited and left descendants behind.
            kill(-pid, SIGKILL)
            if timedOut {
                observed.notify(queue: .global(qos: .utility)) { [pid] in _ = Self.reap(pid) }
                throw Failure.timeout
            }
            guard let status = Self.reap(pid) else { throw Failure.cannotLaunch }
            return status
        }

        private static func reap(_ pid: pid_t) -> Int32? {
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, 0) }
            while result == -1 && errno == EINTR
            guard result == pid else { return nil }
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : signal
        }
    }

    // The read source owns these buffers until its cancellation handler runs.
    private final class OutputPrefix: @unchecked Sendable {
        enum Read { case progress, waiting, closed }
        private static let limit = 4096
        private var buffer = [UInt8](repeating: 0, count: 8192)
        private var prefix = Data()

        func read(from fd: Int32) -> Read {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let remaining = Self.limit - prefix.count
                if remaining > 0 { prefix.append(contentsOf: buffer.prefix(min(remaining, count))) }
                return .progress
            }
            if count < 0, errno == EINTR { return .progress }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return .waiting }
            return .closed
        }

        func finish(from fd: Int32) -> String {
            while prefix.count < Self.limit, read(from: fd) == .progress {}
            return String(decoding: prefix, as: UTF8.self)
        }
    }
}

enum CodexCLISelection: Equatable {
    case automatic, standalone, desktop, custom(String)

    static func sourceInstall(arguments: [String], configuredPath: String?) throws -> Self {
        switch arguments {
        case []: return configuredPath.flatMap { $0.isEmpty ? nil : .custom($0) } ?? .automatic
        case ["--desktop-cli"]: return .desktop
        case ["--standalone-cli"]: return .standalone
        default:
            throw InstallFailure("用法：./install.sh [--desktop-cli | --standalone-cli]",
                                 "Usage: ./install.sh [--desktop-cli | --standalone-cli]")
        }
    }
}

struct CodexCLIConfiguration {
    static let sourceKey = "CODEX_QUOTA_SOURCE"
    enum Source: String {
        case automatic = "自动选择"
        case saved = "上次使用的 CLI"
        case standalone = "独立 CLI"
        case desktop = "客户端内置 CLI"
        case custom = "自选 CLI"

        func label(in language: QuotaLanguage) -> String {
            switch self {
            case .automatic: return language.text(rawValue, "Automatic")
            case .saved: return language.text(rawValue, "Previously selected CLI")
            case .standalone: return language.text(rawValue, "Standalone CLI")
            case .desktop: return language.text(rawValue, "Bundled Codex CLI")
            case .custom: return language.text(rawValue, "Selected CLI")
            }
        }
    }

    let source: Source
    let environment: [String: String]

    private init(source: Source, environment: [String: String]) {
        self.source = source
        self.environment = environment
    }

    static func checked(selection: CodexCLISelection, previous: [String: String], allowBundledFallback: Bool,
                        standaloneAccount: String? = nil, standalone: () -> String?, desktop: () -> String?,
                        desktopReplacement: (FailedDesktopExecutable) -> String? = { _ in nil }) throws -> Self {
        if case .automatic = selection, previous[sourceKey] == "desktop" {
            let account = previous["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? ""
            let saved = Self(source: .saved, environment: ["CODEX_HOME": account, sourceKey: "desktop"])
            guard let trusted = desktop() else { throw saved.preflightError(.invalidPath) }
            let verified = Self(source: .saved, environment: withExecutable(trusted, in: saved.environment))
            let stamp = ExecutableStamp.read(trusted)
            do {
                try CodexPreflight.check(environment: verified.environment)
                return verified
            } catch let failure as CodexPreflight.Failure {
                guard failure.executableUnavailable, let stamp,
                      let failed = FailedDesktopExecutable(environment: verified.environment, stamp: stamp),
                      failed.matches(verified.environment),
                      let replacement = desktopReplacement(failed) else { throw verified.preflightError(failure) }
                let recovered = Self(source: .saved, environment: withExecutable(replacement, in: saved.environment))
                try recovered.check()
                return recovered
            }
        }
        let primary = Self(selection: selection, previous: previous, standaloneAccount: standaloneAccount, standalone: standalone, desktop: desktop)
        let preferSubscription = allowBundledFallback && primary.source == .standalone && selection == .automatic &&
            (previous.isEmpty || previous == ["CODEX_HOME": ""])
        do {
            try CodexPreflight.check(environment: primary.environment, allowAPIKey: !preferSubscription)
            return primary
        } catch let failure as CodexPreflight.Failure {
            if case .apiKey = failure, preferSubscription {
                if let path = desktop() {
                    let bundled = Self(selection: .desktop, previous: [:], standalone: { nil }, desktop: { path })
                    if (try? CodexPreflight.check(environment: bundled.environment, allowAPIKey: false)) != nil { return bundled }
                }
                return primary
            }
            let primaryError = primary.preflightError(failure)
            // Source installs may explicitly supply an empty CODEX_HOME.
            // That uses the default login without selecting another account.
            let usesDefaultLogin = previous.isEmpty || previous == ["CODEX_HOME": ""]
            guard allowBundledFallback, usesDefaultLogin, case .automatic = selection, primary.source == .standalone else {
                throw primaryError
            }
            guard let bundledPath = desktop() else { throw primaryError }
            let bundled = Self(selection: .desktop, previous: [:], standalone: { nil }, desktop: { bundledPath })
            do {
                try bundled.check()
                return bundled
            } catch {
                throw InstallFailure { language in
                    primaryError.message(in: language) + "\n\n" + language.message(for: error)
                }
            }
        }
    }

    init(selection: CodexCLISelection, previous: [String: String], standaloneAccount: String? = nil,
         standalone: () -> String?, desktop: () -> String?) {
        let path: String?
        let previousHome = previous["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let account: String?
        let kind: String
        switch selection {
        case .automatic:
            account = previousHome
            if let saved = previous["CODEX_QUOTA_CODEX"], saved.hasPrefix("/") {
                source = .saved
                kind = previous[Self.sourceKey] ?? (desktop() == saved ? "desktop" : "legacy")
                if kind == "desktop" && !Self.executableFile(saved) {
                    path = desktop() ?? saved
                } else {
                    path = saved
                }
            } else if let independent = standalone() {
                source = .standalone; path = independent; kind = "standalone"
            } else if let embedded = desktop() {
                source = .desktop; path = embedded; kind = "desktop"
            } else {
                source = .automatic; path = nil; kind = "legacy"
            }
        case .standalone: source = .standalone; path = standalone(); account = standaloneAccount; kind = "standalone"
        case .desktop: source = .desktop; path = desktop(); account = nil; kind = "desktop"
        case .custom(let selected): source = .custom; path = selected; account = previousHome; kind = "custom"
        }
        // An empty value uses Codex's default and overrides any inherited launchd value.
        var env = ["CODEX_HOME": account ?? "", Self.sourceKey: kind]
        if let path { env = Self.withExecutable(path, in: env) }
        environment = env
    }

    static func withExecutable(_ path: String, in environment: [String: String]) -> [String: String] {
        var result = environment
        result["CODEX_QUOTA_CODEX"] = path
        result["PATH"] = PythonRuntime.cliSearchPath(executable: path, source: environment[sourceKey])
        return result
    }

    struct VerifiedDesktopCLI {
        let url: URL
        fileprivate let stamp: ExecutableStamp
        var path: String { url.path }
        var isUnchanged: Bool { ExecutableStamp.read(path) == stamp }

        func matchesExecutable(at path: String) -> Bool { ExecutableStamp.read(path) == stamp }

        func readerEnvironment(executable: String, previous: [String: String]) -> [String: String] {
            var environment = CodexCLIConfiguration.withExecutable(executable, in: previous)
            environment["CODEX_QUOTA_DESKTOP_STAMP"] = stamp.fingerprint
            return environment
        }
    }

    static func desktopCLI(in app: URL, preferredExecutable: String? = nil, excluding failed: FailedDesktopExecutable? = nil,
                           verify: (URL) -> Bool) -> VerifiedDesktopCLI? {
        guard Bundle(url: app)?.bundleIdentifier == "com.openai.codex" else { return nil }
        let root = app.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let resources = app.appendingPathComponent("Contents/Resources")
        func usable(_ path: URL) -> VerifiedDesktopCLI? {
            let resolved = path.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(root), let stamp = ExecutableStamp.read(resolved.path),
                  (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isExecutableFile(atPath: resolved.path),
                  stamp != failed?.stamp, verify(resolved) else { return nil }
            let candidate = VerifiedDesktopCLI(url: resolved, stamp: stamp)
            return candidate.isUnchanged ? candidate : nil
        }
        if let preferredExecutable {
            let target = URL(fileURLWithPath: preferredExecutable)
            if target.resolvingSymlinksInPath().lastPathComponent == "codex", let preferred = usable(target) { return preferred }
        }
        let known = ["codex-cli/CodexCLI.app/Contents/MacOS/codex", "codex"]
        for location in known {
            if let cli = usable(resources.appendingPathComponent(location)) { return cli }
        }
        guard let entries = FileManager.default.enumerator(at: resources, includingPropertiesForKeys: [.isRegularFileKey],
                                                           options: .skipsHiddenFiles) else { return nil }
        for item in entries.prefix(6_000) {
            if let path = item as? URL, path.lastPathComponent == "codex", let cli = usable(path) { return cli }
        }
        return nil
    }

    static func installedDesktopCLI(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                    preferredExecutable: String? = nil,
                                    excluding failed: FailedDesktopExecutable? = nil) -> VerifiedDesktopCLI? {
        let candidates = [NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex"),
                          URL(fileURLWithPath: "/Applications/ChatGPT.app"),
                          URL(fileURLWithPath: "/Applications/Codex.app"),
                          home.appendingPathComponent("Applications/ChatGPT.app"),
                          home.appendingPathComponent("Applications/Codex.app")].compactMap { $0 }
        func trusted(_ url: URL, requirement: String, checkResources: Bool = true) -> Bool {
            var arguments = ["--verify", "--strict"]
            if !checkResources { arguments.append("--ignore-resources") }
            arguments += ["--test-requirement", requirement, url.path]
            return (try? CodexPreflight.run("/usr/bin/codesign", arguments, environment: [:], timeout: 5).status) == 0
        }
        let team = #"=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
        let path = preferredExecutable.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let preferredApp = path.flatMap { executable in
            candidates.first { executable.hasPrefix($0.resolvingSymlinksInPath().path + "/") }
        }
        let ordered = (preferredApp.map { [$0] } ?? []) + candidates
        var seen = Set<URL>()
        for app in ordered where seen.insert(app.standardizedFileURL.resolvingSymlinksInPath()).inserted {
            // Establish the parent application's signing identity, then verify
            // the exact executable separately. Other app resources never run here.
            if trusted(app, requirement: team + #" and identifier "com.openai.codex""#, checkResources: false),
               let cli = desktopCLI(in: app, preferredExecutable: path, excluding: failed,
                                    verify: { trusted($0, requirement: team) }) { return cli }
        }
        return nil
    }

    static func needsDesktopRediscovery(_ environment: [String: String]) -> Bool {
        environment[sourceKey] == "desktop" &&
            environment["CODEX_QUOTA_CODEX"].map { !executableFile($0) } == true
    }

    struct ExecutableStamp: Decodable, Equatable {
        let device: Int32
        let inode: UInt64
        let changeSeconds: Int64
        let changeNanoseconds: Int64

        var fingerprint: String { "\(device):\(inode):\(changeSeconds):\(changeNanoseconds)" }

        private enum CodingKeys: String, CodingKey {
            case device, inode
            case changeSeconds = "change_seconds"
            case changeNanoseconds = "change_nanoseconds"
        }

        static func read(_ path: String) -> Self? {
            var metadata = stat()
            guard fstatat(AT_FDCWD, path, &metadata, 0) == 0 else { return nil }
            return Self(device: metadata.st_dev, inode: metadata.st_ino,
                        changeSeconds: Int64(metadata.st_ctimespec.tv_sec), changeNanoseconds: Int64(metadata.st_ctimespec.tv_nsec))
        }
    }

    struct FailedDesktopExecutable {
        private let path: String
        private let account: String
        let stamp: ExecutableStamp

        init?(environment: [String: String], stamp: ExecutableStamp) {
            guard environment[sourceKey] == "desktop", let path = environment["CODEX_QUOTA_CODEX"], path.hasPrefix("/") else { return nil }
            self.path = path
            account = environment["CODEX_HOME", default: ""]
            self.stamp = stamp
        }

        func matches(_ environment: [String: String]) -> Bool {
            environment[sourceKey] == "desktop" && environment["CODEX_QUOTA_CODEX"] == path &&
                environment["CODEX_HOME", default: ""] == account && ExecutableStamp.read(path) == stamp
        }
    }

    private static func executableFile(_ path: String) -> Bool {
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return false }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    enum DesktopRecoverySave {
        case saved, skipped, busy
    }

    // The watcher calls this with a signature-checked replacement only after
    // it returns usable quota. A concurrent installation or source change wins.
    static func saveRecoveredDesktopCLI(_ candidate: VerifiedDesktopCLI, previous: [String: String], app: URL, home: URL,
                                       failed: FailedDesktopExecutable? = nil) throws -> DesktopRecoverySave {
        do {
            return try withInstalledAgent(app: app, home: home) { agent in
                let saved = agent.environment
                guard previous[sourceKey] == "desktop", candidate.path != saved["CODEX_QUOTA_CODEX"],
                      saved["CODEX_QUOTA_CODEX"] == previous["CODEX_QUOTA_CODEX"],
                      saved["CODEX_HOME", default: ""] == previous["CODEX_HOME", default: ""],
                      needsDesktopRediscovery(saved) || failed?.matches(saved) == true,
                      candidate.isUnchanged else { return .skipped }
                try agent.replaceEnvironment(withExecutable(candidate.path, in: saved))
                return .saved
            }
        } catch QuotaInstallLock.Failure.busy {
            return .busy
        }
    }

    private static let directCLIKey = "directInstallVerifiedCodexPath"

    static func directReaderEnvironment(_ inherited: [String: String], defaults: UserDefaults = .standard) -> [String: String] {
        var environment = inherited
        environment["CODEX_HOME"] = ""
        if let path = defaults.string(forKey: directCLIKey), path.hasPrefix("/") {
            environment[sourceKey] = "custom"
            return withExecutable(path, in: environment)
        }
        environment[sourceKey] = "desktop"
        environment.removeValue(forKey: "CODEX_QUOTA_CODEX")
        return environment
    }

    static func repair(executable: String, app: URL, home: URL) throws -> [String: String] {
        if QuotaDistribution.current == .direct {
            let validated = try validatedSource(executable, app: app, previous: [:])
            UserDefaults.standard.set(executable, forKey: directCLIKey)
            return validated
        }
        return try withInstalledAgent(app: app, home: home) { agent in
            let environment = try validatedSource(executable, app: app, previous: agent.environment)
            try agent.replaceEnvironment(environment)
            return environment
        }
    }

    private static func validatedSource(_ executable: String, app: URL, previous: [String: String]) throws -> [String: String] {
        let selected = Self(selection: .custom(executable), previous: previous,
                            standalone: { nil }, desktop: { nil })
        try selected.check()
        let resources = app.appendingPathComponent("Contents/Resources")
        let bundled = Bundle(url: app)?.object(forInfoDictionaryKey: "QuotaBundledPython") as? Bool == true
        var environment = selected.environment
        if !bundled { environment["CODEX_QUOTA_PYTHON"] = previous["CODEX_QUOTA_PYTHON"] }
        let runtime: PythonRuntime.Launch
        do { runtime = try PythonRuntime.resolve(resources: resources, bundled: bundled, environment: environment) }
        catch {
            throw InstallFailure("无法找到额度读取所需的 Python，原额度来源已保留。",
                                 "The Python runtime for reading quota could not be found. Your previous quota source was kept.")
        }
        let result = try CodexPreflight.run(runtime.executable.path,
            runtime.arguments + [resources.appendingPathComponent("quota_reader.py").path, "--check-quota"],
            environment: runtime.environment, timeout: 10)
        guard result.status == 0, ["ok", "api-key"].contains(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw InstallFailure("新来源暂时读不到额度。原配置已保留，请检查登录或网络后重试。",
                                 "The new source could not read quota. Your previous selection is still active. Check sign-in or network access and try again.")
        }
        return environment
    }

    private static func withInstalledAgent<T>(app: URL, home: URL, _ work: (InstalledAgent) throws -> T) throws -> T {
        guard PythonRuntime.isInstalled(app, in: home) else {
            throw InstallFailure("请在已安装的额度圆环中更改额度来源。",
                                 "Change the quota source in the installed quota indicator.")
        }
        let support = home.appendingPathComponent("Library/Application Support/Codex Quota Overlay")
        let lock = try QuotaInstallLock(in: support)
        defer { withExtendedLifetime(lock) {} }
        try QuotaInstallLock.requireCompletedInstallation(in: support)
        return try work(InstalledAgent(app: app, home: home))
    }

    private struct InstalledAgent {
        let file: URL
        let bytes: Data
        let config: [String: Any]

        init(app: URL, home: URL) throws {
            let label = "com.wingsthy.codex.quotaoverlay"
            file = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
            bytes = try Data(contentsOf: file)
            guard let config = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
                  config["Label"] as? String == label,
                  (config["ProgramArguments"] as? [String])?.first ==
                      app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path else {
                throw InstallFailure("无法验证当前额度组件的启动配置。", "Could not verify the indicator’s launch configuration.")
            }
            self.config = config
        }

        var environment: [String: String] { config["EnvironmentVariables"] as? [String: String] ?? [:] }

        func replaceEnvironment(_ environment: [String: String]) throws {
            guard try Data(contentsOf: file) == bytes else {
                throw InstallFailure("启动配置已经变化，请重新选择。", "The launch configuration changed. Select the source again.")
            }
            var updated = config
            updated["EnvironmentVariables"] = environment
            let staged = file.deletingLastPathComponent().appendingPathComponent(".quota-source-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staged) }
            try PropertyListSerialization.data(fromPropertyList: updated, format: .xml, options: 0).write(to: staged, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
            guard rename(staged.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    func check() throws {
        do { try CodexPreflight.check(environment: environment) }
        catch let failure as CodexPreflight.Failure { throw preflightError(failure) }
    }

    private func preflightError(_ failure: CodexPreflight.Failure) -> InstallFailure {
        InstallFailure { language in
            let detail: String
            switch (source, failure) {
            case (.desktop, .signedOut):
                detail = language.text("请在 Codex 桌面客户端登录后重试。",
                                       "Sign in to the Codex desktop app and retry.")
            case (.desktop, .missing):
                detail = language.text("找不到通过签名检查的客户端 CLI。请安装或更新 Codex 桌面客户端。",
                                       "Could not find a verified CLI in the Codex desktop app. Install or update the app.")
            default: detail = failure.message(in: language)
            }
            return source.label(in: language) + "\n" + detail
        }
    }
}

