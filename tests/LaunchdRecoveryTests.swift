import AppKit
import Darwin
import Foundation

// Both modes use unique launchd labels and isolated app copies. The optional
// fixture CLI lets the real signed applications produce the startup reports.
@main
struct LaunchdRecoveryTests {
    private struct Fixture {
        let root: URL
        let id: UUID
        let binary: URL
        let nativeCLI: URL?
        let startupOnly: Bool

        var bundled: Bool { ProcessInfo.processInfo.environment["QUOTA_TEST_SOURCE_PAYLOAD"] != "1" }
        var backend: UserInstallation {
            let source: UserInstallation.SourceConfiguration? = bundled ? nil :
                .init(python: "/usr/bin/python3", preferSavedPython: false, cliOnPath: nil, accountDirectory: nil)
            return UserInstallation(home: root, manageService: false, source: source)
        }
        var domain: String { "gui/\(getuid())" }
        var label: String { "com.wingsthy.quota-test.\(id.uuidString)" }
        var target: String { "\(domain)/\(label)" }
        var exitFile: URL { root.appendingPathComponent("quit-worker") }

        init(root: URL, id: UUID, binary: URL, nativeCLI: String?, startupOnly: Bool) {
            if let nativeCLI {
                let configured = FileManager.default.homeDirectoryForCurrentUser
                let resolved = configured.resolvingSymlinksInPath()
                let cli = URL(fileURLWithPath: nativeCLI).resolvingSymlinksInPath()
                let parent = resolved.deletingLastPathComponent()
                precondition(resolved == root.resolvingSymlinksInPath() && resolved.lastPathComponent == "home" &&
                             parent.lastPathComponent.hasPrefix("quota-installed-startup-") && cli.deletingLastPathComponent() == parent,
                             "Native rollback testing requires the isolated fixture home and CLI")
                self.root = configured
                self.nativeCLI = cli
            } else {
                self.root = root
                self.nativeCLI = nil
            }
            self.id = id
            self.binary = binary
            self.startupOnly = startupOnly
        }

        func displayArguments(mode: String = "menuBar") -> [String] {
            let preferences = ["-quotaAlertsEnabled", "NO", "-quotaLocalHistory", "NO",
                               "-quotaAutoCheckUpdates", "NO", "-quotaUpdateFrequency", "never"]
            guard startupOnly else { return ["-quotaDisplayMode", mode] + preferences }
            let until = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
            return ["-quotaDisplayMode", "composer", "-quotaPauseUntil", "<date>\(until)</date>"] + preferences
        }

        func verifyPausedDisplay(_ receipt: QuotaLaunchStatus) throws {
            guard startupOnly else { return }
            guard receipt.placement == .paused,
                  let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
                  !windows.contains(where: { $0[kCGWindowOwnerPID as String] as? Int32 == receipt.pid }) else {
                throw InstallFailure("隔离组件未保持暂停显示。", "The signed fixture must report a paused display with no on-screen window.")
            }
        }

        func service(displayMode: String = "menuBar") -> InstallationService {
            let backend = backend
            let expected = backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").resolvingSymlinksInPath()
            let launchd = InstallationService.launchd(domain: domain, label: label, hasUnmanagedInstance: { _ in false },
                                                       processMatches: { pid, executable in
                executable.resolvingSymlinksInPath() == expected &&
                    LaunchdRecoveryTests.executable(of: pid) == (nativeCLI == nil ? binary : expected)
            })
            return InstallationService(inspect: launchd.inspect, stop: launchd.stop, start: { source, startNow in
                let data = try Data(contentsOf: source)
                var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
                let token = QuotaLaunchStatus.token(in: plist["ProgramArguments"] as! [String])
                let version = try UserInstallation.bundleInfo(backend.app)["CFBundleShortVersionString"] as! String
                plist["Label"] = label
                if let nativeCLI {
                    var arguments = [expected.path]
                    if let token { arguments.append(QuotaLaunchStatus.prefix + token.uuidString) }
                    arguments += displayArguments(mode: displayMode)
                    plist["ProgramArguments"] = arguments
                    plist["EnvironmentVariables"] = ["HOME": root.path, "CFFIXED_USER_HOME": root.path,
                                                      "CODEX_QUOTA_CODEX": token == nil ? nativeCLI.path : root.appendingPathComponent("unavailable-cli").path,
                                                      "CODEX_QUOTA_SOURCE": "custom", "CODEX_HOME": "",
                                                      "TMPDIR": root.deletingLastPathComponent().appendingPathComponent("tmp").path,
                                                      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
                } else if let token {
                    plist["ProgramArguments"] = [binary.path, "--worker", backend.support.path,
                                                 exitFile.path, version, token.uuidString]
                    plist.removeValue(forKey: "EnvironmentVariables")
                } else {
                    throw InstallFailure("模拟进程没有启动标识。", "The worker fixture requires a startup token.")
                }
                let fixturePlist = root.appendingPathComponent(label + ".plist")
                let encoded = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try encoded.write(to: fixturePlist, options: .atomic)
                try launchd.start(fixturePlist, startNow)
            }, hasUnmanagedInstance: launchd.hasUnmanagedInstance, processMatches: launchd.processMatches)
        }
    }

    static func main() {
        do { try run() }
        catch {
            fputs(QuotaLanguage.english.message(for: error) + "\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let binary = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        if arguments.first == "--worker" {
            let report = QuotaLaunchStatus(token: UUID(uuidString: arguments[4])!, version: arguments[3],
                                           pid: getpid(), reading: .available, placement: .menuBarOnly)
            try report.write(in: URL(fileURLWithPath: arguments[1]))
            while !FileManager.default.fileExists(atPath: arguments[2]) {
                Thread.sleep(forTimeInterval: 0.05)
            }
            return
        }
        if arguments.first == "--interrupt-upgrade" || arguments.first == "--interrupt-committed-upgrade" {
            let fixture = Fixture(root: URL(fileURLWithPath: arguments[1]), id: UUID(uuidString: arguments[2])!, binary: binary,
                                  nativeCLI: arguments.count > 4 ? arguments[4] : nil, startupOnly: arguments.contains("--startup-only"))
            let payload = URL(fileURLWithPath: arguments[3])
            let service = fixture.service()
            let backend = fixture.backend
            let interruption: InstallationStage = arguments.first == "--interrupt-committed-upgrade" ? .maintainBackups : .verify
            _ = try backend.install(payload: payload, serviceOverride: service, fault: { stage in
                guard stage == interruption else { return }
                let data = try Data(contentsOf: backend.agent)
                let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
                let token = QuotaLaunchStatus.token(in: plist["ProgramArguments"] as! [String])!
                try waitUntil {
                    guard let pid = try service.inspect().pid, let report = QuotaLaunchStatus.read(in: backend.support),
                          report.pid == pid, report.token == token, report.reading == .available else { return false }
                    try fixture.verifyPausedDisplay(report)
                    return true
                }
                kill(getpid(), SIGKILL)
            })
            preconditionFailure("The test installer must stop after bootstrapping the new service")
        }

        let fm = FileManager.default
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let fixture = Fixture(root: root, id: UUID(uuidString: arguments[1])!, binary: binary,
                              nativeCLI: arguments.count > 4 ? arguments[4] : nil, startupOnly: arguments.contains("--startup-only"))
        let service = fixture.service()
        defer {
            do {
                if try service.inspect().registered { try service.stop() }
                precondition(try! !service.inspect().registered)
                try fm.removeItem(at: root)
            } catch {
                preconditionFailure("Could not remove isolated launchd job \(fixture.target): \(error)")
            }
        }
        let payload = URL(fileURLWithPath: arguments[0])
        let previous = URL(fileURLWithPath: arguments[3])
        let verifyComposer = arguments.contains("--verify-upgraded-composer")
        if verifyComposer && (fixture.nativeCLI == nil || arguments.dropFirst(5).first != "--legacy") {
            throw InstallFailure("升级后定位测试需要已签名的旧版与模拟 CLI。",
                                 "The upgraded composer check requires a signed legacy fixture and a simulated CLI.")
        }
        if arguments.dropFirst(5).first == "--expect-unconfirmed-startup" {
            try verifyUnconfirmedStartup(payload: payload, fixture: fixture, service: service)
            return
        }
        if arguments.dropFirst(5).first == "--retention-series" {
            try verifyBackupRetention([previous] + arguments.dropFirst(6).map { URL(fileURLWithPath: $0) } + [payload],
                                      fixture: fixture, service: service)
            return
        }
        try UserInstallation.verify(previous, against: payload, bundled: fixture.bundled)
        let previousVersion = try version(previous)
        let candidateVersion = try version(payload)
        if previous != payload {
            precondition(previousVersion != candidateVersion, "Use two distinct bundle versions to test a cross-version rollback")
        }
        let cli = try fixture.nativeCLI ?? workerCLI(in: root)
        let backend = fixture.backend
        let appearance = backend.support.appendingPathComponent("appearance.json")
        let appearanceSettings = Data(##"{"fontSize":16,"normalColor":"#2D7C55"}"##.utf8)
        if fixture.nativeCLI != nil {
            try fm.createDirectory(at: backend.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try appearanceSettings.write(to: appearance)
        }
        let legacy = arguments.dropFirst(5).first == "--legacy"
        if fixture.nativeCLI != nil && !legacy {
            let accountHome = backend.home.appendingPathComponent("selected-account")
            try fm.createDirectory(at: accountHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: backend.agent.deletingLastPathComponent(), withIntermediateDirectories: true)
            let configuration = ["EnvironmentVariables": ["CODEX_HOME": accountHome.path]]
            try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0)
                .write(to: backend.agent, options: .atomic)
        }
        let originalToken: UUID?
        if legacy {
            _ = try backend.install(payload: previous, selection: .custom(cli.path))
            var agent = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as! [String: Any]
            agent["ProgramArguments"] = [backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path]
            try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0).write(to: backend.agent)
            try service.start(backend.agent, true)
            originalToken = nil
        } else {
            let first = try backend.install(payload: previous, selection: .custom(cli.path), serviceOverride: service)
            precondition(first.status?.version == previousVersion)
            originalToken = first.status?.token
        }
        let trace = cli.deletingLastPathComponent().appendingPathComponent("requests.jsonl")
        let expectedExecutable = backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay")
        func waitForPrevious(previousPID: Int32? = nil, count: Int) throws -> Int32 {
            var verified: Int32?
            try waitUntil {
                guard let pid = try service.inspect().pid, pid != previousPID,
                      service.processMatches(pid, expectedExecutable) else { return false }
                if legacy {
                    guard let log = try? String(contentsOf: trace, encoding: .utf8),
                          log.split(separator: "\n").count == count else { return false }
                } else {
                    guard let receipt = QuotaLaunchStatus.read(in: backend.support), receipt.token == originalToken,
                          receipt.pid == pid, receipt.version == previousVersion, receipt.reading == .available else { return false }
                    try fixture.verifyPausedDisplay(receipt)
                }
                verified = pid
                return true
            }
            return verified!
        }
        let originalPID = try waitForPrevious(count: 1)
        let oldInode = try inode(backend.app)
        let oldAgent = try Data(contentsOf: backend.agent)

        if fixture.nativeCLI != nil {
            let wrong = root.appendingPathComponent("Wrong Signing Identity.app")
            try UserInstallation.run("/usr/bin/ditto", [payload.path, wrong.path])
            defer { try? fm.removeItem(at: wrong) }
            try UserInstallation.run("/usr/bin/codesign", ["--force", "--sign", "-", wrong.path])
            do {
                _ = try backend.install(payload: wrong, serviceOverride: service)
                preconditionFailure("An upgrade signed by a different identity must be rejected")
            } catch {
                guard QuotaLanguage.english.message(for: error).contains("different signing identities") else { throw error }
            }
            let current = try service.inspect()
            precondition(current.registered && current.pid == originalPID && service.processMatches(originalPID, expectedExecutable))
            precondition(try! inode(backend.app) == oldInode && Data(contentsOf: backend.agent) == oldAgent)
            precondition(!backend.hasInterruptedInstallation)
            print("The installer refused the different signing identity and kept the original signed process running.")
        }

        try interruptUpgrade(fixture, payload: payload)
        try verifyInterruptedVersion(backend, version: candidateVersion, previousInode: oldInode, previousToken: originalToken)
        precondition(try! backend.recoverInterrupted(payload: payload, serviceOverride: service) == .rolledBack)
        _ = try waitForPrevious(previousPID: originalPID, count: 3)
        precondition(try! inode(backend.app) == oldInode && Data(contentsOf: backend.agent) == oldAgent)
        precondition(try! version(backend.app) == previousVersion)
        print("Live launchd rolled back \(candidateVersion) to running \(previousVersion) after the installer was killed")

        if fixture.nativeCLI == nil {
            var invalidateNextReceipt = false
            let interruptedService = InstallationService(inspect: service.inspect, stop: service.stop, start: { plist, startNow in
                try service.start(plist, startNow)
                guard invalidateNextReceipt else { return }
                invalidateNextReceipt = false
                let pid = try waitForPrevious(count: 0)
                guard let report = QuotaLaunchStatus.read(in: backend.support), report.pid == pid else {
                    throw InstallFailure("找不到模拟旧版进程的回执。", "The previous worker's receipt is missing.")
                }
                try QuotaLaunchStatus(token: report.token, version: "wrong-version", pid: pid,
                    reading: report.reading, placement: report.placement).write(in: backend.support)
            }, hasUnmanagedInstance: service.hasUnmanagedInstance, processMatches: service.processMatches)
            do {
                _ = try backend.install(payload: payload, serviceOverride: interruptedService, startupTimeout: 2, fault: { stage in
                    if stage == .verify {
                        invalidateNextReceipt = true
                        throw InstallFailure("隔离验证故障", "Injected launch verification fault")
                    }
                })
                preconditionFailure("The upgrade and the first rollback should both report failure")
            } catch {
                let reason = QuotaLanguage.english.message(for: error)
                precondition(reason.contains("Injected launch verification fault") &&
                             reason.contains("The indicator did not confirm startup"), reason)
            }
            let unconfirmed = try service.inspect()
            precondition(unconfirmed.pid != nil && backend.hasInterruptedInstallation)
            let reopened = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 3)
            let restoredPID = try waitForPrevious(previousPID: unconfirmed.pid, count: 0)
            precondition(reopened == .rolledBack && restoredPID != unconfirmed.pid && !backend.hasInterruptedInstallation)
            precondition(try! inode(backend.app) == oldInode && Data(contentsOf: backend.agent) == oldAgent)
            print("Live launchd restarted the unconfirmed previous worker with the original signed app and launch configuration.")

            try Data().write(to: fixture.exitFile)
        } else {
            try QuotaLoginStartup.set(false, home: fixture.root, app: backend.app)
            try service.stop()
            try service.start(backend.agent, false)
        }
        try waitUntil { try service.inspect().registered && service.inspect().pid == nil }
        if fixture.nativeCLI == nil { try fm.removeItem(at: fixture.exitFile) }
        let idleAgent = try Data(contentsOf: backend.agent)
        try interruptUpgrade(fixture, payload: payload)
        try verifyInterruptedVersion(backend, version: candidateVersion, previousInode: oldInode, previousToken: originalToken)
        precondition(try! backend.recoverInterrupted(payload: payload, serviceOverride: service) == .rolledBack)
        let idleDeadline = ProcessInfo.processInfo.systemUptime + 0.6
        while ProcessInfo.processInfo.systemUptime < idleDeadline {
            let state = try service.inspect()
            precondition(state.registered && state.pid == nil, "An idle job started during rollback")
            Thread.sleep(forTimeInterval: 0.05)
        }
        precondition(try! inode(backend.app) == oldInode && Data(contentsOf: backend.agent) == idleAgent)
        try UserInstallation.run("/bin/launchctl", ["kickstart", fixture.target])
        _ = try waitForPrevious(count: 5)
        precondition(try! version(backend.app) == previousVersion)
        print("Live launchd rolled back \(candidateVersion) to idle \(previousVersion) and accepted a later manual start")

        let committed = fixture.nativeCLI == nil || fixture.startupOnly
            ? try verifyCommittedRecovery(fixture, payload: payload, service: service, candidateVersion: candidateVersion,
                                         previousInode: oldInode, previousToken: originalToken,
                                         recoveryInstaller: fixture.startupOnly ? arguments.dropFirst(6).first : nil)
            : nil
        if fixture.nativeCLI != nil {
            if verifyComposer && NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.openai.codex" {
                throw InstallFailure("升级完成定位验证前，Codex 已离开前台。",
                                     "Codex left the foreground before the final upgrade location check.")
            }
            let upgradedService = verifyComposer ? fixture.service(displayMode: "composer") : service
            let completed = committed == nil ? try backend.install(payload: payload, serviceOverride: upgradedService) : nil
            try waitUntil {
                let receipt = QuotaLaunchStatus.read(in: backend.support)
                return receipt?.reading == .available && (!verifyComposer || receipt?.placement == .aligned)
            }
            let upgraded = QuotaLaunchStatus.read(in: backend.support)
            if let upgraded { try fixture.verifyPausedDisplay(upgraded) }
            let running = try service.inspect()
            let savedAppearance = try Data(contentsOf: appearance)
            let startsAtLogin = try QuotaLoginStartup.read(home: backend.home, app: backend.app)
            precondition(upgraded?.version == candidateVersion && upgraded?.token == (committed?.token ?? completed?.status?.token))
            precondition(running.pid == upgraded?.pid && savedAppearance == appearanceSettings && !startsAtLogin)
            let newAgent = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as! [String: Any]
            let oldAgent = try PropertyListSerialization.propertyList(from: idleAgent, format: nil) as! [String: Any]
            precondition((newAgent["EnvironmentVariables"] as? [String: String]) == (oldAgent["EnvironmentVariables"] as? [String: String]))
            let recoveredBackup = committed.map { URL(fileURLWithPath: backend.app.path + ".backup-\($0.token)") }
            guard let backup = recoveredBackup ?? completed?.backup, try version(backup) == previousVersion else {
                preconditionFailure("A completed upgrade must retain the previous signed version")
            }
            try UserInstallation.verify(backup, against: payload, bundled: fixture.bundled)
            print("Signed \(candidateVersion) completed a later upgrade with the old appearance, source, and disabled login setting.")
            if verifyComposer {
                print("The upgraded signed component reported a visible indicator on the foreground Codex composer using the existing Accessibility grant.")
            }
            try backend.uninstall(serviceOverride: upgradedService)
            try waitUntil { try !upgradedService.inspect().registered }
            precondition(!fm.fileExists(atPath: backend.app.path) && !fm.fileExists(atPath: backend.agent.path))
            precondition(try! Data(contentsOf: appearance) == appearanceSettings && version(backup) == previousVersion)
            print("Uninstall stopped the isolated signed service, removed its app and login entry, and retained its style and signed backup.")
            try verifyDirectUninstall(payload: payload, fixture: fixture, cli: cli, trace: trace)
            if fixture.startupOnly {
                print("All signed fixture processes reported paused display and no visible window.")
            }
        }
    }

    private static func verifyCommittedRecovery(_ fixture: Fixture, payload: URL, service: InstallationService,
                                                 candidateVersion: String, previousInode: UInt64,
                                                 previousToken: UUID?, recoveryInstaller: String?) throws -> QuotaLaunchStatus {
        let backend = fixture.backend
        try interruptUpgrade(fixture, payload: payload, afterCommit: true)
        try verifyInterruptedVersion(backend, version: candidateVersion, previousInode: previousInode,
                                     previousToken: previousToken)
        guard let receipt = QuotaLaunchStatus.read(in: backend.support), try service.inspect().pid == receipt.pid else {
            throw InstallFailure("已提交的测试组件进程未得到确认。", "The committed test process did not match its receipt.")
        }
        let newAgent = try Data(contentsOf: backend.agent)
        let expected = InstallationRecovery.committed(maintenanceWarning: nil)
        if fixture.startupOnly {
            guard let recoveryInstaller else {
                throw InstallFailure("缺少签名安装器的恢复入口。", "The signed installer is required for native recovery.")
            }
            let message = try UserInstallation.run(recoveryInstaller, ["--recover"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard [.english, .chinese].contains(where: { expected.message(in: $0) == message }) else {
                throw InstallFailure("签名安装器未确认保留已提交的版本。", "The signed installer did not confirm that the committed version was kept: \(message)")
            }
            print("The signed installer reported that the committed upgrade was kept.")
        } else if try backend.recoverInterrupted(payload: payload, serviceOverride: service) != expected {
            throw InstallFailure("模拟恢复结果不是保留已提交的版本。", "The fixture did not report committed recovery.")
        }
        let retained = try backupTokens(in: backend.support.appendingPathComponent("managed-backups.json"))
        guard try service.inspect().pid == receipt.pid, try Data(contentsOf: backend.agent) == newAgent,
              retained == [receipt.token],
              QuotaLaunchStatus.read(in: backend.support) == receipt, !backend.hasInterruptedInstallation else {
            throw InstallFailure("恢复改变了已提交的测试组件或备份未登记。", "Recovery changed the committed test process or did not register its backup.")
        }
        try fixture.verifyPausedDisplay(receipt)
        print("Live launchd kept the committed PID and launch configuration during interrupted backup recovery")
        return receipt
    }

    private static func verifyDirectUninstall(payload: URL, fixture: Fixture, cli: URL, trace: URL) throws {
        let backend = fixture.backend
        _ = try backend.install(payload: payload, selection: .custom(cli.path))
        let configuration = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as! [String: Any]
        let arguments = configuration["ProgramArguments"] as! [String]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = arguments.dropFirst().filter { !$0.hasPrefix("--first-run-setup=") } +
            fixture.displayArguments()
        process.environment = ProcessInfo.processInfo.environment.merging(configuration["EnvironmentVariables"] as! [String: String]) { _, value in value }
        process.currentDirectoryURL = backend.home
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                // This child belongs to the temporary installation in this test.
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        try waitUntil {
            guard let receipt = QuotaLaunchStatus.read(in: backend.support), receipt.pid == process.processIdentifier,
                  receipt.reading == .available,
                  (try? String(contentsOf: trace, encoding: .utf8).split(separator: "\n").count) == 7 else { return false }
            try fixture.verifyPausedDisplay(receipt)
            return true
        }
        try backend.uninstall()
        try waitUntil { !process.isRunning }
        precondition(process.terminationStatus == 0 && !FileManager.default.fileExists(atPath: backend.app.path))
        precondition(!FileManager.default.fileExists(atPath: backend.agent.path))
        print("Uninstall asked the directly launched test app to quit and confirmed a successful exit.")
    }

    private static func verifyUnconfirmedStartup(payload: URL, fixture: Fixture, service: InstallationService) throws {
        guard let cli = fixture.nativeCLI else {
            throw InstallFailure("首次打开测试需要模拟 CLI。", "The unconfirmed startup test requires a local fixture CLI.")
        }
        let backend = fixture.backend
        let inspected = InstallationService(inspect: service.inspect, stop: {
            let state = try service.inspect()
            if let pid = state.pid, let executable = executable(of: pid) {
                let installed = backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").resolvingSymlinksInPath()
                let origin = executable == installed ? "installed path" :
                    (executable.path.contains("/AppTranslocation/") ? "App Translocation" : "unrecognized path")
                print("The job had a PID and its executable came from the \(origin).")
            }
            print("Startup receipt present: \(QuotaLaunchStatus.read(in: backend.support) != nil).")
            let report = try UserInstallation.run("/bin/launchctl", ["print", fixture.target], allowFailure: true)
            let fields = ["state =", "runs =", "last exit code =", "last terminating signal =", "spawn error ="]
            for line in report.split(separator: "\n") {
                let value = line.trimmingCharacters(in: .whitespaces)
                if fields.contains(where: value.hasPrefix) { print(value) }
            }
            try service.stop()
        }, start: service.start, hasUnmanagedInstance: service.hasUnmanagedInstance, processMatches: service.processMatches)
        var rolledBack = false
        do { _ = try backend.install(payload: payload, selection: .custom(cli.path), serviceOverride: inspected) }
        catch {
            let message = QuotaLanguage.english.message(for: error)
            guard message.contains("Could not verify startup."),
                  message.contains("macOS may still be waiting for first-open approval"),
                  message.contains("The installation was rolled back.") else { throw error }
            rolledBack = true
        }
        guard rolledBack, !FileManager.default.fileExists(atPath: backend.app.path),
              !FileManager.default.fileExists(atPath: backend.agent.path), !backend.hasInterruptedInstallation,
              try !service.inspect().registered else {
            throw InstallFailure("启动未确认后未完整回滚。", "Unconfirmed startup did not produce a complete first-install rollback.")
        }
        print("The production installer rolled back the app, launch job and transaction after missing the startup report.")
    }

    private static func verifyBackupRetention(_ payloads: [URL], fixture: Fixture, service: InstallationService) throws {
        guard let cli = fixture.nativeCLI, payloads.count == 11 else {
            throw InstallFailure("备份保留测试需使用 11 份签名组件。", "Backup retention requires eleven signed native payloads.")
        }
        let backend = fixture.backend
        let versions = try payloads.map(version)
        guard zip(versions, versions.dropFirst()).allSatisfy({ $0.compare($1, options: .numeric) == .orderedAscending }) else {
            throw InstallFailure("备份保留测试需要按从旧到新排列。", "Pass the retention payloads from oldest to newest.")
        }
        let index = backend.support.appendingPathComponent("managed-backups.json")
        let manual = URL(fileURLWithPath: backend.app.path + ".backup-\(UUID())")
        let appFolder = backend.app.deletingLastPathComponent()
        let statuses = QuotaLanguage.english

        func require(_ condition: @autoclosure () throws -> Bool, _ failure: String) throws {
            if try !condition() { throw InstallFailure("备份保留测试失败。", failure) }
        }
        func expectReading(_ version: String) throws {
            let executable = backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay")
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as? [String: Any]
            guard let args = plist?["ProgramArguments"] as? [String], let token = QuotaLaunchStatus.token(in: args) else {
                throw InstallFailure("暂存配置缺少启动标识。", "Expected a startup token in the installed fixture agent.")
            }
            try waitUntil {
                guard let pid = try service.inspect().pid, service.processMatches(pid, executable),
                      let report = QuotaLaunchStatus.read(in: backend.support) else { return false }
                return report.pid == pid && report.token == token && report.version == version && report.reading == .available
            }
        }
        func inspectBackups(_ expected: [String], payload: URL, manualInode: UInt64) throws {
            let ids = try backupTokens(in: index)
            let backups = ids.map { URL(fileURLWithPath: backend.app.path + ".backup-\($0)") }
            try require(backups.map(version) == expected, "The retained apps did not match the two most recent verified versions.")
            for backup in backups { try UserInstallation.verify(backup, against: payload) }
            let onDisk = try FileManager.default.contentsOfDirectory(atPath: appFolder.path)
                .filter { $0.hasPrefix(backend.app.lastPathComponent + ".backup-") }
            try require(Set(onDisk) == Set((backups + [manual]).map(\.lastPathComponent)),
                        "The on-disk backups did not match the registry and the manual copy.")
            try require(inode(manual) == manualInode && version(manual) == versions[0], "The unregistered copy changed.")
            try UserInstallation.verify(manual, against: payload)
        }

        _ = try backend.install(payload: payloads[0], selection: .custom(cli.path), serviceOverride: service)
        try expectReading(versions[0])
        _ = try UserInstallation.run("/usr/bin/ditto", [backend.app.path, manual.path])
        let manualInode = try inode(manual)
        for offset in 1..<payloads.count {
            let payload = payloads[offset]
            if offset == payloads.count - 1 {
                let previousIndex = try Data(contentsOf: index)
                let previousAgent = try Data(contentsOf: backend.agent)
                var reachedCommit = false
                do {
                    _ = try backend.install(payload: payload, serviceOverride: service, fault: { stage in
                        guard stage == .commit else { return }
                        try expectReading(versions[offset])
                        reachedCommit = true
                        throw InstallFailure("隔离提交故障。", "Injected retention commit failure.")
                    })
                } catch {
                    try require(reachedCommit && statuses.message(for: error).contains("Injected retention commit failure."),
                                "The upgrade failed before the intended commit fault.")
                }
                try require(reachedCommit, "The final upgrade did not reach the commit fault.")
                try expectReading(versions[offset - 1])
                try require(Data(contentsOf: index) == previousIndex && Data(contentsOf: backend.agent) == previousAgent &&
                            !backend.hasInterruptedInstallation, "The failed commit changed the registry or launch configuration.")
                try inspectBackups(Array(versions[..<(offset - 1)].suffix(2)), payload: payload, manualInode: manualInode)
                print("Failed commit kept both managed backups and the manual copy, and restored \(versions[offset - 1]).")
            }
            let result = try backend.install(payload: payload, serviceOverride: service)
            try require(result.maintenanceWarning == nil, "Backup maintenance warned on a successful upgrade.")
            try expectReading(versions[offset])
            let expected = Array(versions[..<offset].suffix(2))
            try inspectBackups(expected, payload: payload, manualInode: manualInode)
            print("Upgrade \(offset): \(versions[offset]) retained \(expected.joined(separator: ", ")).")
        }
    }

    private static func verifyInterruptedVersion(_ backend: UserInstallation, version expected: String,
                                                 previousInode: UInt64, previousToken: UUID?) throws {
        let report = QuotaLaunchStatus.read(in: backend.support)
        precondition(backend.hasInterruptedInstallation && report?.version == expected && report?.token != previousToken)
        precondition(try! inode(backend.app) != previousInode && version(backend.app) == expected)
    }

    private static func version(_ app: URL) throws -> String {
        guard let version = try UserInstallation.bundleInfo(app)["CFBundleShortVersionString"] as? String else {
            throw InstallFailure("测试应用没有版本号。", "The test app has no version.")
        }
        return version
    }

    private static func interruptUpgrade(_ fixture: Fixture, payload: URL, afterCommit: Bool = false) throws {
        let process = Process()
        process.executableURL = fixture.binary
        process.arguments = [afterCommit ? "--interrupt-committed-upgrade" : "--interrupt-upgrade",
                             fixture.root.path, fixture.id.uuidString, payload.path]
        if let cli = fixture.nativeCLI { process.arguments?.append(cli.path) }
        if fixture.startupOnly { process.arguments?.append("--startup-only") }
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL else {
            throw InstallFailure("隔离安装器未到达预期的中断点。", "The isolated installer did not reach the expected interruption.")
        }
    }

    private static func workerCLI(in root: URL) throws -> URL {
        let cli = root.appendingPathComponent("fixture-codex")
        try Data("""
        #!/bin/sh
        case "$*" in
          --version) echo 'codex-cli 1.0.0' ;;
          'login status') echo 'Logged in using ChatGPT' ;;
          *) exit 1 ;;
        esac
        """.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return cli
    }

    private static func waitUntil(_ condition: () throws -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            if try condition() { return }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw InstallFailure("隔离测试服务未进入预期状态。", "The isolated job did not enter the expected state.")
    }

    private static func backupTokens(in index: URL) throws -> [UUID] {
        try JSONDecoder().decode([UserInstallation.ManagedBackup].self, from: Data(contentsOf: index)).map(\.token)
    }

    private static func inode(_ url: URL) throws -> UInt64 {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as! NSNumber).uint64Value
    }

    private static func executable(of pid: Int32) -> URL? {
        var bytes = [CChar](repeating: 0, count: 4_096)
        let count = bytes.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        return count > 0 ? URL(fileURLWithPath: String(cString: bytes)).resolvingSymlinksInPath() : nil
    }
}
