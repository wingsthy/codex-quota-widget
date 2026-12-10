import Foundation

@main
struct SourceInstaller {
    static func main() {
        let arguments = CommandLine.arguments
        let language = QuotaLanguage.system
        if arguments.dropFirst().first == "--uninstall" {
            guard arguments.count == 2 else { exit(2) }
            let installation = UserInstallation(home: FileManager.default.homeDirectoryForCurrentUser, manageService: true)
            do { try installation.uninstall(); print(language.text("额度圆环及其登录启动项已移除。", "Removed the quota indicator and its login entry.")) }
            catch { fputs(language.message(for: error) + "\n", stderr); exit(1) }
            return
        }
        guard arguments.count >= 4 else { exit(2) }
        let environment = ProcessInfo.processInfo.environment
        let account = environment["CODEX_HOME"].map { path in
            path.isEmpty ? "" : URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        }
        let selectedCLI = environment["CODEX_QUOTA_CODEX"].flatMap { $0.isEmpty ? nil : $0 }
        let source = UserInstallation.SourceConfiguration(
            python: arguments[2], preferSavedPython: environment["CODEX_QUOTA_PYTHON", default: ""].isEmpty,
            cliOnPath: arguments[3].hasPrefix("/") ? arguments[3] : nil, accountDirectory: account)
        let installation = UserInstallation(home: FileManager.default.homeDirectoryForCurrentUser, manageService: true, source: source)
        let payload = URL(fileURLWithPath: arguments[1], isDirectory: true)
        do {
            let selection = try CodexCLISelection.sourceInstall(arguments: Array(arguments.dropFirst(4)), configuredPath: selectedCLI)
            if arguments[1] == "--check-cli" {
                let source = try installation.checkCLI(selection: selection)
                print(source.label(in: language) + language.text(" · ChatGPT 已登录", " · Signed in with ChatGPT"))
                return
            }
            let result = try installation.install(payload: payload, selection: selection)
            print(language.text("已安装到 \(installation.app.path)", "Installed to \(installation.app.path)"))
            if let status = result.status { print(status.message(in: language)) }
            if let warning = result.maintenanceWarning { print(warning.displayed(in: language)) }
        } catch {
            fputs(language.message(for: error) + "\n", stderr)
            exit(1)
        }
    }
}
