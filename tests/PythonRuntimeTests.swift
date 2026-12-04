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
        print("Python runtime isolation policy tests passed")
    }
}
