import Foundation

@main
struct PythonRuntimeTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("Python/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appendingPathComponent("python3")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let environment = ["PYTHONHOME": "/broken", "PYTHONPATH": "/poison", "PYTHONSTARTUP": "hook",
                           "VIRTUAL_ENV": "/venv", "CONDA_PREFIX": "/conda", "__PYVENV_LAUNCHER__": "wrong",
                           "CODEX_QUOTA_PYTHON": "/wrong", "CODEX_HOME": "/chosen/account",
                           "CODEX_QUOTA_CODEX": "/chosen/codex", "PATH": "/chosen/path", "DYLD_LIBRARY_PATH": "/wrong"]
        let launch = try PythonRuntime.resolve(resources: root, bundled: true, environment: environment)
        precondition(launch.executable == python)
        precondition(launch.arguments == ["-I", "-S", "-B"])
        precondition(launch.environment == ["CODEX_HOME": "/chosen/account", "CODEX_QUOTA_CODEX": "/chosen/codex", "PATH": "/chosen/path"])
        precondition(environment["PYTHONHOME"] == "/broken", "Never mutate the parent environment")
        try FileManager.default.removeItem(at: python)
        do {
            _ = try PythonRuntime.resolve(resources: root, bundled: true, environment: environment)
            preconditionFailure("Missing private Python must not invoke a host Python")
        } catch {}
        let development = try PythonRuntime.resolve(resources: root, bundled: false, environment: ["CODEX_QUOTA_PYTHON": "/usr/bin/python3"])
        precondition(development.executable.path == "/usr/bin/python3")

        let sourcePython = root.appendingPathComponent("source python")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: sourcePython)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sourcePython.path)
        let installed = root.appendingPathComponent("Applications/Codex Quota Overlay.app")
        let label = "com.wingsthy.codex.quotaoverlay"
        let agent = root.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        try FileManager.default.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture: [String: Any] = [
            "Label": label,
            "ProgramArguments": [installed.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path],
            "EnvironmentVariables": ["CODEX_QUOTA_CODEX": "/private/bin/codex", "CODEX_HOME": "/private/account",
                                     "CODEX_QUOTA_PYTHON": sourcePython.path, "PRIVATE_VARIABLE": "hidden"]
        ]
        try PropertyListSerialization.data(fromPropertyList: fixture, format: .xml, options: 0).write(to: agent)
        let saved = PythonRuntime.installedReaderEnvironment([:], bundle: installed, home: root)
        guard saved["CODEX_QUOTA_PYTHON"] == sourcePython.path else {
            fputs("Opening the installed source app must recover its saved Python.\n", stderr)
            exit(1)
        }
        precondition(saved == ["CODEX_QUOTA_CODEX": "/private/bin/codex", "CODEX_HOME": "/private/account",
                               "CODEX_QUOTA_PYTHON": sourcePython.path,
                               "PATH": "/private/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"])
        precondition(PythonRuntime.cliSearchPath(executable: "/opt/homebrew/bin/codex", source: "standalone")
                     == "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin")
        precondition(PythonRuntime.cliSearchPath(executable: "/private/bin/codex", source: "desktop")
                     == "/private/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        let fm = FileManager.default
        let versionBin = root.appendingPathComponent("versions/bin", isDirectory: true)
        try fm.createDirectory(at: versionBin, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: versionBin.appendingPathComponent("node"), withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        let shim = root.appendingPathComponent("codex")
        try fm.createSymbolicLink(atPath: shim.path, withDestinationPath: "versions/bin/codex")
        try fm.createSymbolicLink(atPath: versionBin.appendingPathComponent("codex").path, withDestinationPath: "../../package/bin/codex.js")
        precondition(PythonRuntime.cliSearchPath(executable: shim.path, source: "standalone").split(separator: ":").map(String.init).contains(versionBin.standardizedFileURL.path))
        precondition(!PythonRuntime.cliSearchPath(executable: shim.path, source: "desktop").contains(versionBin.path))
        let reopened = try PythonRuntime.resolve(resources: root, bundled: false, environment: saved)
        precondition(reopened.executable == sourcePython)
        let explicitPython = PythonRuntime.installedReaderEnvironment(["CODEX_QUOTA_PYTHON": "/chosen/python"],
                                                                     bundle: installed, home: root)
        precondition(explicitPython["CODEX_QUOTA_PYTHON"] == "/chosen/python")
        let explicit = ["CODEX_QUOTA_CODEX": "/chosen", "CODEX_HOME": "/other/account"]
        precondition(PythonRuntime.installedReaderEnvironment(explicit, bundle: installed, home: root) == explicit)
        let inheritedHome = ["CODEX_HOME": "/other/account"]
        precondition(PythonRuntime.installedReaderEnvironment(inheritedHome, bundle: installed, home: root) == saved)
        var defaultAccount = fixture
        defaultAccount["EnvironmentVariables"] = ["CODEX_QUOTA_CODEX": "/private/bin/codex"]
        try PropertyListSerialization.data(fromPropertyList: defaultAccount, format: .xml, options: 0).write(to: agent)
        precondition(PythonRuntime.installedReaderEnvironment(inheritedHome, bundle: installed, home: root)["CODEX_HOME"] == "")
        let backup = installed.appendingPathExtension("backup")
        precondition(PythonRuntime.installedReaderEnvironment([:], bundle: backup, home: root).isEmpty)
        var stale = fixture
        stale["ProgramArguments"] = [backup.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path]
        try PropertyListSerialization.data(fromPropertyList: stale, format: .xml, options: 0).write(to: agent)
        precondition(PythonRuntime.installedReaderEnvironment([:], bundle: installed, home: root).isEmpty)
        print("Python runtime isolation policy tests passed")
    }
}
