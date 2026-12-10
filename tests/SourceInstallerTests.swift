import Foundation

@main
struct SourceInstallerTests {
    static func main() {
        do { try run() }
        catch {
            fputs(QuotaLanguage.english.message(for: error) + "\n", stderr)
            exit(1)
        }
    }

    private static func run() throws {
        guard case .desktop = try CodexCLISelection.sourceInstall(arguments: ["--desktop-cli"], configuredPath: "/ignored"),
              case .standalone = try CodexCLISelection.sourceInstall(arguments: ["--standalone-cli"], configuredPath: "/ignored"),
              case .custom("/chosen") = try CodexCLISelection.sourceInstall(arguments: [], configuredPath: "/chosen") else {
            throw InstallFailure("来源参数未生效", "Explicit source flags must take precedence")
        }
        try expectFailure("Usage:") {
            _ = try CodexCLISelection.sourceInstall(arguments: ["--standalone-cli", "--desktop-cli"], configuredPath: nil)
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("quota-source-test-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let payload = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "build/Codex Quota Overlay.app")
        let cli = root.appendingPathComponent("fixture codex")
        let python = root.appendingPathComponent("fixture python")
        let account = root.appendingPathComponent("account directory").path
        try executable(cli, """
            case "$*" in
              --version) echo 'codex-cli 1.0.0' ;;
              'login status') echo 'Logged in using ChatGPT' ;;
              *) exit 1 ;;
            esac
            """)
        try executable(python, """
            [ "$CODEX_HOME" = "\(account)" ] || exit 1
            exec /usr/bin/python3 "$@"
            """)
        let home = root.appendingPathComponent("home")
        let first = UserInstallation(home: home, manageService: false, source: .init(
            python: python.path, preferSavedPython: false, cliOnPath: nil, accountDirectory: account))
        let upgrade = UserInstallation(home: home, manageService: false, source: .init(
            python: "/usr/bin/python3", preferSavedPython: true, cliOnPath: nil, accountDirectory: nil))
        let executablePath = first.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path
        let version = try UserInstallation.bundleInfo(payload)["CFBundleShortVersionString"] as? String ?? ""
        var registered = false
        var pid: Int32?
        var lastPID: Int32 = 2800
        var starts = 0
        var stops = 0
        var rejectStart = false
        var foreignProcess = false
        let service = InstallationService(inspect: { .init(registered: registered, pid: pid) }, stop: {
            stops += 1
            registered = false
            pid = nil
        }, start: { plist, startNow in
            starts += 1
            if rejectStart {
                rejectStart = false
                throw InstallFailure("隔离启动故障", "Injected bootstrap failure")
            }
            registered = true
            guard startNow else { return }
            lastPID += 1
            pid = lastPID
            let config = try agent(plist)
            let arguments = config["ProgramArguments"] as? [String] ?? []
            guard let token = QuotaLaunchStatus.token(in: arguments) else {
                throw InstallFailure("缺少启动标识", "Missing launch token")
            }
            try QuotaLaunchStatus(token: token, version: version, pid: lastPID,
                                  reading: .checking, placement: .needsPermission).write(in: first.support)
        }, hasUnmanagedInstance: { _ in false }, processMatches: { candidate, url in
            !foreignProcess && candidate == pid && url.path == executablePath
        })

        try expectFailure("expected runtime") { try UserInstallation.verify(payload) }
        let initial = try first.install(payload: payload, selection: .custom(cli.path), serviceOverride: service, startupTimeout: 0.4)
        try require(initial.status?.pid == pid, "The source installation must verify its own startup report")
        let fresh = try agent(first.agent)
        let invitation = (fresh["ProgramArguments"] as? [String] ?? []).first { $0.hasPrefix("--first-run-setup=") }
        try require(invitation.flatMap { UUID(uuidString: String($0.dropFirst("--first-run-setup=".count))) } != nil,
                    "A first source installation must offer the display choices")
        try QuotaLoginStartup.set(false, home: home, app: first.app)
        let originalAgent = try Data(contentsOf: first.agent)
        let originalInode = try fm.attributesOfItem(atPath: first.app.path)[.systemFileNumber] as? NSNumber

        rejectStart = true
        try expectFailure("Injected bootstrap failure") {
            _ = try upgrade.install(payload: payload, serviceOverride: service, startupTimeout: 0.4)
        }
        let recoveredInode = try fm.attributesOfItem(atPath: first.app.path)[.systemFileNumber] as? NSNumber
        let recoveredAgent = try Data(contentsOf: first.agent)
        try require(originalInode != nil && recoveredInode == originalInode && recoveredAgent == originalAgent &&
                    registered && pid != nil && !upgrade.hasInterruptedInstallation,
                    "Failed source installation must restore the original application, configuration and running state")

        let previousStops = stops
        foreignProcess = true
        try expectFailure("running process could not be verified") {
            _ = try upgrade.install(payload: payload, serviceOverride: service, startupTimeout: 0.4)
        }
        try require(stops == previousStops, "Installation must not stop an unverified process")
        foreignProcess = false

        let completed = try upgrade.install(payload: payload, serviceOverride: service, startupTimeout: 0.4)
        let updated = try agent(first.agent)
        let updatedEnvironment = updated["EnvironmentVariables"] as? [String: String]
        let arguments = updated["ProgramArguments"] as? [String] ?? []
        try require(updatedEnvironment?["CODEX_QUOTA_CODEX"] == cli.path &&
                    updatedEnvironment?["CODEX_HOME"] == account && updatedEnvironment?["CODEX_QUOTA_PYTHON"] == python.path,
                    "Upgrading must preserve the source CLI, account and Python")
        try require(!QuotaLoginStartup.enabled(in: updated) && !arguments.contains { $0.hasPrefix("--first-run-setup=") },
                    "Upgrading must preserve login startup and not reopen the first-run choices")
        try require(starts == 4 && completed.status?.pid == pid && completed.maintenanceWarning == nil && completed.backup != nil,
                    "The verified source upgrade must complete with a usable rollback backup")
        try testSourceRepair(first, replacing: cli, python: python, account: account, root: root)
        print("Source installer startup, rollback, settings preservation, process ownership and quota source repair checks passed")
    }

    private static func testSourceRepair(_ installation: UserInstallation, replacing oldCLI: URL, python: URL,
                                         account: String, root: URL) throws {
        let before = try Data(contentsOf: installation.agent)
        let original = try agent(installation.agent)
        try FileManager.default.removeItem(at: oldCLI)
        let fixture = root.appendingPathComponent("quota server.py")
        try Data("""
            import json, os, sys
            assert os.environ.get("CODEX_HOME") == sys.argv[1]
            for line in sys.stdin:
                request = json.loads(line)
                if request["method"] == "initialize":
                    result = {}
                elif request["method"] == "account/rateLimits/read":
                    primary = {"usedPercent": 100} if sys.argv[2] == "available" else {}
                    result = {"rateLimits": {"primary": primary}}
                else:
                    continue
                print(json.dumps({"id": request["id"], "result": result}), flush=True)
            """.utf8).write(to: fixture)

        func replacement(_ name: String) throws -> URL {
            let cli = root.appendingPathComponent(name)
            try executable(cli, """
                case "$*" in
                  --version) echo 'codex-cli 1.0.0' ;;
                  'login status') echo 'Logged in using ChatGPT' ;;
                  app-server) exec /usr/bin/python3 -I -S -B "\(fixture.path)" "\(account)" "\(name)" ;;
                  *) exit 1 ;;
                esac
                """)
            return cli
        }

        let unavailable = try replacement("unavailable")
        try expectFailure("could not read quota") {
            _ = try CodexCLIConfiguration.repair(executable: unavailable.path, app: installation.app, home: installation.home)
        }
        try require(try Data(contentsOf: installation.agent) == before,
                    "Without a usable quota, repair must preserve the original configuration")

        let available = try replacement("available")
        try expectFailure("installed quota indicator") {
            _ = try CodexCLIConfiguration.repair(executable: available.path, app: installation.app.appendingPathExtension("backup"),
                                                  home: installation.home)
        }
        let repaired = try CodexCLIConfiguration.repair(executable: available.path, app: installation.app, home: installation.home)
        let installed = try agent(installation.agent)
        try require(repaired["CODEX_QUOTA_CODEX"] == available.path && repaired["CODEX_QUOTA_PYTHON"] == python.path &&
                    repaired["CODEX_HOME"] == account && repaired["CODEX_QUOTA_SOURCE"] == "custom",
                    "The confirmed source must preserve the configured Python and account directory")
        try require(installed["EnvironmentVariables"] as? [String: String] == repaired &&
                    installed["ProgramArguments"] as? [String] == original["ProgramArguments"] as? [String] &&
                    !QuotaLoginStartup.enabled(in: installed),
                    "Repair must not change the startup invitation, launch token or login preference")
    }

    private static func executable(_ url: URL, _ script: String) throws {
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func agent(_ url: URL) throws -> [String: Any] {
        guard let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any] else {
            throw InstallFailure("无效启动配置", "Invalid test launch configuration")
        }
        return plist
    }

    private static func expectFailure(_ message: String, _ operation: () throws -> Void) throws {
        do { try operation() }
        catch {
            let text = QuotaLanguage.english.message(for: error)
            try require(text.contains(message), "Expected failure '\(message)', got '\(text)'")
            return
        }
        throw InstallFailure("隔离测试未触发故障", "Expected failure '\(message)'")
    }

    private static func require(_ passes: Bool, _ message: String) throws {
        if !passes { throw InstallFailure(message, message) }
    }
}
