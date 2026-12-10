import Foundation

@main
struct OverlayInstanceTests {
    static func main() throws {
        if CommandLine.arguments.count == 2 {
            let directory = URL(fileURLWithPath: CommandLine.arguments[1])
            do { _ = try OverlayInstance(in: directory) }
            catch OverlayInstance.Status.alreadyRunning { exit(2) }
            return
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func startAnotherInstance() throws -> Int32 {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).absoluteURL
            child.arguments = [directory.path]
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus
        }

        do {
            let owner = try OverlayInstance(in: directory)
            let status = try withExtendedLifetime(owner) { try startAnotherInstance() }
            precondition(status == 2, "A running overlay must block a second process")
        }
        let status = try startAnotherInstance()
        precondition(status == 0, "A stale lock file must not block the next launch")
        print("Overlay single-instance tests passed")
    }
}
