import AppKit
import ApplicationServices

private final class IndicatorAnchor: NSView {
    var onClick: (() -> Void)?
    private var pressed = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        if pressed { onClick?() }
    }
}

@main
struct QuotaOverviewWindowTests {
    static func main() {
        do { try runTests() }
        catch { fail(error.localizedDescription) }
    }

    private static func runTests() throws {
        if CommandLine.arguments.dropFirst().first == "--first-run-select" {
            guard let mode = CommandLine.arguments.dropFirst(2).first.flatMap(QuotaDisplayMode.init(rawValue:)) else { exit(2) }
            pressDisplayChoice(mode, in: getppid())
            return
        }
        if CommandLine.arguments.dropFirst().first == "--first-run-settings" {
            let controls = setupElements(pid: getppid())
            guard let settings = controls.first(where: { $0.label == "Open System Settings…" }) else {
                fail("First run with missing permission must expose the direct settings action")
            }
            require(AXUIElementPerformAction(settings.element, kAXPressAction as CFString) == .success,
                    "Pressing the settings action must succeed")
            return
        }
        let arguments = Array(CommandLine.arguments.dropFirst())
        let app = NSApplication.shared
        let editorFixture = arguments.first == "--editor-focus" || arguments.first == "--editor-host"
        app.setActivationPolicy(editorFixture ? .regular : .accessory)
        if editorFixture { app.finishLaunching() }
        if CommandLine.arguments.contains("--first-run-picker") {
            app.finishLaunching()
            testFirstRunDisplayChoice()
            return
        }
        guard let screen = NSScreen.screens.first?.visibleFrame else { fail("A screen is required for window tests") }
        if CommandLine.arguments.contains("--nonactivating-overview") {
            testNonactivatingOverview(app, screen: screen)
            return
        }
        if CommandLine.arguments.contains("--editor-host") {
            serveEditor(app, screen: screen)
            return
        }
        if arguments.first == "--editor-focus" {
            guard let result = arguments.dropFirst().first else { fail("Missing the editor focus test receipt") }
            if !arguments.contains("--external-only") { testOwnEditor(app, screen: screen) }
            if !arguments.contains("--owned-only") {
                let external = arguments.dropFirst(3).first
                try testSeparateEditor(app, screen: screen, executable: external)
            }
            try Data("passed\n".utf8).write(to: URL(fileURLWithPath: result))
            return
        }
        testNonactivatingOverview(app, screen: screen)
        app.finishLaunching()
        testMenuBarSetup()
        testFirstRunDisplayChoice()
    }

    private static func testNonactivatingOverview(_ app: NSApplication, screen: NSRect) {
        guard let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier, frontPID != getpid() else {
            fail("The background overview test needs another app in the foreground")
        }
        let composer = NSPanel(contentRect: NSRect(x: screen.midX, y: screen.midY - 50, width: 112, height: 24),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        composer.level = .floating
        composer.orderFrontRegardless()
        defer { composer.orderOut(nil) }
        let anchor = IndicatorAnchor(frame: NSRect(origin: .zero, size: composer.frame.size))
        composer.contentView = anchor
        let overview = QuotaOverviewPopover(presentation: QuotaSetupPresentation()) { _ in }
        defer { overview.close() }
        anchor.onClick = { [weak anchor] in
            guard let anchor else { return }
            if overview.isShown { overview.close() }
            else { overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 0) }
        }

        func checkEscape(from anchor: NSView, on edge: NSRectEdge, named name: String) {
            overview.show(relativeTo: anchor, preferredEdge: edge, windowCount: 0)
            waitUntil("The \(name) overview must receive keys without becoming the foreground app") {
                overview.isShown && app.keyWindow != nil
            }
            require(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID,
                    "Opening from the \(name) changed foreground \(frontPID) to \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), test pid \(getpid())")
            sendKey("\u{1b}", code: 53, to: app.keyWindow)
            waitUntil("Esc must dismiss the \(name) overview and release its key window") {
                !overview.isShown && app.keyWindow == nil
            }
            require(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID,
                    "Closing from the \(name) changed foreground \(frontPID) to \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), test pid \(getpid())")
        }

        checkEscape(from: anchor, on: .maxY, named: "composer")
        let anchorPoint = NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY)
        click(anchorPoint, in: composer)
        waitUntil("Clicking the composer indicator must open the overview") { overview.isShown && app.keyWindow != nil }
        guard let overviewWindow = app.keyWindow else { fail("The overview has no key window") }
        let startingX = overviewWindow.frame.minX
        composer.setFrameOrigin(NSPoint(x: composer.frame.minX + 40, y: composer.frame.minY))
        waitUntil("The overview must follow a moving anchor") { abs(overviewWindow.frame.minX - startingX - 40) < 1 }
        click(anchorPoint, in: composer)
        waitUntil("Clicking the same indicator must dismiss the overview") { !overview.isShown }

        let outside = NSPanel(contentRect: NSRect(x: screen.minX + 12, y: screen.minY + 12, width: 80, height: 24),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let other = IndicatorAnchor(frame: NSRect(origin: .zero, size: outside.frame.size))
        var receivedClick = false
        other.onClick = { receivedClick = true }
        outside.contentView = other
        outside.orderFrontRegardless()
        defer { outside.orderOut(nil) }
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 0)
        waitUntil("The overview must open before the outside click") { overview.isShown }
        click(NSPoint(x: other.bounds.midX, y: other.bounds.midY), in: outside)
        waitUntil("An outside click must dismiss the overview and reach its target") { !overview.isShown && receivedClick }

        composer.setFrameOrigin(NSPoint(x: screen.maxX - composer.frame.width - 8, y: screen.maxY - composer.frame.height - 8))
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 0)
        waitUntil("The overview must fit below the composer at the upper screen edge") {
            guard overview.isShown, let frame = app.keyWindow?.frame else { return false }
            return screen.contains(frame) && frame.maxY <= composer.frame.minY
        }
        overview.close()

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }
        guard let button = statusItem.button else { fail("The menu bar fixture must have a button") }
        button.title = "Quota Test"
        waitUntil("The menu bar button must be attached to a window") { button.window != nil }
        checkEscape(from: button, on: .minY, named: "menu bar")
        print("Background composer and menu bar overviews preserved the foreground app and handled Escape, outside clicks and anchor movement")
    }

    private static func testOwnEditor(_ app: NSApplication, screen: NSRect) {
        let host = NSWindow(contentRect: NSRect(x: screen.midX - 260, y: screen.midY - 150, width: 520, height: 300),
                            styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextField(frame: NSRect(x: 25, y: 96, width: 160, height: 24))
        host.contentView?.addSubview(editor)
        if #available(macOS 14, *) { app.activate() }
        else { app.activate(ignoringOtherApps: true) }
        host.makeKeyAndOrderFront(nil)
        host.makeMain()
        require(host.makeFirstResponder(editor), "The editor must accept focus")
        let ringFrame = NSRect(x: screen.midX, y: screen.midY - 50, width: 112, height: 24)
        let ring = NSPanel(contentRect: ringFrame, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        ring.level = .floating
        ring.orderFrontRegardless()
        let anchor = IndicatorAnchor(frame: NSRect(origin: .zero, size: ringFrame.size))
        ring.contentView = anchor
        let overview = QuotaOverviewPopover(presentation: QuotaSetupPresentation()) { _ in }
        var anchorClicks = 0
        anchor.onClick = { [weak anchor] in
            guard let anchor else { return }
            anchorClicks += 1
            if overview.isShown { overview.close() }
            else { overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2) }
        }
        defer {
            overview.close()
            ring.orderOut(nil)
            host.orderOut(nil)
        }

        waitUntil("The active editor fixture must receive the initial keyboard focus") {
            app.isActive && host.isKeyWindow && editor.currentEditor() != nil
        }
        let anchorPoint = NSPoint(x: ringFrame.width / 2, y: ringFrame.height / 2)
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("The overview must accept keyboard events") {
            guard let window = app.keyWindow else { return false }
            return overview.isShown && window !== ring && window !== host
        }
        sendKey("\u{1b}", code: 53, to: app.keyWindow)
        waitUntil("Esc must close the overview and return focus to the editor (shown=\(overview.isShown), active=\(app.isActive), key=\(app.keyWindow?.windowNumber ?? -1), editor=\(host.windowNumber))") {
            !overview.isShown && host.isKeyWindow && editor.currentEditor() != nil
        }
        sendKey("x", code: 7, to: host)
        waitUntil("The editor must accept input after closing the overview") { editor.currentEditor()?.string == "x" }

        click(anchorPoint, in: ring)
        waitUntil("A click must open the overview") { overview.isShown && app.keyWindow != nil && app.keyWindow !== host }
        click(anchorPoint, in: ring)
        waitUntil("Clicking the indicator must close the overview (shown=\(overview.isShown) focus=\(app.keyWindow?.windowNumber ?? -1) host=\(host.windowNumber) clicks=\(anchorClicks))") {
            !overview.isShown && host.isKeyWindow
        }

        let editorPoint = NSPoint(x: editor.frame.midX, y: editor.frame.midY)
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("The overview must open again") { overview.isShown && app.keyWindow !== host }
        click(editorPoint, in: host)
        waitUntil("Clicking outside the overview must close it and focus the editor") {
            !overview.isShown && host.isKeyWindow && editor.currentEditor() != nil
        }

        let alternate = NSView(frame: NSRect(x: 210, y: 145, width: 80, height: 24))
        host.contentView?.addSubview(alternate)
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("Open the first anchor before moving the overview") { overview.isShown && app.keyWindow != nil && app.keyWindow !== host }
        let initialOverviewFrame = app.keyWindow?.frame
        overview.show(relativeTo: alternate, preferredEdge: .minY, windowCount: 2)
        waitUntil("The overview must accept keys at the new anchor") {
            overview.isShown && overview.anchorView === alternate && app.keyWindow != nil && app.keyWindow !== host &&
                app.keyWindow?.frame != initialOverviewFrame
        }
        sendKey("\u{1b}", code: 53, to: app.keyWindow)
        waitUntil("Closing after an anchor change must return focus to the editor") { !overview.isShown && host.isKeyWindow }

        for y in [screen.minY + 8, screen.maxY - ringFrame.height - 8] {
            ring.setFrameOrigin(NSPoint(x: ringFrame.minX, y: y))
            overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
            waitUntil("Cocoa must keep the overview onscreen near the upper and lower screen edges") {
                guard overview.isShown, let window = app.keyWindow, window !== host, window.isVisible else { return false }
                return screen.insetBy(dx: -12, dy: -12).contains(window.frame)
            }
            overview.close()
            waitUntil("Closing must return keyboard focus to the editor") { !overview.isShown && host.isKeyWindow }
        }
        print("Overview interaction tests passed: Escape, second click, outside click, typing after dismissal, switching anchors and screen edges")
    }

    private static func serveEditor(_ app: NSApplication, screen: NSRect) {
        let host = NSWindow(contentRect: NSRect(x: screen.midX - 280, y: screen.midY - 180, width: 560, height: 370),
                            styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextField(frame: NSRect(x: 25, y: 120, width: 180, height: 24))
        host.contentView?.addSubview(editor)
        DispatchQueue.global().async {
            while let command = readLine() {
                DispatchQueue.main.sync {
                    if command == "activate" {
                        if #available(macOS 14, *) { app.activate() }
                        else { app.activate(ignoringOtherApps: true) }
                        host.makeKeyAndOrderFront(nil)
                        require(host.makeFirstResponder(editor), "The separate editor must accept focus")
                    } else if command == "type" && host.isKeyWindow && editor.currentEditor() != nil {
                        sendKey("y", code: 16, to: host)
                        waitUntil("Typing must reach the separate editor") { editor.currentEditor()?.string == "y" }
                    }
                    print("\(app.isActive) \(host.isKeyWindow) \(editor.currentEditor()?.string == "y")")
                    fflush(stdout)
                }
            }
            DispatchQueue.main.async { app.terminate(nil) }
        }
        app.run()
    }

    private static func testSeparateEditor(_ app: NSApplication, screen: NSRect, executable: String?) throws {
        let child = Process()
        let commands = Pipe(), results = Pipe()
        child.executableURL = URL(fileURLWithPath: executable ?? CommandLine.arguments[0])
        child.arguments = ["--editor-host"]
        child.standardInput = commands
        child.standardOutput = results
        try child.run()
        defer {
            try? commands.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        func ask(_ command: String) throws -> String {
            try commands.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
            return String(decoding: results.fileHandleForReading.availableData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        waitUntil("The separate editor app must initialize") {
            NSRunningApplication(processIdentifier: child.processIdentifier) != nil
        }
        if #available(macOS 14, *), let editor = NSRunningApplication(processIdentifier: child.processIdentifier) {
            app.yieldActivation(to: editor)
        }
        _ = try ask("activate")
        waitUntil("The separate fixture must become active") {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier &&
                (try? ask("state")) == "true true false"
        }

        let ring = NSPanel(contentRect: NSRect(x: screen.midX, y: screen.midY - 46, width: 112, height: 24),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        ring.level = .floating
        ring.orderFrontRegardless()
        let overview = QuotaOverviewPopover(presentation: QuotaSetupPresentation()) { _ in }
        defer { overview.close(); ring.orderOut(nil) }
        guard let anchor = ring.contentView else { fail("The indicator panel must have an anchor view") }
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("The overview must receive keys (shown=\(overview.isShown) active=\(app.isActive) key=\(app.keyWindow?.windowNumber ?? -1) fixture=\(child.processIdentifier) front=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1))") {
            overview.isShown && app.keyWindow != nil && app.keyWindow !== ring
        }
        guard let overviewWindow = app.keyWindow else { fail("The external editor fixture has no overview window") }
        require(NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier,
                "Opening the overview must keep the editor app in front")
        sendKey("\u{1b}", code: 53, to: overviewWindow)
        waitUntil("Esc must dismiss the nonactivating overview (shown=\(overview.isShown), key=\(app.keyWindow?.windowNumber ?? -1), front=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1))") {
            !overview.isShown && app.keyWindow !== overviewWindow
        }
        require(NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier,
                "Dismissing the overview must keep the editor app in front")
        waitUntil("Keyboard focus must return to the separate editor") { (try? ask("state")) == "true true false" }
        let restored = try ask("type")
        require(restored == "true true true", "The separate editor must retain focus and accept input: \(restored)")
        print("Overview keeps the other app active and returns keyboard input to its editor")
    }

    private static func testMenuBarSetup() {
        guard AXIsProcessTrusted() else {
            fail("Status window interaction not run: this fixture has no Accessibility access")
        }
        let now = Date().timeIntervalSince1970
        let reading = QuotaSnapshot(status: "ok", fetched_at: now,
            windows: [QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 64, resets_at: now + 1800)])
        func overview(_ mode: QuotaDisplayMode) -> QuotaSetupOverview {
            QuotaSetupOverview(trusted: false, codexActive: false, aligned: false, obstructed: false,
                               snapshot: reading, mode: mode, language: .english)
        }
        let presentation = QuotaSetupPresentation()
        presentation.update(overview(.composer))
        let setup = QuotaSetupWindow(presentation: presentation) { action in
            guard case .displayMode(.menuBar) = action else { fail("The menu bar action must only change the display mode") }
            presentation.update(overview(.menuBar))
        }
        defer { setup.close() }
        setup.layout(for: presentation.overview, on: NSScreen.screens.first)
        setup.showWindow(nil)
        waitUntil("The independent status window must be visible") { setup.window?.isVisible == true }
        var pressed = false
        DispatchQueue.global().async {
            let controls = setupElements()
            require(controls.contains { $0.label == "Enable Accessibility…" && $0.role == kAXButtonRole },
                         "First-run status must show the Accessibility action")
            guard let menu = controls.first(where: { $0.label == "Menu bar only" && $0.role == kAXButtonRole }) else {
                fail("First-run status must offer menu bar only")
            }
            DispatchQueue.main.async {
                // In this fixture the Accessibility client and SwiftUI view
                // share a process, so the press must run on the UI thread.
                let result = AXUIElementPerformAction(menu.element, kAXPressAction as CFString)
                require(result == .success, "The displayed menu bar choice must be actionable")
                pressed = true
            }
        }
        waitUntil("The displayed choice must enter menu bar mode") { pressed && presentation.overview.status == .menuBarOnly }
        require(presentation.overview.hasUsableQuota && presentation.overview.readingLabel == "Available",
                "Switching to menu bar mode must keep the existing quota")
        var statusUpdated = false
        // Let SwiftUI publish the new accessibility tree after the button action.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            DispatchQueue.global().async {
                let labels = setupElements().map(\.label)
                require(labels.contains("Available") && labels.contains("Optional") && !labels.contains("Enable Accessibility…"),
                             "Menu bar mode must show a readable quota with optional Accessibility")
                DispatchQueue.main.async { statusUpdated = true }
            }
        }
        waitUntil("The status window must reflect menu bar mode") { statusUpdated }
        print("First-run status offers menu bar only and keeps the current reading without calling the permission action")
    }

    private static func setupElements(pid: pid_t = getpid()) -> [(element: AXUIElement, role: String, label: String)] {
        func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success ? value : nil
        }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let status = windows.first(where: { attribute($0, kAXTitleAttribute) as? String == "Indicator status" }) else { return [] }
        var pending = [status]
        var controls: [(element: AXUIElement, role: String, label: String)] = []
        for _ in 0..<180 {
            guard let element = pending.popLast() else { break }
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                if let label = attribute(element, key) as? String { controls.append((element, role, label)) }
            }
            pending.append(contentsOf: attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return controls
    }

    private static func pressDisplayChoice(_ mode: QuotaDisplayMode, in pid: pid_t) {
        let controls = setupElements(pid: pid).filter { $0.role == kAXRadioButtonRole || $0.role == kAXButtonRole }
        let names = Set(controls.map(\.label))
        require(QuotaDisplayMode.allCases.allSatisfy { names.contains($0.title(in: .english)) },
                     "First run must expose all three display choices directly")
        guard let choice = controls.first(where: { $0.label == mode.title(in: .english) }) else {
            fail("The chosen mode must be actionable")
        }
        require(AXUIElementPerformAction(choice.element, kAXPressAction as CFString) == .success,
                "Pressing the display mode must succeed")
    }

    private static func testFirstRunDisplayChoice() {
        guard AXIsProcessTrusted() else { fail("First-run interaction not run: this fixture has no Accessibility access") }
        let now = Date().timeIntervalSince1970
        let reading = QuotaSnapshot(status: "ok", fetched_at: now,
            windows: [QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 64, resets_at: now + 1800)])
        var trusted = true
        func overview(_ mode: QuotaDisplayMode) -> QuotaSetupOverview {
            QuotaSetupOverview(trusted: trusted, codexActive: true, aligned: true, obstructed: false,
                               snapshot: reading, mode: mode, language: .english)
        }
        let presentation = QuotaSetupPresentation()
        presentation.update(overview(.composer))
        var settingsActions = 0
        let setup = QuotaSetupWindow(presentation: presentation, firstRun: true) { action in
            switch action {
            case .displayMode(let mode): presentation.update(overview(mode))
            case .openAccessibilitySettings: settingsActions += 1
            default: fail("First-run choices must not request authorization")
            }
        }
        defer { setup.close() }
        setup.layout(for: presentation.overview, on: NSScreen.screens.first)
        setup.showWindow(nil)
        waitUntil("The first-run status window must be visible") { setup.window?.isVisible == true }

        func inspect(_ arguments: [String]) {
            // Use an external AX client so SwiftUI handles requests on its UI thread.
            let inspector = Process()
            inspector.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            inspector.arguments = arguments
            do { try inspector.run() }
            catch { fail("Could not start the Accessibility test client: \(error.localizedDescription)") }
            defer { if inspector.isRunning { inspector.terminate() } }
            waitUntil("The external Accessibility client must finish") { !inspector.isRunning }
            require(inspector.terminationReason == .exit && inspector.terminationStatus == 0,
                    "The Accessibility test client must exit successfully")
        }
        func select(_ mode: QuotaDisplayMode) {
            inspect(["--first-run-select", mode.rawValue])
            waitUntil("Selecting a first-run choice must update display mode") { presentation.overview.mode == mode }
        }

        select(.both)
        require(presentation.overview.status == .ready, "Both display modes must work when positioning is authorized")
        trusted = false
        presentation.update(overview(.both))
        require(presentation.overview.status == .permission, "The composer must still indicate missing authorization")
        inspect(["--first-run-settings"])
        require(settingsActions == 1 && presentation.overview.status == .permission && presentation.overview.hasUsableQuota,
                "Opening the settings must not grant permission, change display mode, or lose quota")
        select(.menuBar)
        require(presentation.overview.status == .menuBarOnly && presentation.overview.hasUsableQuota,
                "Menu bar only must keep the current reading without positioning permission")
        print("First-run mode and settings actions worked with missing permission and preserved the current quota")
    }

    private static func waitUntil(_ message: @autoclosure () -> String, _ check: () -> Bool) {
        let app = NSApplication.shared
        let deadline = Date().addingTimeInterval(3)
        while !check() && Date() < deadline {
            if let event = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02),
                                         inMode: .default, dequeue: true) { app.sendEvent(event) }
        }
        require(check(), message())
    }

    private static func require(_ result: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
        if !result() { fail(message()) }
    }

    private static func fail(_ message: String) -> Never {
        fputs("QuotaOverviewWindowTests: \(message)\n", stderr)
        exit(EXIT_FAILURE)
    }

    private static func sendKey(_ characters: String, code: UInt16, to window: NSWindow?) {
        guard let window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            fail("Could not send a key to the test window")
        }
        NSApp.postEvent(event, atStart: false)
    }

    private static func click(_ point: NSPoint, in window: NSWindow) {
        for (index, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: index + 1, clickCount: 1, pressure: index == 0 ? 1 : 0) else {
                fail("Could not send a click to the test window")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }
}
