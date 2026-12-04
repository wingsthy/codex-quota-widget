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
        catch { precondition(error.localizedDescription.contains(message), error.localizedDescription) }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quota-install-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = UserInstallation(home: root, manageService: false)
        let payload = URL(fileURLWithPath: CommandLine.arguments[1])
        try UserInstallation.verify(payload)
        expectFailure("找不到 Codex CLI") { try CodexPreflight.check(environment: [:]) }
        expectFailure("路径不可用") {
            _ = try backend.install(payload: payload, selectedCLI: root.appendingPathComponent("missing/codex").path)
        }
        precondition(!FileManager.default.fileExists(atPath: backend.app.path))
        precondition(!FileManager.default.fileExists(atPath: backend.support.path))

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
        let desktop = root.appendingPathComponent("Renamed ChatGPT.app")
        let embedded = desktop.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        try executable(at: embedded, script: loggedIn)
        let info = desktop.appendingPathComponent("Contents/Info.plist")
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.openai.codex"], format: .xml, options: 0).write(to: info)
        precondition(UserInstallation.desktopCLI(in: desktop, verify: { _ in true }) == embedded)
        precondition(UserInstallation.desktopCLI(in: desktop, verify: { _ in false }) == nil,
                     "Auto-detection must reject an untrusted desktop executable")
        try FileManager.default.removeItem(at: embedded)
        let outside = root.appendingPathComponent("outside/codex")
        try executable(at: outside, script: loggedIn)
        try FileManager.default.createSymbolicLink(at: embedded, withDestinationURL: outside)
        precondition(UserInstallation.desktopCLI(in: desktop, verify: { _ in true }) == nil,
                     "Auto-detection must stay inside the desktop bundle")
        let legacy = desktop.appendingPathComponent("Contents/Resources/codex")
        try executable(at: legacy, script: loggedIn)
        precondition(UserInstallation.desktopCLI(in: desktop, verify: { _ in true }) == legacy)

        try executable(at: defaultCLI, script: loggedIn)
        try backend.checkCLI()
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
        let firstBackup = try backend.install(payload: payload, selectedCLI: customCLI.path)
        precondition(firstBackup == nil)
        let firstAgentData = try Data(contentsOf: backend.agent)
        let firstAgent = try PropertyListSerialization.propertyList(from: firstAgentData, format: nil) as! [String: Any]
        let firstArguments = firstAgent["ProgramArguments"] as! [String]
        precondition(firstArguments.count == 2)
        precondition(firstArguments[0] == backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path)
        let setupPrefix = "--first-run-setup="
        precondition(firstArguments[1].hasPrefix(setupPrefix) && UUID(uuidString: String(firstArguments[1].dropFirst(setupPrefix.count))) != nil)
        let sentinel = backend.support.appendingPathComponent("appearance.json")
        try Data("preserved settings".utf8).write(to: sentinel)
        let backup = try backend.install(payload: payload)
        precondition(backup != nil && FileManager.default.fileExists(atPath: backup!.path))
        let preserved = try Data(contentsOf: sentinel)
        precondition(preserved == Data("preserved settings".utf8))
        let installedAgent = try PropertyListSerialization.propertyList(from: Data(contentsOf: backend.agent), format: nil) as! [String: Any]
        precondition(installedAgent["ProgramArguments"] as! [String] == [backend.app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path])
        let env = installedAgent["EnvironmentVariables"] as! [String: String]
        precondition(env == ["CODEX_QUOTA_CODEX": customCLI.path, "CODEX_HOME": account,
                             "PATH": customCLI.deletingLastPathComponent().path + ":/usr/bin:/bin:/usr/sbin:/sbin"])

        let originalAgent = try Data(contentsOf: backend.agent)
        let badCLI = root.appendingPathComponent("different-codex")
        try executable(at: badCLI, script: "echo 'unrelated executable'\n")
        expectFailure("无法运行 Codex CLI") { try backend.checkCLI(selectedCLI: badCLI.path) }
        try executable(at: customCLI, script: customScript.replacingOccurrences(of: "echo 'Logged in using ChatGPT' >&2", with: "echo 'Not logged in' >&2; exit 1"))
        expectFailure("尚未登录") { _ = try backend.install(payload: payload) }
        let afterRejectedUpgrade = try Data(contentsOf: backend.agent)
        precondition(afterRejectedUpgrade == originalAgent)
        try UserInstallation.verify(backend.app, against: payload)
        try executable(at: customCLI, script: customScript.replacingOccurrences(of: "Logged in using ChatGPT", with: "Logged in using an API key - PRIVATE-FIXTURE"))
        expectFailure("使用 API Key 登录") { try backend.checkCLI() }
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
        catch { precondition(error.localizedDescription.contains("签名身份不同")) }
        try UserInstallation.verify(backend.app, against: payload)
        precondition(!FileManager.default.fileExists(atPath: backend.support.appendingPathComponent("install.lock").path))
        print("CLI preflight and native installer install/update/identity/config preservation tests passed")
    }
}
