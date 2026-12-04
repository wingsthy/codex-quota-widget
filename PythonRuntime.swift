import Foundation

/// Shared launch policy for the reader and optional maintenance commands.
/// Packaged apps never fall back to a user's Python when their runtime is missing.
struct PythonRuntime {
    struct Launch {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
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
