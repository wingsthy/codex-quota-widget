import Foundation

/// Shared launch policy for the reader and optional maintenance commands.
/// Packaged apps never fall back to a user's Python when their runtime is missing.
struct PythonRuntime {
    struct Launch {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
    }

    static func isInstalled(_ bundle: URL, in home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let installed = home.appendingPathComponent("Applications/Codex Quota Overlay.app")
        return bundle.resolvingSymlinksInPath().path == installed.resolvingSymlinksInPath().path
    }

    static func cliSearchPath(executable: String, source: String?) -> String {
        let directory = URL(fileURLWithPath: executable).deletingLastPathComponent().path
        var search = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        // A standalone npm launcher can live outside the package manager's
        // Node directory. Keep the additional lookup bounded and deterministic.
        if source != "desktop" {
            let fm = FileManager.default
            var link = URL(fileURLWithPath: executable)
            var visited = Set<String>()
            while visited.count < 16, visited.insert(link.path).inserted,
                  let target = try? fm.destinationOfSymbolicLink(atPath: link.path) {
                link = URL(fileURLWithPath: target, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
                let bin = link.deletingLastPathComponent()
                if fm.isExecutableFile(atPath: bin.appendingPathComponent("node").path),
                   !search.contains(bin.path), !bin.path.contains(":") { search.append(bin.path) }
            }
            for bin in ["/opt/homebrew/bin", "/usr/local/bin"] where !search.contains(bin) { search.append(bin) }
        }
        return ([directory] + search.filter { $0 != directory }).joined(separator: ":")
    }

    // Finder can start the installed app without launchd's reader environment.
    // Reuse only the setup for this installed executable, and keep the CLI and
    // account directory together. A managed instance also reads the newest
    // selection after the settings window has repaired its on-disk source.
    static func installedReaderEnvironment(_ environment: [String: String], bundle: URL,
                                           home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                           useSavedSelection: Bool = false) -> [String: String] {
        guard useSavedSelection || environment["CODEX_QUOTA_CODEX"] == nil, isInstalled(bundle, in: home) else { return environment }
        let installed = home.appendingPathComponent("Applications/Codex Quota Overlay.app")
        let label = "com.wingsthy.codex.quotaoverlay"
        let agent = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard let size = try? agent.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024,
              let bytes = try? Data(contentsOf: agent),
              let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              plist["Label"] as? String == label,
              (plist["ProgramArguments"] as? [String])?.first == installed.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path,
              let saved = plist["EnvironmentVariables"] as? [String: String],
              let cli = saved["CODEX_QUOTA_CODEX"], cli.hasPrefix("/") else { return environment }
        var result = environment
        result["CODEX_QUOTA_CODEX"] = cli
        result["CODEX_QUOTA_SOURCE"] = saved["CODEX_QUOTA_SOURCE"]
        result["CODEX_HOME"] = saved["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? ""
        if result["CODEX_QUOTA_PYTHON"] == nil, let python = saved["CODEX_QUOTA_PYTHON"], python.hasPrefix("/") {
            result["CODEX_QUOTA_PYTHON"] = python
        }
        result["PATH"] = cliSearchPath(executable: cli, source: saved["CODEX_QUOTA_SOURCE"])
        return result
    }

    static func resolve(resources: URL, bundled: Bool, environment: [String: String]) throws -> Launch {
        let executable: URL
        if bundled {
            executable = resources.appendingPathComponent("Python/bin/python3")
        } else {
            let path = environment["CODEX_QUOTA_PYTHON"] ?? "/usr/bin/python3"
            guard path.hasPrefix("/") else { throw CocoaError(.fileNoSuchFile) }
            executable = URL(fileURLWithPath: path)
        }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        // This is a child-only copy. It does not alter the user's shell or CLI login.
        let clean = environment.filter { key, _ in
            !key.hasPrefix("PYTHON") && !key.hasPrefix("CONDA") &&
            key != "VIRTUAL_ENV" && key != "__PYVENV_LAUNCHER__" &&
            key != "CODEX_QUOTA_PYTHON" && !key.hasPrefix("DYLD_")
        }
        return Launch(executable: executable, arguments: ["-I", "-S", "-B"], environment: clean)
    }
}
