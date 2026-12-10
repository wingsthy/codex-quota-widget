import AppKit
import CoreGraphics

private struct FixtureFailure: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
}

// Uses only throwaway fixture windows, never the user's Codex windows.
@main
struct BackgroundWindowOrderingTests {
    static func main() {
        do { try run() }
        catch {
            fputs("BackgroundWindowOrderingTests: \(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        if CommandLine.arguments.contains("--other-app") || CommandLine.arguments.contains("--host-app") {
            let other = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 200, height: 120),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
            other.isReleasedWhenClosed = false
            other.orderFrontRegardless()
            let readyUntil = Date().addingTimeInterval(0.15)
            while Date() < readyUntil {
                if let event = app.nextEvent(matching: .any, until: readyUntil, inMode: .default, dequeue: true) {
                    app.sendEvent(event)
                }
            }
            print(other.windowNumber); fflush(stdout)
            DispatchQueue.global().async {
                _ = readLine()
                DispatchQueue.main.async { app.terminate(nil) }
            }
            app.run()
            return
        }
        let host = Process()
        let hostOutput = Pipe(), hostInput = Pipe()
        host.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        host.arguments = ["--host-app"]
        host.standardOutput = hostOutput
        host.standardInput = hostInput
        try host.run()
        defer {
            try? hostInput.fileHandleForWriting.close()
            if host.isRunning { host.terminate() }
            host.waitUntilExit()
        }
        let hostBytes = hostOutput.fileHandleForReading.availableData
        guard let text = String(data: hostBytes, encoding: .utf8),
              let targetNumber = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw FixtureFailure(detail: "Host fixture did not publish its window ID")
        }
        let panel = NSPanel(contentRect: NSRect(x: 120, y: 230, width: 70, height: 28),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .normal
        panel.order(.above, relativeTo: targetNumber)
        let child = Process()
        let output = Pipe(), input = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--other-app"]
        child.standardOutput = output
        child.standardInput = input
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            panel.orderOut(nil)
        }
        let bytes = output.fileHandleForReading.availableData
        guard let text = String(data: bytes, encoding: .utf8),
              let otherNumber = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw FixtureFailure(detail: "Covering fixture did not publish its window ID")
        }
        // Place the panel immediately above the target in our process.
        panel.order(.above, relativeTo: targetNumber)
        app.updateWindows()
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            if let event = app.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
        }
        guard let windows = BackgroundVisibilityPolicy.readWindows() else {
            throw FixtureFailure(detail: "Could not read the current WindowServer ordering")
        }
        guard let targetIndex = windows.firstIndex(where: { $0.number == targetNumber }),
              let panelIndex = windows.firstIndex(where: { $0.number == panel.windowNumber }),
              let otherIndex = windows.firstIndex(where: { $0.number == otherNumber }) else {
            print("Fixture window list: target=\(targetNumber) panel=\(panel.windowNumber) other=\(otherNumber) listed=\(windows.filter { $0.pid == getpid() || $0.pid == child.processIdentifier }.map(\.number))")
            print("AppKit: target_visible=\(true) panel_visible=\(panel.isVisible) active_space=\(true) hidden=\(app.isHidden)")
            for item in CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? [] {
                if let pid = item[kCGWindowOwnerPID as String] as? Int32,
                   pid == getpid() || pid == child.processIdentifier {
                    print("CG fixture:", item[kCGWindowNumber as String] ?? "-", item[kCGWindowIsOnscreen as String] ?? "-")
                }
            }
            fflush(stdout)
            throw FixtureFailure(detail: "The test windows did not appear in the window list")
        }
        guard otherIndex < panelIndex && panelIndex < targetIndex else {
            throw FixtureFailure(detail: "A normal-level quota panel must remain below another app")
        }
        // Check cross-application relative ordering in the opposite direction.
        // It must not pull the fixture's target above the foreign window.
        panel.order(.above, relativeTo: targetNumber)
        guard let reordered = BackgroundVisibilityPolicy.readWindows(),
              let reorderedOther = reordered.firstIndex(where: { $0.number == otherNumber }),
              let reorderedPanel = reordered.firstIndex(where: { $0.number == panel.windowNumber }),
              reorderedOther < reorderedPanel else {
            throw FixtureFailure(detail: "Ordering above the host window must not jump above a foreign app")
        }
        child.terminate()
        child.waitUntilExit()
        let shim = NSPanel(contentRect: NSRect(x: 100, y: 200, width: 200, height: 120), styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        shim.isReleasedWhenClosed = false
        shim.level = .floating
        shim.backgroundColor = .clear
        shim.isOpaque = false
        shim.ignoresMouseEvents = true
        shim.orderFrontRegardless()
        panel.order(.above, relativeTo: targetNumber)
        let flushUntil = Date().addingTimeInterval(0.15)
        while Date() < flushUntil {
            if let event = app.nextEvent(matching: .any, until: flushUntil, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
        }
        guard let primaryTop = NSScreen.screens.first?.frame.maxY else {
            throw FixtureFailure(detail: "A fixture display is required")
        }
        let region = CGRect(x: panel.frame.minX, y: primaryTop - panel.frame.maxY,
                            width: panel.frame.width, height: panel.frame.height)
        let exposed = BackgroundExposureProbe.confirms(target: targetNumber, overlay: panel.windowNumber,
            region: region, primaryTop: primaryTop)
        if !exposed {
            let point = NSPoint(x: region.midX, y: primaryTop - region.midY)
            print("Fixture exposure: target=\(targetNumber) panel=\(panel.windowNumber) shim=\(shim.windowNumber) hit=\(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)) under=\(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: panel.windowNumber))")
            fflush(stdout)
            throw FixtureFailure(detail: "A click-through window should leave the quota region visible")
        }
        let blocker = NSWindow(contentRect: panel.frame, styleMask: [.borderless],
                               backing: .buffered, defer: false)
        blocker.isReleasedWhenClosed = false
        blocker.orderFrontRegardless()
        app.updateWindows()
        let blockerFlush = Date().addingTimeInterval(0.15)
        while Date() < blockerFlush {
            if let event = app.nextEvent(matching: .any, until: blockerFlush, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
        }
        guard !BackgroundExposureProbe.confirms(target: targetNumber, overlay: panel.windowNumber,
            region: region, primaryTop: primaryTop) else {
            throw FixtureFailure(detail: "An actual covering window must still hide the quota")
        }
        blocker.orderOut(nil)
        shim.orderOut(nil)
        print("Screen-overlay exposure verification passed")
        var times: [Double] = []
        for _ in 0..<60 {
            autoreleasepool {
                let start = ProcessInfo.processInfo.systemUptime
                _ = BackgroundVisibilityPolicy.readWindows()
                times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
        }
        let sorted = times.sorted()
        print("Window-list reads: count=60 median_ms=\(sorted[30]) p95_ms=\(sorted[57]) max_ms=\(sorted.last!)")
        print("Background window ordering tests passed")
    }
}
