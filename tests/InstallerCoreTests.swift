import Foundation

@main
struct InstallerCoreTests {
    static func executable(at url: URL, script: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(("#!/bin/sh\n" + script).utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func expectFailure(_ message: String, _ action: () throws -> Void) {
        do { try action(); preconditionFailure("Expected preflight to fail") }
        catch {
            let detail = QuotaLanguage.chinese.message(for: error)
            precondition(detail.contains(message), detail)
        }
    }

    private static func firstOpenBackend(home: URL) -> UserInstallation {
        let source: UserInstallation.SourceConfiguration? = ProcessInfo.processInfo.environment["QUOTA_TEST_SOURCE_PAYLOAD"] == "1"
            ? .init(python: "/usr/bin/python3", preferSavedPython: false, cliOnPath: nil, accountDirectory: nil) : nil
        return UserInstallation(home: home, manageService: false, source: source)
    }

    static func main() throws {
        if CommandLine.arguments[1] == "--hold-lock" {
            let lock = try QuotaInstallLock(in: URL(fileURLWithPath: CommandLine.arguments[2]))
            FileHandle.standardOutput.write(Data([1]))
            withExtendedLifetime(lock) { Thread.sleep(forTimeInterval: 60) }
            return
        }
        if CommandLine.arguments[1] == "--interrupt-install" {
            let arguments = CommandLine.arguments
            let backend = firstOpenBackend(home: URL(fileURLWithPath: arguments[2]))
            let payload = URL(fileURLWithPath: arguments[3])
            let interruption: InstallationStage
            switch arguments[4] {
            case "after-bootstrap": interruption = .verify
            case "after-commit": interruption = .maintainBackups
            default: interruption = .agent
            }
            let selection: CodexCLISelection = arguments.count > 5 ? .custom(arguments[5]) : .automatic
            let firstOpen: ((URL, UUID, () throws -> Bool) throws -> Void)? = arguments[4] == "first-open" ? { _, _, _ in
                Darwin.kill(getpid(), SIGKILL)
            } : nil
            _ = try backend.install(payload: payload, selection: selection, serviceOverride: persistentService(backend),
                                    startupTimeout: 0.3, firstOpen: firstOpen, fault: { stage in
                if stage == interruption { Darwin.kill(getpid(), SIGKILL) }
            })
            preconditionFailure("The interrupted subprocess must be terminated")
        }
        if CommandLine.arguments[1] == "--interrupt-recovery" {
            let backend = UserInstallation(home: URL(fileURLWithPath: CommandLine.arguments[2]), manageService: false)
            let payload = URL(fileURLWithPath: CommandLine.arguments[3])
            _ = try backend.recoverInterrupted(payload: payload, serviceOverride: persistentService(backend, terminateOnStart: true), startupTimeout: 0.3)
            preconditionFailure("The interrupted recovery must be terminated")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quota-install-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = UserInstallation(home: root, manageService: false)
        let globalApp = URL(fileURLWithPath: "/Applications/Codex Quota Overlay.app")
        precondition(QuotaDistribution.resolve(dragInstall: true, app: globalApp, home: root) == .direct)
        let legacyHome = root.appendingPathComponent("old-user")
        let legacyAgent = legacyHome.appendingPathComponent("Library/LaunchAgents/com.wingsthy.codex.quotaoverlay.plist")
        try FileManager.default.createDirectory(at: legacyAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: legacyAgent)
        precondition(QuotaDistribution.resolve(dragInstall: true, app: globalApp, home: legacyHome) == .legacyAtOtherPath)
        precondition(QuotaDistribution.resolve(dragInstall: true, app: legacyHome.appendingPathComponent("Applications/Codex Quota Overlay.app"), home: legacyHome) == .legacy)
        let suite = "quota-direct-source-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let selection = CodexCLIConfiguration.directReaderEnvironment(["CODEX_QUOTA_CODEX": "/old", "CODEX_HOME": "/old/account"], defaults: defaults)
        precondition(selection["CODEX_QUOTA_SOURCE"] == "desktop" && selection["CODEX_QUOTA_CODEX"] == nil && selection["CODEX_HOME"] == "")
        let payload = URL(fileURLWithPath: CommandLine.arguments[1])
        if CommandLine.arguments.dropFirst(2).first == "--saved-desktop-trust-only" {
            do { try testSavedDesktopCLITrust(in: root) }
            catch { fputs("\(QuotaLanguage.english.message(for: error))\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.dropFirst(2).first == "--first-install-sources-only" {
            do { try testDefaultAccountFallback(in: root) }
            catch { fputs("\(QuotaLanguage.english.message(for: error))\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.dropFirst(2).first == "--first-open-only" {
            do { try testFirstOpen(backend: firstOpenBackend(home: root), payload: payload) }
            catch { fputs("\(QuotaLanguage.english.message(for: error))\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.dropFirst(2).first == "--backup-provenance-only" {
            try testBackupProvenance(root: root, payload: payload)
            return
        }
        let launch = QuotaLaunchStatus(token: UUID(), version: "1.6.4", pid: 1,
                                       reading: .checking, placement: .needsPermission)
        precondition(launch.message(in: .english).contains("Accessibility"))
        precondition(launch.message(in: .chinese).contains("辅助功能"))
        precondition(launch.detail(in: .english).contains("permission required"))
        precondition(launch.detail(in: .chinese).contains("待授权"))
        do {
            try CodexPreflight.check(environment: [:])
            preconditionFailure("Expected missing CLI")
        } catch {
            precondition(QuotaLanguage.english.message(for: error).contains("Codex CLI was not found"))
        }
        try UserInstallation.verify(payload)
        try testDefaultAccountFallback(in: root.appendingPathComponent("fresh-cli-sources"))
        try testSavedDesktopCLITrust(in: root.appendingPathComponent("saved-desktop-trust"))
        try testPreflightOutput(at: root.appendingPathComponent("noisy/codex"))
        expectFailure("找不到 Codex CLI") { try CodexPreflight.check(environment: [:]) }
        expectFailure("路径不可用") {
            _ = try backend.install(payload: payload, selection: .custom(root.appendingPathComponent("missing/codex").path))
        }
        precondition(!FileManager.default.fileExists(atPath: backend.app.path))
        precondition(!FileManager.default.fileExists(atPath: backend.agent.path))

        let defaultCLI = root.appendingPathComponent(".local/bin/codex")
        let customCLI = root.appendingPathComponent("Custom Bin/codex")
        let account = root.appendingPathComponent("Dedicated Account").path
        let loggedIn = """
        case "$*" in
          --version) echo 'codex-cli 0.172.0' ;;
          'login status') echo 'Logged in using ChatGPT' >&2 ;;
          *) exit 9 ;;
        esac
        """
        if CommandLine.arguments.dropFirst(2).first == "--backup-finalization-only" {
            try executable(at: defaultCLI, script: loggedIn)
            do { try testInterruptedBackupFinalization(root: root, payload: payload, cli: defaultCLI) }
            catch { fputs("\(QuotaLanguage.english.message(for: error))\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.dropFirst(2).first == "--rollback-launch-only" {
            try executable(at: defaultCLI, script: loggedIn)
            do { try testLifecycle(root: root, payload: payload, cli: defaultCLI, rollbackLaunchOnly: true) }
            catch { fputs("\(QuotaLanguage.english.message(for: error))\n", stderr); exit(1) }
            return
        }
        let desktop = root.appendingPathComponent("Renamed ChatGPT.app")
        let embedded = desktop.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        try executable(at: embedded, script: loggedIn)
        let info = desktop.appendingPathComponent("Contents/Info.plist")
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.openai.codex"], format: .xml, options: 0).write(to: info)
        var changedDuringVerification = false
        let changedCandidate = CodexCLIConfiguration.desktopCLI(in: desktop) { path in
            guard !changedDuringVerification else { return false }
            changedDuringVerification = true
            try! Data("#!/bin/sh\nexit 44\n".utf8).write(to: path, options: .atomic)
            try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
            return true
        }
        guard changedDuringVerification, changedCandidate == nil else {
            fputs("Discovery returned a different executable than the one it verified.\n", stderr)
            exit(1)
        }
        try executable(at: embedded, script: loggedIn)
        if CommandLine.arguments.dropFirst(2).first == "--desktop-discovery-only" { return }
        precondition(CodexCLIConfiguration.desktopCLI(in: desktop, verify: { _ in true })?.url == embedded.resolvingSymlinksInPath())
        precondition(CodexCLIConfiguration.desktopCLI(in: desktop, verify: { _ in false }) == nil,
                     "Auto-detection must reject an untrusted desktop executable")
        try FileManager.default.removeItem(at: embedded)
        let outside = root.appendingPathComponent("outside/codex")
        try executable(at: outside, script: loggedIn)
        try FileManager.default.createSymbolicLink(at: embedded, withDestinationURL: outside)
        precondition(CodexCLIConfiguration.desktopCLI(in: desktop, verify: { _ in true }) == nil,
                     "Auto-detection must stay inside the desktop bundle")
        let movedDesktop = desktop.appendingPathComponent("Contents/Resources/relocated/tools/codex")
        try executable(at: movedDesktop, script: loggedIn)
        precondition(CodexCLIConfiguration.desktopCLI(in: desktop, verify: { _ in true })?.path ==
                     movedDesktop.resolvingSymlinksInPath().path)
        try FileManager.default.removeItem(at: movedDesktop)
        let legacy = desktop.appendingPathComponent("Contents/Resources/codex")
        try executable(at: legacy, script: loggedIn)
        precondition(CodexCLIConfiguration.desktopCLI(in: desktop, verify: { _ in true })?.url == legacy.resolvingSymlinksInPath())
        try executable(at: movedDesktop, script: loggedIn)
        let preferred = CodexCLIConfiguration.desktopCLI(in: desktop, preferredExecutable: movedDesktop.path, verify: { _ in true })
        let fallback = CodexCLIConfiguration.desktopCLI(in: desktop, preferredExecutable: movedDesktop.path) {
            $0 == legacy.resolvingSymlinksInPath()
        }
        guard preferred?.url == movedDesktop.resolvingSymlinksInPath(), fallback?.url == legacy.resolvingSymlinksInPath() else {
            fputs("Discovery must prefer a verified saved executable and reject an unverified preferred path.\n", stderr)
            exit(1)
        }
        let failedLegacy = CodexCLIConfiguration.FailedDesktopExecutable(
            environment: ["CODEX_QUOTA_SOURCE": "desktop", "CODEX_QUOTA_CODEX": legacy.path],
            stamp: CodexCLIConfiguration.ExecutableStamp.read(legacy.path)!)!
        let alternate = CodexCLIConfiguration.desktopCLI(in: desktop, excluding: failedLegacy) { $0.path == movedDesktop.resolvingSymlinksInPath().path }
        precondition(alternate?.url == movedDesktop.resolvingSymlinksInPath(),
                     "A verified relocated executable must be discoverable when the old path still exists")
        precondition(CodexCLIConfiguration.desktopCLI(in: desktop, excluding: failedLegacy, verify: { _ in false }) == nil)
        try FileManager.default.removeItem(at: movedDesktop)

        try executable(at: defaultCLI, script: loggedIn)
        let initialSource = try backend.checkCLI(selection: .automatic)
        precondition(initialSource == .standalone)
        let standaloneOnly = CodexCLIConfiguration(selection: .automatic, previous: [:],
                                                    standalone: { defaultCLI.path }, desktop: { preconditionFailure("No alternate source needed") })
        precondition(standaloneOnly.source == .standalone)
        let desktopOnly = CodexCLIConfiguration(selection: .automatic, previous: [:],
                                                 standalone: { nil }, desktop: { legacy.path })
        try desktopOnly.check()
        precondition(desktopOnly.source == .desktop)
        let noCLI = CodexCLIConfiguration(selection: .automatic, previous: [:], standalone: { nil }, desktop: { nil })
        expectFailure("找不到 Codex CLI") { try noCLI.check() }

        let useDesktop = CodexCLIConfiguration(selection: .desktop,
                                               previous: ["CODEX_HOME": account, "CODEX_QUOTA_CODEX": defaultCLI.path],
                                               standalone: { preconditionFailure("Explicit desktop must not check standalone") },
                                               desktop: { legacy.path })
        precondition(useDesktop.source == .desktop && useDesktop.environment["CODEX_HOME"] == "")
        precondition(useDesktop.environment["CODEX_QUOTA_CODEX"] == legacy.path)
        let missingPath = root.appendingPathComponent("old-codex").path
        let knownDesktop = ["CODEX_QUOTA_SOURCE": "desktop", "CODEX_QUOTA_CODEX": missingPath, "CODEX_HOME": account]
        let recovered = CodexCLIConfiguration(selection: .automatic, previous: knownDesktop,
                                               standalone: { preconditionFailure("Must preserve desktop source") },
                                               desktop: { legacy.path })
        precondition(recovered.environment["CODEX_QUOTA_CODEX"] == legacy.path && recovered.environment["CODEX_HOME"] == account)
        let keepCustom = CodexCLIConfiguration(selection: .automatic,
            previous: knownDesktop.merging(["CODEX_QUOTA_SOURCE": "custom"], uniquingKeysWith: { _, new in new }),
            standalone: { preconditionFailure("Must preserve custom source") },
            desktop: { preconditionFailure("Must not switch accounts automatically") })
        precondition(keepCustom.environment["CODEX_QUOTA_CODEX"] == missingPath)
        let useStandalone = CodexCLIConfiguration(selection: .standalone, previous: ["CODEX_HOME": account],
                                                  standalone: { defaultCLI.path },
                                                  desktop: { preconditionFailure("Explicit standalone must not check desktop") })
        precondition(useStandalone.environment["CODEX_HOME"] == "")
        let signedOut = loggedIn.replacingOccurrences(of: "echo 'Logged in using ChatGPT' >&2", with: "echo 'Not logged in' >&2; exit 1")
        try testSavedDesktopCLIRecovery(at: URL(fileURLWithPath: missingPath), replacement: legacy.path,
                                        previous: knownDesktop, signedOut: signedOut, loggedIn: loggedIn)
        try executable(at: defaultCLI, script: signedOut)
        expectFailure("Codex CLI 尚未登录") { try standaloneOnly.check() }
        try useDesktop.check()
        let initialBundled = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
            standalone: { defaultCLI.path }, desktop: { legacy.path })
        precondition(initialBundled.source == .desktop && initialBundled.environment["CODEX_QUOTA_CODEX"] == legacy.path)
        try executable(at: defaultCLI, script: loggedIn.replacingOccurrences(of: "Logged in using ChatGPT", with: "Logged in using an API key"))
        let bundledWithoutAPIKey = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
            standalone: { defaultCLI.path }, desktop: { legacy.path })
        precondition(bundledWithoutAPIKey.source == .desktop)
        let apiOnly = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
            standalone: { defaultCLI.path }, desktop: { nil })
        precondition(apiOnly.source == .standalone)
        try executable(at: defaultCLI, script: loggedIn.replacingOccurrences(of: "Logged in using ChatGPT", with: "Unexpected sign-in result"))
        let unknownFallback = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
            standalone: { defaultCLI.path }, desktop: { legacy.path })
        precondition(unknownFallback.source == .desktop)
        try executable(at: defaultCLI, script: signedOut)
        expectFailure("独立 CLI") {
            _ = try CodexCLIConfiguration.checked(selection: .standalone, previous: [:], allowBundledFallback: true,
                standalone: { defaultCLI.path }, desktop: { preconditionFailure("An explicit source must keep its login context") })
        }
        expectFailure("上次使用的 CLI") {
            _ = try CodexCLIConfiguration.checked(selection: .automatic,
                previous: ["CODEX_QUOTA_CODEX": defaultCLI.path, CodexCLIConfiguration.sourceKey: "standalone"],
                allowBundledFallback: false, standalone: { defaultCLI.path },
                desktop: { preconditionFailure("An update must keep its saved source") })
        }
        try executable(at: legacy, script: signedOut)
        expectFailure("请在 Codex 桌面客户端登录") { try useDesktop.check() }
        expectFailure("独立 CLI\nCodex CLI 尚未登录") {
            _ = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
                standalone: { defaultCLI.path }, desktop: { legacy.path })
        }
        expectFailure("客户端内置 CLI\n请在 Codex 桌面客户端登录") {
            _ = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
                standalone: { defaultCLI.path }, desktop: { legacy.path })
        }
        try executable(at: legacy, script: loggedIn.replacingOccurrences(of: "Logged in using ChatGPT", with: "PRIVATE-FIXTURE"))
        expectFailure("无法确认 Codex CLI 的 ChatGPT 登录状态") { try useDesktop.check() }
        try executable(at: legacy, script: loggedIn)
        try useDesktop.check()
        try executable(at: defaultCLI, script: loggedIn)
        let stillStandalone = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
            standalone: { defaultCLI.path }, desktop: { preconditionFailure("A usable first choice needs no second probe") })
        precondition(stillStandalone.source == .standalone)
        // The executable can be in a directory with spaces and can depend on
        // sibling binaries, as npm-based installs do in version-managed paths.
        let sibling = customCLI.deletingLastPathComponent().appendingPathComponent("quota-fixture-node")
        try executable(at: sibling, script: "exit 0\n")
        let customScript = """
        command -v quota-fixture-node >/dev/null || exit 11
        [ "${CODEX_HOME##*/}" = 'Dedicated Account' ] || exit 12
        \(loggedIn)
        """
        try executable(at: customCLI, script: customScript)
        let previous: [String: Any] = ["EnvironmentVariables": [
            "CODEX_QUOTA_PYTHON": "/user/python", "PYTHONPATH": "/user/modules",
            "CODEX_QUOTA_CODEX": defaultCLI.path, "CODEX_HOME": account
        ]]
        try FileManager.default.createDirectory(at: backend.agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: previous, format: .xml, options: 0).write(to: backend.agent)
        let legacyLock = backend.support.appendingPathComponent("install.lock")
        try FileManager.default.createDirectory(at: legacyLock, withIntermediateDirectories: true)
        let first = try backend.install(payload: payload, selection: .custom(customCLI.path))
        precondition(first.backup == nil && first.source == .custom)
        precondition(try! QuotaLoginStartup.read(home: root, app: backend.app))
        try QuotaLoginStartup.set(false, home: root, app: backend.app)
        precondition(try! !QuotaLoginStartup.read(home: root, app: backend.app))
        let firstAgentData = try Data(contentsOf: backend.agent)
        let firstAgent = try PropertyListSerialization.propertyList(from: firstAgentData, format: nil) as! [String: Any]
        let firstArguments = firstAgent["ProgramArguments"] as! [String]
        precondition(firstArguments.count == 3 && QuotaLaunchStatus.token(in: firstArguments) != nil)
        precondition(firstArguments[0] == backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path)
        let setupPrefix = "--first-run-setup="
        precondition(firstArguments[1].hasPrefix(setupPrefix) && UUID(uuidString: String(firstArguments[1].dropFirst(setupPrefix.count))) != nil)
        let sentinel = backend.support.appendingPathComponent("appearance.json")
        try Data("preserved settings".utf8).write(to: sentinel)
        let upgrade = try backend.install(payload: payload)
        precondition(upgrade.source == .saved)
        precondition(upgrade.backup.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        let preserved = try Data(contentsOf: sentinel)
        precondition(preserved == Data("preserved settings".utf8))
        let installedAgent = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as! [String: Any]
        precondition(installedAgent["RunAtLoad"] as? Bool == false && installedAgent["KeepAlive"] == nil,
                     "An upgrade must preserve the user's decision about start at login")
        let upgradeArguments = installedAgent["ProgramArguments"] as! [String]
        precondition(upgradeArguments.count == 2 && QuotaLaunchStatus.token(in: upgradeArguments) != nil)
        let env = installedAgent["EnvironmentVariables"] as! [String: String]
        precondition(env == ["CODEX_QUOTA_SOURCE": "custom", "CODEX_QUOTA_CODEX": customCLI.path, "CODEX_HOME": account,
                             "PATH": customCLI.deletingLastPathComponent().path
                                 + ":/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"])

        let originalAgent = try Data(contentsOf: backend.agent)
        let uncheckedAgent = UserInstallation(home: root.appendingPathComponent("Unverified Agent Fixture"), manageService: false)
        try FileManager.default.createDirectory(at: uncheckedAgent.agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: uncheckedAgent.agent, withDestinationURL: backend.agent)
        expectFailure("无法安全读取") { _ = try uncheckedAgent.checkCLI() }
        let badCLI = root.appendingPathComponent("different-codex")
        try executable(at: badCLI, script: "echo 'unrelated executable'\n")
        expectFailure("无法运行 Codex CLI") { try backend.checkCLI(selection: .custom(badCLI.path)) }
        try executable(at: customCLI, script: customScript.replacingOccurrences(of: "echo 'Logged in using ChatGPT' >&2", with: "echo 'Not logged in' >&2; exit 1"))
        expectFailure("尚未登录") { _ = try backend.install(payload: payload) }
        let afterRejectedUpgrade = try Data(contentsOf: backend.agent)
        precondition(afterRejectedUpgrade == originalAgent)
        try UserInstallation.verify(backend.app, against: payload)
        try executable(at: customCLI, script: customScript.replacingOccurrences(of: "Logged in using ChatGPT", with: "Logged in using an API key - PRIVATE-FIXTURE"))
        let apiSource = try backend.checkCLI()
        precondition(apiSource == .saved, "A saved API key source remains usable without changing accounts")
        try executable(at: badCLI, script: "exec /bin/sleep 30\n")
        var timeoutEnvironment = env
        timeoutEnvironment["CODEX_QUOTA_CODEX"] = badCLI.path
        let started = ProcessInfo.processInfo.systemUptime
        expectFailure("检查超时") { try CodexPreflight.check(environment: timeoutEnvironment, timeout: 0.1) }
        precondition(ProcessInfo.processInfo.systemUptime - started < 3)
        try executable(at: customCLI, script: customScript)

        // A real replacement failure must restore the app and leave the old
        // plist untouched. Deny atomic writes only in this temporary fixture.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backend.agent.deletingLastPathComponent().path)
        do { _ = try backend.install(payload: payload); preconditionFailure("Read-only agent directory must fail") }
        catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backend.agent.deletingLastPathComponent().path)
        let rolledBackAgent = try Data(contentsOf: backend.agent)
        precondition(originalAgent == rolledBackAgent)
        try UserInstallation.verify(backend.app, against: payload)
        // Identity mismatch must fail before stopping or replacing the old app.
        let wrong = root.appendingPathComponent("Wrong Identity.app")
        try UserInstallation.run("/usr/bin/ditto", [payload.path, wrong.path])
        try UserInstallation.run("/usr/bin/codesign", ["--force", "--sign", "-", wrong.path])
        do { _ = try backend.install(payload: wrong); preconditionFailure("Must reject a different signing identity") }
        catch {
            precondition(QuotaLanguage.chinese.message(for: error).contains("签名身份不同"))
            precondition(QuotaLanguage.english.message(for: error).contains("different signing identities"))
        }
        try UserInstallation.verify(backend.app, against: payload)
        let explicitSwitch = try backend.install(payload: payload, selection: .standalone)
        precondition(explicitSwitch.source == .standalone && explicitSwitch.backup != nil)
        let switchedAgent = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as! [String: Any]
        let switched = switchedAgent["EnvironmentVariables"] as! [String: String]
        precondition(switched["CODEX_QUOTA_CODEX"] == defaultCLI.path && switched["CODEX_HOME"] == "")
        precondition(FileManager.default.fileExists(atPath: legacyLock.path))
        // The login preflight fixtures above rewrite the CLI before restoring it.
        let currentDesktopCLI = CodexCLIConfiguration.desktopCLI(in: desktop, verify: { _ in true })!
        try testDesktopRecovery(backend, replacement: currentDesktopCLI, fixture: root)
        try testSourceRepair(backend, fixture: root, loggedIn: loggedIn)
        try testLock(in: backend.support)
        try testFirstOpen(backend: UserInstallation(home: root.appendingPathComponent("first-open"), manageService: false), payload: payload)
        try testLifecycle(root: root, payload: payload, cli: defaultCLI)
        try testInterruptedUpgrade(root: root, payload: payload, cli: defaultCLI)
        try testInterruptedBackupFinalization(root: root, payload: payload, cli: defaultCLI)
        try testBackupProvenance(root: root.appendingPathComponent("backup-provenance"), payload: payload)
        try testUninstall(root: root, payload: payload, cli: defaultCLI)
        print("CLI preflight and native installer install/update/identity/config preservation tests passed")
    }

    private static func testDefaultAccountFallback(in directory: URL) throws {
        let standalone = directory.appendingPathComponent("standalone/codex")
        let desktop = directory.appendingPathComponent("desktop/codex")
        let fixture = """
        case "$*" in
          --version) echo 'codex-cli 0.172.0' ;;
          'login status') echo 'Not logged in' >&2; exit 1 ;;
          *) exit 9 ;;
        esac
        """
        try executable(at: standalone, script: fixture)
        try executable(at: desktop, script: fixture.replacingOccurrences(of: "echo 'Not logged in' >&2; exit 1",
                                                                          with: "echo 'Logged in using ChatGPT' >&2"))
        let installation = UserInstallation(home: directory, manageService: false)
        precondition(installation.packagedDefaultSelection == .desktop)
        let selected = try CodexCLIConfiguration.checked(selection: installation.packagedDefaultSelection, previous: [:],
            allowBundledFallback: true, standalone: { preconditionFailure("Desktop install must not probe standalone") },
            desktop: { desktop.path })
        precondition(selected.source == .desktop)
        let desktopSignedOut = standalone.path
        expectFailure("请在 Codex 桌面客户端登录") {
            _ = try CodexCLIConfiguration.checked(selection: installation.packagedDefaultSelection, previous: [:],
                allowBundledFallback: true, standalone: { preconditionFailure("Do not switch logins on a desktop error") },
                desktop: { desktopSignedOut })
        }
        try FileManager.default.createDirectory(at: installation.agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: installation.agent)
        precondition(installation.packagedDefaultSelection == .automatic)
        let account = directory.appendingPathComponent("explicit-account").path
        let choice = CodexCLIConfiguration(selection: .standalone, previous: [:], standaloneAccount: account,
                                          standalone: { standalone.path }, desktop: { nil })
        precondition(choice.environment["CODEX_HOME"] == account)
        var desktopChecks = 0
        func desktopCLI() -> String? {
            desktopChecks += 1
            return desktop.path
        }
        let fallback = try CodexCLIConfiguration.checked(selection: .automatic, previous: ["CODEX_HOME": ""],
            allowBundledFallback: true, standalone: { standalone.path }, desktop: desktopCLI)
        guard fallback.source == .desktop, fallback.environment["CODEX_HOME"] == "", desktopChecks == 1 else {
            throw InstallFailure("空的 CODEX_HOME 应沿用默认账号并允许首次自动选择。",
                                 "An empty CODEX_HOME must keep the default login and allow first-install fallback.")
        }
        for (environment, allowFallback) in [(["CODEX_HOME": directory.appendingPathComponent("custom-account").path], true),
                                              (["CODEX_HOME": ""], false)] {
            do {
                _ = try CodexCLIConfiguration.checked(selection: .automatic, previous: environment,
                    allowBundledFallback: allowFallback, standalone: { standalone.path }, desktop: desktopCLI)
                throw InstallFailure("已有安装或指定账号目录时不能切换来源。", "The saved or explicitly selected login must stay selected.")
            } catch let failure as InstallFailure where failure.message(in: .english).contains("Codex CLI is signed out.") {
                guard desktopChecks == 1 else {
                    throw InstallFailure("已有安装或指定账号目录时不能探测另一账号。", "The source must not probe another login in this case.")
                }
            }
        }
        let onlyStandalone = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
            standalone: { desktop.path }, desktop: { preconditionFailure("A working primary must be used immediately") })
        precondition(onlyStandalone.source == .standalone)
        let onlyDesktop = try CodexCLIConfiguration.checked(selection: .desktop, previous: ["CODEX_HOME": account], allowBundledFallback: false,
            standalone: { preconditionFailure("An explicit desktop choice must use the desktop login") }, desktop: desktopCLI)
        precondition(onlyDesktop.source == .desktop && onlyDesktop.environment["CODEX_HOME"] == "")
        expectFailure("请在 Codex 桌面客户端登录") {
            _ = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
                standalone: { standalone.path }, desktop: { standalone.path })
        }
        for login in ["echo 'ambiguous'; exit 1", "exec /bin/sleep 9"] {
            try executable(at: standalone, script: fixture.replacingOccurrences(of: "echo 'Not logged in' >&2; exit 1", with: login))
            let result = try CodexCLIConfiguration.checked(selection: .automatic, previous: [:], allowBundledFallback: true,
                standalone: { standalone.path }, desktop: desktopCLI)
            precondition(result.source == .desktop && result.environment["CODEX_HOME"] == "")
        }
        print("First-install CLI fallback accepts the default login without changing an explicit or existing login.")
    }

    private static func testUninstall(root: URL, payload: URL, cli: URL) throws {
        let backend = UserInstallation(home: root.appendingPathComponent("uninstall fixture"), manageService: false)
        _ = try backend.install(payload: payload, selection: .custom(cli.path))
        let expectedPath = backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path
        let original = try Data(contentsOf: backend.agent)
        let style = backend.support.appendingPathComponent("appearance.json")
        let preserved = Data("fixture-style".utf8)
        try preserved.write(to: style)
        let foreign = try PropertyListSerialization.data(fromPropertyList: ["Label": UserInstallation.label,
                                                                            "ProgramArguments": ["/usr/bin/true"]],
                                                         format: .xml, options: 0)
        var status = InstallationService.Status(registered: true, pid: nil, program: expectedPath)
        var matchesProcess = true
        var stopCount = 0
        var inspectionsWhileStopping = 0
        let service = InstallationService(inspect: {
            if stopCount != 0 {
                inspectionsWhileStopping += 1
                if inspectionsWhileStopping > 1 { status = .init(registered: false, pid: nil) }
            }
            return status
        }, stop: {
            stopCount += 1
        }, start: { _, _ in preconditionFailure("Uninstall must not start a service") },
           hasUnmanagedInstance: { _ in false }, processMatches: { _, _ in matchesProcess })

        let pending = QuotaInstallLock.pendingFile(in: backend.support)
        try Data().write(to: pending)
        expectFailure("上次安装尚未恢复") { try backend.uninstall(serviceOverride: service) }
        try FileManager.default.removeItem(at: pending)
        do {
            let lock = try QuotaInstallLock(in: backend.support)
            withExtendedLifetime(lock) {
                expectFailure("正在进行") { try backend.uninstall(serviceOverride: service) }
            }
        }
        try foreign.write(to: backend.agent)
        expectFailure("未指向") { try backend.uninstall(serviceOverride: service) }
        precondition(try! Data(contentsOf: backend.agent) == foreign)
        try original.write(to: backend.agent)
        status.program = "/usr/bin/true"
        expectFailure("未指向") { try backend.uninstall(serviceOverride: service) }
        status = .init(registered: true, pid: 42, program: expectedPath)
        matchesProcess = false
        expectFailure("未指向") { try backend.uninstall(serviceOverride: service) }
        precondition(stopCount == 0 && FileManager.default.fileExists(atPath: backend.app.path))
        precondition(try! Data(contentsOf: backend.agent) == original)

        matchesProcess = true
        try backend.uninstall(serviceOverride: service)
        try backend.uninstall(serviceOverride: service)
        precondition(stopCount == 1 && inspectionsWhileStopping >= 2 && !FileManager.default.fileExists(atPath: backend.app.path))
        precondition(!FileManager.default.fileExists(atPath: backend.agent.path) && (try! Data(contentsOf: style)) == preserved)
        print("Uninstall preserved foreign jobs and settings, rejected concurrent changes, and removed the matching installation once")
    }

    private static func testPreflightOutput(at cli: URL) throws {
        try executable(at: cli, script: """
        [ "$PWD" = / ] || exit 2
        if read -r input; then exit 3; fi
        case "$*" in
          --version) echo 'codex-cli 1.0.0' ;;
          'login status') echo 'Logged in using ChatGPT' >&2 ;;
          *) exit 1 ;;
        esac
        exec /bin/dd if=/dev/zero bs=65536 count=16 2>/dev/null
        """)
        let environment = ["CODEX_QUOTA_CODEX": cli.path]
        do { try CodexPreflight.check(environment: environment, timeout: 2) }
        catch { preconditionFailure("A valid CLI must not time out while writing output: \(QuotaLanguage.english.message(for: error))") }
        let result = try CodexPreflight.run(cli.path, ["login", "status"], environment: environment, timeout: 2)
        precondition(result.status == 0 && result.output.hasPrefix("Logged in using ChatGPT\n"))
        precondition(result.output.utf8.count == 4096, "Only the original bounded prefix may be retained")

        let childFile = cli.deletingLastPathComponent().appendingPathComponent("child.pid")
        var wrapperEnvironment = environment
        wrapperEnvironment["QUOTA_PREFLIGHT_CHILD_FILE"] = childFile.path
        try executable(at: cli, script: """
        /bin/sleep 8 &
        echo "$!" > "$QUOTA_PREFLIGHT_CHILD_FILE"
        echo 'Logged in using ChatGPT'
        """)
        var began = ProcessInfo.processInfo.systemUptime
        let inheritedPipe = try CodexPreflight.run(cli.path, ["login", "status"], environment: wrapperEnvironment, timeout: 2)
        precondition(inheritedPipe.status == 0 && inheritedPipe.output == "Logged in using ChatGPT\n")
        precondition(ProcessInfo.processInfo.systemUptime - began < 3, "The probe must not wait for a descendant to close its pipe")
        try confirmPreflightChildStopped(childFile)

        try FileManager.default.removeItem(at: childFile)
        try executable(at: cli, script: """
        trap '' TERM
        /bin/sleep 8 &
        child=$!
        echo "$child" > "$QUOTA_PREFLIGHT_CHILD_FILE"
        wait "$child"
        """)
        expectFailure("检查超时") { _ = try CodexPreflight.run(cli.path, [], environment: wrapperEnvironment, timeout: 1.5) }
        try confirmPreflightChildStopped(childFile)

        try executable(at: cli, script: "trap '' TERM\nexec /usr/bin/yes PRIVATE-FIXTURE\n")
        began = ProcessInfo.processInfo.systemUptime
        expectFailure("检查超时") { _ = try CodexPreflight.run(cli.path, [], environment: environment, timeout: 0.1) }
        precondition(ProcessInfo.processInfo.systemUptime - began < 3, "Continuous output must not delay the timeout")
    }

    private static func confirmPreflightChildStopped(_ pidFile: URL) throws {
        let contents = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(contents), pid > 1 else { throw CocoaError(.fileReadCorruptFile) }
        // A terminated descendant may briefly be a zombie while launchd collects it.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.5
        repeat {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-p", String(pid), "-o", "stat="]
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            let state = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if state.isEmpty || state.hasPrefix("Z") { return }
            Thread.sleep(forTimeInterval: 0.02)
        } while ProcessInfo.processInfo.systemUptime < deadline
        preconditionFailure("CLI preflight left its fixture's child running")
    }

    private static func testSavedDesktopCLIRecovery(at saved: URL, replacement: String, previous: [String: String],
                                                    signedOut: String, loggedIn: String) throws {
        try executable(at: saved, script: "exit 9\n")
        func check(_ environment: [String: String], desktop: () -> String?) throws -> CodexCLIConfiguration {
            try CodexCLIConfiguration.checked(selection: .automatic, previous: environment, allowBundledFallback: false,
                                               standalone: { preconditionFailure("A repair must not change the saved CLI source") },
                                               desktop: desktop)
        }

        let selected: CodexCLIConfiguration
        do { selected = try check(previous, desktop: { replacement }) }
        catch { preconditionFailure("A signed replacement must recover a broken saved desktop executable: \(QuotaLanguage.english.message(for: error))") }
        precondition(selected.source == .saved && selected.environment["CODEX_QUOTA_CODEX"] == replacement)
        precondition(selected.environment["CODEX_QUOTA_SOURCE"] == "desktop")
        precondition(selected.environment["CODEX_HOME"] == previous["CODEX_HOME"])

        expectFailure("无法运行 Codex CLI") { _ = try check(previous, desktop: { saved.path }) }
        var custom = previous
        custom["CODEX_QUOTA_SOURCE"] = "custom"
        expectFailure("无法运行 Codex CLI") {
            _ = try check(custom, desktop: { preconditionFailure("A broken custom executable must not select another source automatically") })
        }

        try executable(at: saved, script: signedOut)
        expectFailure("尚未登录") {
            _ = try check(previous, desktop: { saved.path })
        }
        try executable(at: saved, script: loggedIn)
        let current = try check(previous, desktop: { saved.path })
        precondition(current.environment["CODEX_QUOTA_CODEX"] == saved.path)
        try FileManager.default.removeItem(at: saved)
    }

    private static func testSavedDesktopCLITrust(in root: URL) throws {
        let saved = root.appendingPathComponent("previous/codex")
        let replacement = root.appendingPathComponent("verified/codex")
        let marker = saved.deletingLastPathComponent().appendingPathComponent("ran")
        let account = root.appendingPathComponent("Account Home").path
        let loggedIn = """
        case "$*" in
          --version) echo 'codex-cli 0.1.0' ;;
          'login status') echo 'Logged in using ChatGPT' ;;
          *) exit 2 ;;
        esac
        """
        try executable(at: saved, script: "touch \"\(marker.path)\"\n" + loggedIn)
        try executable(at: replacement, script: loggedIn)
        let previous = ["CODEX_QUOTA_CODEX": saved.path, "CODEX_QUOTA_SOURCE": "desktop", "CODEX_HOME": account]
        let checked = try CodexCLIConfiguration.checked(selection: .automatic, previous: previous,
            allowBundledFallback: false, standalone: { nil }, desktop: { replacement.path })
        guard checked.source == .saved, checked.environment["CODEX_QUOTA_CODEX"] == replacement.path,
              checked.environment["CODEX_HOME"] == account, !FileManager.default.fileExists(atPath: marker.path) else {
            throw InstallFailure("安装器执行了未经验证的已保存路径。", "The installer used the saved path without verifying the desktop CLI.")
        }
        do {
            _ = try CodexCLIConfiguration.checked(selection: .automatic, previous: previous, allowBundledFallback: false,
                standalone: { nil }, desktop: { nil })
            throw InstallFailure("无法验证客户端 CLI 时应停止。", "Preflight must stop when no trusted desktop CLI is available.")
        } catch let failure as InstallFailure where failure.message(in: .english).contains("path is unavailable") {
            guard !FileManager.default.fileExists(atPath: marker.path) else {
                throw InstallFailure("无法验证时执行了已保存路径。", "Preflight executed the unverified CLI.")
            }
        }
        try executable(at: saved, script: "exit 9\n")
        let recovered = try CodexCLIConfiguration.checked(selection: .automatic, previous: previous,
            allowBundledFallback: false, standalone: { nil }, desktop: { saved.path },
            desktopReplacement: { $0.matches(previous) ? replacement.path : nil })
        guard recovered.environment["CODEX_QUOTA_CODEX"] == replacement.path,
              recovered.environment["CODEX_HOME"] == account else {
            throw InstallFailure("无法运行的客户端 CLI 应保留账号并查找其他可信路径。",
                                 "An unusable trusted desktop executable must recover without changing the login directory.")
        }
        print("Saved desktop sources use a verified executable before preflight and retain their login directory.")
    }

    static func testDesktopRecovery(_ backend: UserInstallation, replacement: CodexCLIConfiguration.VerifiedDesktopCLI,
                                    fixture: URL) throws {
        let before = try Data(contentsOf: backend.agent)
        defer { try! before.write(to: backend.agent, options: .atomic) }
        var agent = try PropertyListSerialization.propertyList(from: before, format: nil) as! [String: Any]
        let previousPath = fixture.appendingPathComponent("retired-desktop/codex").path
        try FileManager.default.createDirectory(atPath: previousPath, withIntermediateDirectories: true)
        let loginDirectory = fixture.appendingPathComponent("Desktop account").path
        let previous = ["CODEX_QUOTA_CODEX": previousPath, "CODEX_QUOTA_SOURCE": "desktop",
                        "CODEX_HOME": loginDirectory, "UNCHANGED": "value"]
        func save(_ environment: [String: String]) throws {
            agent["EnvironmentVariables"] = environment
            try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
                .write(to: backend.agent, options: .atomic)
        }
        try save(previous)
        do {
            let old = try Data(contentsOf: backend.agent)
            let lock = try QuotaInstallLock(in: backend.support)
            defer { withExtendedLifetime(lock) {} }
            let blocked = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                             app: backend.app, home: backend.home)
            let unchanged = try Data(contentsOf: backend.agent)
            precondition(blocked == .busy && unchanged == old,
                         "An active installation should defer the write without changing the saved source")
        }
        let persisted = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                           app: backend.app, home: backend.home)
        precondition(persisted == .saved, "The same recovery should save after the installation lock is released")
        let bytes = try Data(contentsOf: backend.agent)
        let newAgent = try PropertyListSerialization.propertyList(from: bytes, format: nil) as! [String: Any]
        let env = newAgent["EnvironmentVariables"] as! [String: String]
        precondition(env["CODEX_QUOTA_CODEX"] == replacement.path && env["CODEX_HOME"] == loginDirectory)
        precondition(env["CODEX_QUOTA_SOURCE"] == "desktop" && env["UNCHANGED"] == "value")
        precondition(newAgent["ProgramArguments"] as? [String] == agent["ProgramArguments"] as? [String])
        precondition(!CodexCLIConfiguration.needsDesktopRediscovery(env))
        let relaunched = PythonRuntime.installedReaderEnvironment(previous, bundle: backend.app, home: backend.home,
                                                                  useSavedSelection: true)
        precondition(relaunched["CODEX_QUOTA_CODEX"] == replacement.path && relaunched["CODEX_HOME"] == loginDirectory,
                     "The next managed launch must prefer the recovered path over its stale launchd environment")
        for (key, value) in [("CODEX_QUOTA_SOURCE", "custom"), ("CODEX_HOME", fixture.path),
                             ("CODEX_QUOTA_CODEX", fixture.appendingPathComponent("other").path)] {
            var changed = previous
            changed[key] = value
            try save(changed)
            let expected = try Data(contentsOf: backend.agent)
            let saved = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                          app: backend.app, home: backend.home)
            precondition(saved == .skipped)
            let actual = try Data(contentsOf: backend.agent)
            precondition(expected == actual, "A delayed rediscovery must preserve a newer selection")
        }
        try save(previous)
        try FileManager.default.removeItem(atPath: previousPath)
        try executable(at: URL(fileURLWithPath: previousPath), script: "exit 0")
        let originalRestored = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                                app: backend.app, home: backend.home)
        precondition(originalRestored == .skipped, "If the saved executable returns during discovery, preserve the current path")

        let stamp = CodexCLIConfiguration.ExecutableStamp.read(previousPath)!
        let failed = CodexCLIConfiguration.FailedDesktopExecutable(environment: previous, stamp: stamp)!
        precondition(failed.matches(previous))
        let updated = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                        app: backend.app, home: backend.home, failed: failed)
        precondition(updated == .saved, "A safely identified failed executable can be replaced even when it exists")
        let repaired = PythonRuntime.installedReaderEnvironment(previous, bundle: backend.app, home: backend.home, useSavedSelection: true)
        precondition(repaired["CODEX_QUOTA_CODEX"] == replacement.path && repaired["CODEX_HOME"] == loginDirectory)

        let customSource = previous.merging(["CODEX_QUOTA_SOURCE": "custom"]) { _, replacement in replacement }
        precondition(CodexCLIConfiguration.FailedDesktopExecutable(environment: customSource, stamp: stamp) == nil)
        try save(previous.merging(["CODEX_HOME": fixture.path]) { _, replacement in replacement })
        let afterAccountChange = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                                  app: backend.app, home: backend.home, failed: failed)
        precondition(afterAccountChange == .skipped)

        try save(previous)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: previousPath), options: .atomic)
        precondition(!failed.matches(previous))
        let afterExecutableChange = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                                     app: backend.app, home: backend.home, failed: failed)
        precondition(afterExecutableChange == .skipped, "Do not replace a repaired executable based on an older failure")

        try FileManager.default.removeItem(atPath: previousPath)
        let beforeReplacementChanged = try Data(contentsOf: backend.agent)
        try Data("#!/bin/sh\nexit 44\n".utf8).write(to: replacement.url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: replacement.path)
        let changedReplacement = try CodexCLIConfiguration.saveRecoveredDesktopCLI(replacement, previous: previous,
                                                                                   app: backend.app, home: backend.home)
        let afterReplacementChanged = try Data(contentsOf: backend.agent)
        precondition(!replacement.isUnchanged && changedReplacement == .skipped &&
                     beforeReplacementChanged == afterReplacementChanged,
                     "A different executable must not inherit the verified candidate's result")
        print("Desktop recovery kept the saved source when the verified replacement changed before the write.")
    }

    static func testSourceRepair(_ backend: UserInstallation, fixture: URL, loggedIn: String) throws {
        let failing = fixture.appendingPathComponent("broken-cli")
        try executable(at: failing, script: loggedIn)
        var configuration = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent),
                                                                        format: nil) as! [String: Any]
        var saved = configuration["EnvironmentVariables"] as! [String: String]
        saved["CODEX_QUOTA_PYTHON"] = "/nonexistent external Python"
        configuration["EnvironmentVariables"] = saved
        try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0)
            .write(to: backend.agent, options: .atomic)
        let before = try Data(contentsOf: backend.agent)
        expectFailure("新来源暂时读不到额度") {
            _ = try CodexCLIConfiguration.repair(executable: failing.path, app: backend.app, home: backend.home)
        }
        precondition((try! Data(contentsOf: backend.agent)) == before)
        let rpc = fixture.appendingPathComponent("read-quota.py")
        try Data("""
        import json, sys
        for line in sys.stdin:
            message = json.loads(line)
            if message.get('method') == 'initialize':
                print(json.dumps({'id': message['id'], 'result': {}}), flush=True)
            elif message.get('method') == 'account/rateLimits/read':
                print(json.dumps({'id': message['id'], 'result': {'rateLimits': {'primary': {'usedPercent': 10}}}}), flush=True)
        """.utf8).write(to: rpc)
        let fixed = fixture.appendingPathComponent("replacement-cli")
        let python = backend.app.appendingPathComponent("Contents/Resources/Python/bin/python3")
        try executable(at: fixed, script: """
        if [ "$1" = app-server ]; then
          exec "\(python.path)" -I -S -B "\(rpc.path)"
        fi
        \(loggedIn)
        """)
        let environment = try CodexCLIConfiguration.repair(executable: fixed.path, app: backend.app, home: backend.home)
        precondition(environment["CODEX_QUOTA_CODEX"] == fixed.path && environment["CODEX_QUOTA_SOURCE"] == "custom" &&
                     environment["CODEX_QUOTA_PYTHON"] == nil, "Packaged repair must keep using its private Python")
        let newAgent = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as! [String: Any]
        precondition(newAgent["EnvironmentVariables"] as? [String: String] == environment)
    }

    static func testLock(in support: URL) throws {
        let child = Process(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--hold-lock", support.path]
        child.standardOutput = output
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() } }
        precondition(try! output.fileHandleForReading.read(upToCount: 1) == Data([1]))
        expectFailure("正在进行") { _ = try QuotaInstallLock(in: support) }
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        let newLock = try QuotaInstallLock(in: support)
        withExtendedLifetime(newLock) {}
        let bad = support.appendingPathComponent("blocked-fixture")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bad.appendingPathComponent("install.flock"),
                                                   withDestinationURL: support.appendingPathComponent("install.flock"))
        expectFailure("无法锁定安装目录") { _ = try QuotaInstallLock(in: bad) }
    }

    static func testFirstOpen(backend: UserInstallation, payload: URL) throws {
        let fm = FileManager.default
        let cli = backend.home.appendingPathComponent("fixture/codex")
        try executable(at: cli, script: "case \"$*\" in --version) echo 'codex-cli 1.0';; 'login status') echo 'Logged in using ChatGPT';; *) exit 1;; esac\n")
        let downloaded = backend.home.appendingPathComponent("Downloaded.app")
        try UserInstallation.run("/usr/bin/ditto", [payload.path, downloaded.path])
        try UserInstallation.run("/usr/bin/xattr", ["-w", "com.apple.quarantine", "0083;00000000;QuotaTest;", downloaded.path])
        let version = try UserInstallation.bundleInfo(payload)["CFBundleShortVersionString"] as! String
        let signature = try UserInstallation.run("/usr/bin/codesign", ["-d", "--verbose=4", downloaded.path])
        let digest = String(signature.split(separator: "\n").first { $0.hasPrefix("CDHash=") }!.dropFirst("CDHash=".count))
        let pid: Int32 = 2300
        let transaction = UUID()
        let probe = QuotaFirstOpen.argument(for: transaction)
        precondition(FirstOpenProcess.ownsInvocation([], token: transaction, installedExecutable: true))
        precondition(!FirstOpenProcess.ownsInvocation([], token: transaction, installedExecutable: false))
        precondition(FirstOpenProcess.ownsInvocation(["-psn_0_42", probe], token: transaction, installedExecutable: false))
        precondition(!FirstOpenProcess.ownsInvocation([probe, probe], token: transaction, installedExecutable: false))
        precondition(!FirstOpenProcess.ownsInvocation([QuotaFirstOpen.argument(for: UUID())], token: transaction, installedExecutable: true))
        precondition(!FirstOpenProcess.ownsInvocation([QuotaLaunchStatus.prefix + transaction.uuidString], token: transaction, installedExecutable: true))
        var approved = false
        var started = false
        var firstOpenExitChecks = 0
        var otherInstanceRunning = false
        let service = InstallationService(inspect: { .init(registered: started, pid: started ? pid : nil) }, stop: { started = false }, start: { plist, _ in
            guard approved, firstOpenExitChecks == 0 else {
                throw InstallFailure("服务在首次打开进程退出前启动", "The service started before the first-open process exited")
            }
            let agent = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as! [String: Any]
            let token = QuotaLaunchStatus.token(in: agent["ProgramArguments"] as! [String])!
            try QuotaLaunchStatus(token: token, version: version, pid: pid, reading: .checking, placement: .needsPermission).write(in: backend.support)
            started = true
        }, hasUnmanagedInstance: { _ in
            if otherInstanceRunning { return true }
            guard firstOpenExitChecks > 0 else { return false }
            precondition(!started)
            firstOpenExitChecks -= 1
            return true
        }, processMatches: { $0 == pid && $1.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() == backend.app })
        do {
            _ = try backend.install(payload: downloaded, selection: .custom(cli.path), serviceOverride: service,
                                    startupTimeout: 0.3, firstOpen: { app, _, _ in
                guard app == backend.app, fm.fileExists(atPath: app.path), !fm.fileExists(atPath: backend.agent.path) else {
                    throw InstallFailure("首次打开之前的目录状态错误", "The first-open directory state was invalid")
                }
                throw InstallFailure("已取消首次打开", "First open was cancelled")
            })
            throw InstallFailure("应当取消安装", "The installation should have been cancelled")
        } catch {
            let message = QuotaLanguage.english.message(for: error)
            guard message.contains("First open was cancelled"), message.contains("rolled back") else {
                throw InstallFailure(message, message)
            }
        }
        guard !started, !fm.fileExists(atPath: backend.app.path), !fm.fileExists(atPath: backend.agent.path),
              !backend.hasInterruptedInstallation else {
            throw InstallFailure("未完成首装回滚", "First-install rollback was incomplete")
        }
        expectFailure("首次打开") {
            _ = try backend.install(payload: downloaded, selection: .custom(cli.path), serviceOverride: service, startupTimeout: 0.3)
        }
        precondition(!started && !backend.hasInterruptedInstallation && !fm.fileExists(atPath: backend.app.path))
        let interrupted = Process()
        interrupted.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        interrupted.arguments = ["--interrupt-install", backend.home.path, downloaded.path, "first-open", cli.path]
        try interrupted.run()
        interrupted.waitUntilExit()
        precondition(interrupted.terminationReason == .uncaughtSignal && interrupted.terminationStatus == SIGKILL)
        precondition(backend.hasInterruptedInstallation && fm.fileExists(atPath: backend.app.path) && !fm.fileExists(atPath: backend.agent.path))
        let recovered = try backend.recoverInterrupted(payload: downloaded, serviceOverride: service, startupTimeout: 0.3)
        precondition(recovered == .rolledBack && !backend.hasInterruptedInstallation && !fm.fileExists(atPath: backend.app.path))
        expectFailure("未收到有效的首次打开回执") {
            _ = try backend.install(payload: downloaded, selection: .custom(cli.path), serviceOverride: service,
                                    startupTimeout: 0.3, firstOpen: { _, _, _ in })
        }
        precondition(!started && !backend.hasInterruptedInstallation && !fm.fileExists(atPath: backend.app.path))
        expectFailure("额度圆环进程还在运行") {
            _ = try backend.install(payload: downloaded, selection: .custom(cli.path), serviceOverride: service,
                                    startupTimeout: 0.3, firstOpen: { app, token, confirmed in
                let probe = QuotaFirstOpen.argument(for: token)
                precondition(QuotaFirstOpen.acknowledgeIfRequested(in: backend.support, at: app, installedApp: backend.app,
                                                                  version: version, arguments: [probe], processHash: { digest }))
                let received = try confirmed()
                precondition(received)
                otherInstanceRunning = true
            })
        }
        precondition(otherInstanceRunning && !started && !fm.fileExists(atPath: backend.agent.path) &&
                     backend.hasInterruptedInstallation, "An unrelated running app must prevent service registration and preserve recovery")
        otherInstanceRunning = false
        let recoveredAfterExit = try backend.recoverInterrupted(payload: downloaded, serviceOverride: service, startupTimeout: 0.3)
        precondition(recoveredAfterExit == .rolledBack && !backend.hasInterruptedInstallation && !fm.fileExists(atPath: backend.app.path))

        let leftover = try PropertyListSerialization.data(fromPropertyList: ["Label": UserInstallation.label],
                                                           format: .xml, options: 0)
        try leftover.write(to: backend.agent)
        expectFailure("取消首次打开") {
            _ = try backend.install(payload: downloaded, selection: .custom(cli.path), serviceOverride: service,
                                    firstOpen: { _, _, _ in throw InstallFailure("取消首次打开", "Cancelled first open") })
        }
        precondition((try? Data(contentsOf: backend.agent)) == leftover && !backend.hasInterruptedInstallation)
        // Exercise the real startup-confirmation window on the successful path.
        // A loaded runner can miss a second PID sample within a 300 ms fixture deadline.
        let result = try backend.install(payload: downloaded, selection: .custom(cli.path), serviceOverride: service,
                                         firstOpen: { app, token, confirmed in
            func acknowledge(_ launched: URL, _ arguments: [String], version launchedVersion: String? = nil,
                             hash launchedHash: String? = nil) -> Bool {
                QuotaFirstOpen.acknowledgeIfRequested(in: backend.support, at: launched, installedApp: backend.app,
                                                     version: launchedVersion ?? version, arguments: arguments,
                                                     processHash: { launchedHash ?? digest })
            }
            let premature = try confirmed()
            precondition(!premature && !started && (try? Data(contentsOf: backend.agent)) == leftover)
            let probe = [QuotaFirstOpen.argument(for: token)]
            precondition(acknowledge(app, probe, version: "wrong-version"))
            let wrongVersion = try confirmed()
            precondition(!wrongVersion)
            let staleProbe = QuotaFirstOpen.argument(for: UUID())
            precondition(acknowledge(app, [staleProbe]))
            if try confirmed() { throw InstallFailure("过期打开请求生成了回执", "A stale probe generated a first-open receipt") }
            precondition(acknowledge(downloaded, probe))
            if try confirmed() {
                throw InstallFailure("安装目标以外的副本生成了首次打开回执", "An unrelated copy generated the first-open receipt.")
            }
            precondition(acknowledge(app, probe, hash: String(repeating: "0", count: digest.count)))
            let differentSignature = try confirmed()
            precondition(!differentSignature, "A matching path and version do not establish the running signature")
            let relocated = backend.home.appendingPathComponent("AppTranslocation/fixture/d/\(app.lastPathComponent)")
            precondition(acknowledge(relocated, []))
            let relocatedWithoutToken = try confirmed()
            precondition(!relocatedWithoutToken)
            precondition(acknowledge(relocated, probe))
            let relocatedWithToken = try confirmed()
            precondition(relocatedWithToken)
            try fm.removeItem(at: QuotaFirstOpen.receipt(in: backend.support, token: token))
            precondition(acknowledge(app, []))
            approved = try confirmed()
            precondition(approved)
            firstOpenExitChecks = 2
        })
        precondition(started && result.status?.version == version && !backend.hasInterruptedInstallation)
        let receipts = try fm.contentsOfDirectory(atPath: backend.support.path)
        precondition(!receipts.contains(where: { $0.hasPrefix("first-open-") }))
        print("First-open recovery checked the receipt and waited for the approval process to exit before service registration.")
    }

    static func testLifecycle(root: URL, payload: URL, cli: URL, rollbackLaunchOnly: Bool = false) throws {
        let fm = FileManager.default
        let backend = UserInstallation(home: root.appendingPathComponent("lifecycle"), manageService: false)
        let expected = try UserInstallation.bundleInfo(payload)["CFBundleShortVersionString"] as! String
        var pid: Int32?
        var registered = false
        var nextPID: Int32 = 2300
        var badLaunches = 0
        var registrationOnly = false
        var matchesProcess = true
        let service = InstallationService(inspect: { .init(registered: registered, pid: pid) },
            stop: { pid = nil; registered = false },
            start: { plist, _ in
                registered = true
                if registrationOnly {
                    registrationOnly = false
                    return
                }
                nextPID += 1
                let agent = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as! [String: Any]
                let launch = QuotaLaunchStatus.token(in: agent["ProgramArguments"] as! [String])!
                pid = nextPID
                let version = badLaunches > 0 ? "wrong-version" : expected
                if badLaunches > 0 { badLaunches -= 1 }
                try QuotaLaunchStatus(token: launch, version: version, pid: nextPID,
                                      reading: .unavailable, placement: .needsPermission).write(in: backend.support)
            }, hasUnmanagedInstance: { _ in false }, processMatches: { current, url in
                matchesProcess && current == pid && url == backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay")
            })
        registrationOnly = true
        do {
            _ = try backend.install(payload: payload, selection: .custom(cli.path),
                                    serviceOverride: service, startupTimeout: 0.3)
            preconditionFailure("Expected a fresh install without a startup receipt to roll back")
        } catch {
            let message = QuotaLanguage.english.message(for: error)
            precondition(message.contains("The indicator did not confirm startup") &&
                         !message.contains("first-open approval"), "Unmarked fixtures must show the general startup error")
            precondition(!fm.fileExists(atPath: backend.app.path) && !registered)
        }
        let first = try backend.install(payload: payload, selection: .custom(cli.path),
                                        serviceOverride: service, startupTimeout: 0.3)
        precondition(first.status?.placement == .needsPermission && first.status?.reading == .unavailable)
        let restoredAgent = try Data(contentsOf: backend.agent)
        do {
            _ = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3, fault: { step in
                if step == .verify {
                    badLaunches = 1
                    throw InstallFailure("隔离启动核验故障", "Injected startup verification fault")
                }
            })
            preconditionFailure("Expected rollback to report the missing confirmation")
        } catch {
            let message = QuotaLanguage.english.message(for: error)
            precondition(message.contains("Injected startup verification fault") &&
                         message.contains("Could not restore the previous service"), message)
        }
        let unconfirmedPID = pid
        let unrestoredReceipt = QuotaLaunchStatus.read(in: backend.support)
        precondition(backend.hasInterruptedInstallation && unconfirmedPID != nil)
        precondition(unrestoredReceipt?.pid == unconfirmedPID && unrestoredReceipt?.version == "wrong-version")
        matchesProcess = false
        expectFailure("发现无法确认归属的运行实例") {
            _ = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        }
        precondition(pid == unconfirmedPID && backend.hasInterruptedInstallation)
        matchesProcess = true
        let reopened = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        let confirmation = QuotaLaunchStatus.read(in: backend.support)
        let agentAfterRetry = try Data(contentsOf: backend.agent)
        precondition(reopened == .rolledBack && !backend.hasInterruptedInstallation && agentAfterRetry == restoredAgent)
        precondition(pid == unconfirmedPID.map { $0 + 1 } && confirmation?.pid == pid &&
                     confirmation?.token == first.status?.token && confirmation?.version == expected)
        print("Reopening confirmed the restored service with a single restart and preserved an unverified process.")
        if rollbackLaunchOnly { return }
        let unmanagedBackup = URL(fileURLWithPath: backend.app.path + ".backup-" + UUID().uuidString)
        try UserInstallation.run("/usr/bin/ditto", [payload.path, unmanagedBackup.path])
        for _ in 0..<10 {
            let result = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3)
            precondition(result.maintenanceWarning == nil && result.backup != nil)
        }
        let managed = try backupTokens(in: backend.support.appendingPathComponent("managed-backups.json"))
        precondition(managed.count == 1)
        for token in managed {
            try UserInstallation.verify(URL(fileURLWithPath: backend.app.path + ".backup-" + token.uuidString), against: backend.app)
        }
        let backupNames = try fm.contentsOfDirectory(atPath: backend.app.deletingLastPathComponent().path)
        precondition(backupNames.filter { $0.hasPrefix("Codex Quota Overlay.app.backup-") }.count == 2)
        precondition(fm.fileExists(atPath: unmanagedBackup.path))
        try testBackupRetention(backend, payload: payload, service: service, tracked: managed)
        precondition(fm.fileExists(atPath: unmanagedBackup.path))
        let originalAgent = try Data(contentsOf: backend.agent)
        registrationOnly = true
        expectFailure("未返回匹配版本的启动确认") {
            _ = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        }
        precondition(pid != nil && (try! Data(contentsOf: backend.agent)) == originalAgent)
        badLaunches = 1
        expectFailure("未返回匹配版本的启动确认") {
            _ = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        }
        precondition(pid != nil && (try! Data(contentsOf: backend.agent)) == originalAgent)
        for injected in [InstallationStage.stop, .backup, .replace, .agent, .permissions, .bootstrap, .verify] {
            expectFailure("隔离故障") {
                _ = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3, fault: { step in
                    if step == injected { throw InstallFailure("隔离故障", "Injected fault") }
                })
            }
            precondition(pid != nil && (try! Data(contentsOf: backend.agent)) == originalAgent)
            try UserInstallation.verify(backend.app, against: payload)
        }
        do {
            _ = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3, fault: { step in
                if step == .agent || step == .restoreApp { throw InstallFailure("隔离恢复故障", "Injected recovery fault") }
            })
            preconditionFailure("Expected rollback to report both failed stages")
        } catch {
            let english = QuotaLanguage.english.message(for: error)
            let chinese = QuotaLanguage.chinese.message(for: error)
            precondition(english.contains("Could not write the launch configuration"))
            precondition(english.contains("Could not restore the previous app"))
            precondition(english.contains("Previous app backup at"))
            precondition(chinese.contains("回滚未完整完成"))
            for message in [english, chinese] {
                precondition(message.contains(QuotaInstallLock.pendingFile(in: backend.support).path))
            }
        }
        let directories = try fm.contentsOfDirectory(atPath: backend.app.deletingLastPathComponent().path)
        precondition(directories.contains { $0.hasPrefix("Codex Quota Overlay.app.backup-") })
        let agents = try fm.contentsOfDirectory(atPath: backend.agent.deletingLastPathComponent().path)
        precondition(agents.contains { $0.hasPrefix(".quota-recovery-") })
        let recovered = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        precondition(recovered == .rolledBack && pid != nil && (try! Data(contentsOf: backend.agent)) == originalAgent)
    }

    static func testBackupRetention(_ backend: UserInstallation, payload: URL, service: InstallationService, tracked: [UUID]) throws {
        let fm = FileManager.default
        let index = backend.support.appendingPathComponent("managed-backups.json")
        let recorded = try Data(contentsOf: index)
        let prior = tracked.map { URL(fileURLWithPath: backend.app.path + ".backup-" + $0.uuidString) }
        let journal = QuotaInstallLock.pendingFile(in: backend.support)
        defer {
            if fm.fileExists(atPath: journal.path) { _ = chflags(journal.path, 0) }
        }
        expectFailure("确认安装完成失败") {
            _ = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3, fault: { step in
                // Deny removal of the journal itself while the sibling index
                // and backup directories can still be written.
                if step == .commit { precondition(chflags(journal.path, UInt32(UF_IMMUTABLE)) == 0) }
            })
        }
        let untouched = prior.allSatisfy { fm.fileExists(atPath: $0.path) }
        let indexUnchanged = try Data(contentsOf: index) == recorded
        precondition(chflags(journal.path, 0) == 0)
        let recovered = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        precondition(recovered == .rolledBack && untouched && indexUnchanged,
                     "A failed commit must not prune or register historical backups")

        let invalid = prior[0].appendingPathComponent("Contents/Resources/quota_reader.py")
        let damaged = Data("isolated signed resource mismatch".utf8)
        try damaged.write(to: invalid)
        let result = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        precondition(result.maintenanceWarning != nil, "A modified backup must be reported and kept")
        let untouchedInvalid = try Data(contentsOf: invalid)
        precondition(untouchedInvalid == damaged)
        try UserInstallation.verify(result.backup!, against: backend.app)
        let retained = try backupTokens(in: index)
        precondition(retained.count == 2 && retained.contains(tracked[0]),
                     "A damaged backup must be preserved in addition to the single verified rollback")
    }

    private static func testBackupProvenance(root: URL, payload: URL) throws {
        let backend = UserInstallation(home: root, manageService: false)
        let fm = FileManager.default
        let cli = root.appendingPathComponent("fixture-cli/codex")
        try executable(at: cli, script: """
            case "$*" in
            --version) echo 'codex-cli 1.2.3' ;;
            'login status') echo 'Logged in using ChatGPT' ;;
            *) exit 1 ;;
            esac
            """)
        let service = persistentService(backend)
        func upgrade(_ selection: CodexCLISelection = .automatic) throws -> InstallationResult {
            try backend.install(payload: payload, selection: selection, serviceOverride: service, startupTimeout: 0.3)
        }
        func require(_ value: Bool, _ message: String) {
            guard value else { fputs(message + "\n", stderr); exit(1) }
        }

        _ = try upgrade(.custom(cli.path))
        let oldest = try upgrade().backup!
        let original = oldest.deletingLastPathComponent().appendingPathComponent("manual-original.app")
        try fm.moveItem(at: oldest, to: original)
        try UserInstallation.run("/usr/bin/ditto", [payload.path, oldest.path])
        try UserInstallation.verify(oldest, against: payload)
        let result = try upgrade()
        require(fm.fileExists(atPath: oldest.path), "The installer deleted a manual copy that replaced a registered backup.")
        require(fm.fileExists(atPath: original.path), "The installer deleted the moved original backup.")
        require(result.backup.map { fm.fileExists(atPath: $0.path) } == true,
                "The installer did not retain the latest verified rollback.")
        require(result.maintenanceWarning != nil, "A replacement backup must be reported as unverified.")

        let index = backend.support.appendingPathComponent("managed-backups.json")
        let legacyTokens = try backupTokens(in: index)
        try JSONEncoder().encode(legacyTokens).write(to: index)
        let migrated = try upgrade()
        let registered = try backupTokens(in: index)
        require(migrated.maintenanceWarning != nil && registered.count == 1 && !legacyTokens.contains(registered[0]),
                "Migration must register only the newly created backup.")
        _ = try upgrade()
        _ = try upgrade()
        require(legacyTokens.allSatisfy { fm.fileExists(atPath: backend.app.path + ".backup-" + $0.uuidString) },
                "Migration pruned a backup with only a legacy name record.")
        print("Backup cleanup preserved a same-signer manual replacement, legacy backups, and the latest verified rollback.")
    }

    private static func backupTokens(in index: URL) throws -> [UUID] {
        try JSONDecoder().decode([UserInstallation.ManagedBackup].self, from: Data(contentsOf: index)).map(\.token)
    }

    private static func persistentService(_ backend: UserInstallation, terminateOnStart: Bool = false) -> InstallationService {
        let file = backend.support.appendingPathComponent("fixture-service")
        let isRunning = { FileManager.default.fileExists(atPath: file.path) }
        let pid: Int32 = 2_705
        return InstallationService(inspect: { .init(registered: isRunning(), pid: isRunning() ? pid : nil) },
            stop: { try FileManager.default.removeItem(at: file) }, start: { plist, _ in
                if terminateOnStart { Darwin.kill(getpid(), SIGKILL) }
                let values = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as! [String: Any]
                let token = QuotaLaunchStatus.token(in: values["ProgramArguments"] as! [String])!
                let version = try UserInstallation.bundleInfo(backend.app)["CFBundleShortVersionString"] as! String
                try QuotaLaunchStatus(token: token, version: version, pid: pid,
                    reading: .available, placement: .aligned).write(in: backend.support)
                try Data([1]).write(to: file)
            }, hasUnmanagedInstance: { _ in false }, processMatches: { candidate, url in
                isRunning() && candidate == pid && url == backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay")
            })
    }

    static func testInterruptedBackupFinalization(root: URL, payload: URL, cli: URL) throws {
        let backend = UserInstallation(home: root.appendingPathComponent("backup-finalization"), manageService: false)
        let fm = FileManager.default
        let service = persistentService(backend)
        let index = backend.support.appendingPathComponent("managed-backups.json")
        func trackedBackups() throws -> [UUID] { try backupTokens(in: index) }
        _ = try backend.install(payload: payload, selection: .custom(cli.path), serviceOverride: service, startupTimeout: 0.3)
        for _ in 0..<2 { _ = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3) }
        let prior = try trackedBackups()
        let originalToken = QuotaLaunchStatus.read(in: backend.support)?.token
        let manual = URL(fileURLWithPath: backend.app.path + ".backup-\(UUID())")
        try UserInstallation.run("/usr/bin/ditto", [backend.app.path, manual.path])

        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--interrupt-install", backend.home.path, payload.path, "after-commit", cli.path]
        try child.run()
        child.waitUntilExit()
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw InstallFailure(message, message) }
        }
        try require(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL,
                    "The installer did not reach post-commit backup maintenance.")
        let committedToken = QuotaLaunchStatus.read(in: backend.support)?.token
        let launchBytes = try Data(contentsOf: backend.agent)
        try require(committedToken != nil && committedToken != originalToken, "The new app had not started before interruption.")
        let recovered = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        try require(recovered == .committed(maintenanceWarning: nil), "The committed installation lost its backup maintenance result.")
        try require(recovered.message(in: .english).contains("Backup maintenance is complete."),
                    "The installer must distinguish keeping the committed upgrade from rolling back.")
        let after = try trackedBackups()
        try require(after == [committedToken!] && Set(after).isDisjoint(with: prior), "Recovery did not register the latest backup and retire the previous rollback.")
        let actual = try fm.contentsOfDirectory(atPath: backend.app.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(backend.app.lastPathComponent + ".backup-") }
        let expected = after.map { backend.app.lastPathComponent + ".backup-\($0)" } + [manual.lastPathComponent]
        try require(Set(actual) == Set(expected), "Recovery deleted a manual backup or left a managed backup behind.")
        let unchanged = try Data(contentsOf: backend.agent) == launchBytes
        try require(QuotaLaunchStatus.read(in: backend.support)?.token == committedToken && unchanged,
                    "Backup recovery changed the committed app or launch configuration.")
        try require(!backend.hasInterruptedInstallation, "The completed recovery record was not cleared.")
        print("Forced termination after commit resumed backup maintenance and kept the committed app running")

        let deferred = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3, fault: { stage in
            if stage == .maintainBackups { throw InstallFailure("延后测试的备份整理。", "Deferred fixture backup maintenance.") }
        })
        let interruptedAgent = try Data(contentsOf: backend.agent)
        let savedIndex = index.appendingPathExtension("fixture")
        try fm.moveItem(at: index, to: savedIndex)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        let warned = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        guard case .committed(maintenanceWarning: .some) = warned else {
            throw InstallFailure("恢复遗漏了备份整理警告。", "Recovery did not carry the backup maintenance warning.")
        }
        try require(warned.message(in: .english).contains("Backup tracking or cleanup could not finish") &&
                    warned.message(in: .chinese).contains("备份登记或清理未完成"), "The recovery message must retain the warning in both languages.")
        let configurationPreserved = try Data(contentsOf: backend.agent) == interruptedAgent
        try require(configurationPreserved && QuotaLaunchStatus.read(in: backend.support) == deferred.status &&
                    deferred.backup.map { fm.fileExists(atPath: $0.path) } == true &&
                    after.allSatisfy { fm.fileExists(atPath: backend.app.path + ".backup-\($0)") },
                    "A backup warning must preserve the committed service and existing signed backups.")
        print("Committed recovery kept the new app and reported the blocked backup registry")
    }

    static func testInterruptedUpgrade(root: URL, payload: URL, cli: URL) throws {
        let backend = UserInstallation(home: root.appendingPathComponent("hard-interrupt"), manageService: false)
        let fm = FileManager.default
        let service = persistentService(backend)
        let original = try backend.install(payload: payload, selection: .custom(cli.path), serviceOverride: service, startupTimeout: 0.3)
        let oldAgent = try Data(contentsOf: backend.agent)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: backend.agent.path)
        let oldInode = try fm.attributesOfItem(atPath: backend.app.path)[.systemFileNumber] as? NSNumber

        for point in ["before-agent", "after-bootstrap"] {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--interrupt-install", backend.home.path, payload.path, point]
            try child.run()
            child.waitUntilExit()
            precondition(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
            let replacement = try fm.attributesOfItem(atPath: backend.app.path)[.systemFileNumber] as? NSNumber
            precondition(replacement != oldInode && backend.hasInterruptedInstallation)
            expectFailure("上次安装尚未恢复") { try QuotaLoginStartup.set(false, home: backend.home, app: backend.app) }
            if point == "after-bootstrap" {
                let newAgent = try Data(contentsOf: backend.agent)
                precondition(newAgent != oldAgent)
                try Data("unrelated".utf8).write(to: backend.agent)
                expectFailure("不一致的启动配置") { try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3) }
                precondition(backend.hasInterruptedInstallation && (try! service.inspect()).registered)
                try newAgent.write(to: backend.agent)
                let duringRecovery = Process()
                duringRecovery.executableURL = child.executableURL
                duringRecovery.arguments = ["--interrupt-recovery", backend.home.path, payload.path]
                try duringRecovery.run()
                duringRecovery.waitUntilExit()
                precondition(duringRecovery.terminationReason == .uncaughtSignal && duringRecovery.terminationStatus == SIGKILL)
                precondition(backend.hasInterruptedInstallation && !(try! service.inspect()).registered)
                precondition((try! Data(contentsOf: backend.agent)) == oldAgent)
            }
            let recovered = try backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3)
            let restoredInfo = try fm.attributesOfItem(atPath: backend.app.path)
            let restoredMode = try fm.attributesOfItem(atPath: backend.agent.path)[.posixPermissions] as? Int
            precondition(recovered == .rolledBack && !backend.hasInterruptedInstallation && restoredInfo[.systemFileNumber] as? NSNumber == oldInode)
            precondition((try! Data(contentsOf: backend.agent)) == oldAgent && restoredMode == 0o640)
            precondition((try! service.inspect()).registered)
            precondition(QuotaLaunchStatus.read(in: backend.support)?.token == original.status?.token)
            precondition(try! backend.recoverInterrupted(payload: payload, serviceOverride: service, startupTimeout: 0.3) == .none)
        }
        let final = try backend.install(payload: payload, serviceOverride: service, startupTimeout: 0.3)
        precondition(final.status?.token != original.status?.token && !backend.hasInterruptedInstallation)

        let empty = UserInstallation(home: root.appendingPathComponent("first-install-interrupt"), manageService: false)
        let first = Process()
        first.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        first.arguments = ["--interrupt-install", empty.home.path, payload.path, "before-agent", cli.path]
        try first.run()
        first.waitUntilExit()
        precondition(first.terminationReason == .uncaughtSignal && first.terminationStatus == SIGKILL)
        let emptyService = persistentService(empty)
        let undone = try empty.recoverInterrupted(payload: payload, serviceOverride: emptyService, startupTimeout: 0.3)
        precondition(undone == .rolledBack && !empty.hasInterruptedInstallation && !fm.fileExists(atPath: empty.app.path))
        precondition(!fm.fileExists(atPath: empty.agent.path) && !(try! emptyService.inspect()).registered)
        print("Forced termination before LaunchAgent write, after bootstrap and during recovery restored the prior installation")
    }
}
