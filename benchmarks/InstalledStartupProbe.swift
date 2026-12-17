import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

private func windowElements(pid: pid_t, titles: [String]) -> [(element: AXUIElement, role: String, label: String)] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
    var remaining = windows.filter { titles.contains(attribute($0, kAXTitleAttribute) as? String ?? "") }
    var elements: [(AXUIElement, String, String)] = []
    for _ in 0..<250 {
        guard let element = remaining.popLast() else { break }
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let label = attribute(element, key) as? String { elements.append((element, role, label)) }
        }
        remaining.append(contentsOf: attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
    }
    return elements
}

private func hasVisibleStatus(pid: pid_t) -> Bool {
    let labels = Set(windowElements(pid: pid, titles: ["Indicator status"]).map(\.label))
    return ["5-hour quota", "Weekly quota", "82%", "64%", "Available", "Optional"].allSatisfy(labels.contains) &&
        hasVisibleSetupWindow(pid: pid) == true
}

private func hasVisibleSetupWindow(pid: pid_t) -> Bool? {
    guard let visible = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
    return visible.contains { window in
        guard window[kCGWindowOwnerPID as String] as? Int32 == pid,
              let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
        return (bounds["Width"] ?? 0) > 200 && (bounds["Height"] ?? 0) > 200
    }
}

@main
struct InstalledStartupProbe {
    private enum DisplayBlocked: String, Error { case shielded, overlap, hitUnconfirmed }

    static func main() {
        do { try run() }
        catch DisplayBlocked.shielded {
            fputs("BLOCKED: A full-area window at the display shielding level covers the indicator.\n", stderr)
            exit(4)
        }
        catch DisplayBlocked.overlap {
            fputs("BLOCKED: A window above the indicator intersects it. The exposure cannot be confirmed.\n", stderr)
            exit(4)
        }
        catch DisplayBlocked.hitUnconfirmed {
            fputs("BLOCKED: The indicator was not the topmost window at all three sample points.\n", stderr)
            exit(4)
        }
        catch {
            fputs(QuotaLanguage.english.message(for: error) + "\n", stderr)
            exit(1)
        }
    }

    private static func windowBounds(_ window: [String: Any]) -> CGRect? {
        guard let bounds = window[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }

    private static func overlaps(_ window: [String: Any], _ region: CGRect) -> Bool {
        (window[kCGWindowAlpha as String] as? Double ?? 0) > 0 && windowBounds(window)?.intersects(region) == true
    }

    private static func isDisplayShield<S: Sequence>(_ windows: S, covering region: CGRect) -> Bool where S.Element == [String: Any] {
        let shieldingLevel = Int(CGShieldingWindowLevel())
        return windows.contains {
            ($0[kCGWindowLayer as String] as? Int ?? 0) >= shieldingLevel &&
            ($0[kCGWindowAlpha as String] as? Double ?? 0) >= 1 && windowBounds($0)?.contains(region) == true
        }
    }

    private static func topmostWindowHits(in region: CGRect) -> [Int] {
        guard let top = NSScreen.screens.first?.frame.maxY else { return [] }
        let fractions: [CGFloat] = [0.15, 0.5, 0.85]
        return fractions.map { fraction in
            let point = NSPoint(x: region.minX + fraction * region.width, y: top - region.midY)
            return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        }
    }

    private static func exposureBlocker(above: ArraySlice<[String: Any]>, region: CGRect, expected: Int?) -> DisplayBlocked? {
        if isDisplayShield(above, covering: region) { return .shielded }
        if above.contains(where: { overlaps($0, region) }) { return .overlap }
        let hits = topmostWindowHits(in: region)
        guard let expected, hits.count == 3, hits.allSatisfy({ $0 == expected }) else { return .hitUnconfirmed }
        return nil
    }

    private static func run() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "--check-isolation":
            _ = fixtureHome()
            let defaults = UserDefaults.standard
            let pausedComposer = arguments.contains("--expect-paused-composer")
            guard defaults.string(forKey: "quotaDisplayMode") == (pausedComposer ? "composer" : "menuBar"),
                  defaults.string(forKey: "quotaLanguage") == "english",
                  !defaults.bool(forKey: "quotaAlertsEnabled"), !defaults.bool(forKey: "quotaLocalHistory"),
                  !defaults.bool(forKey: "quotaAutoCheckUpdates"),
                  defaults.string(forKey: "quotaUpdateFrequency") == "never" else { exit(2) }
            if pausedComposer {
                guard arguments.contains("--startup-only"), let until = defaults.object(forKey: "quotaPauseUntil") as? Date,
                      (1...3600).contains(until.timeIntervalSinceNow) else { exit(2) }
            }
            guard arguments.contains("--startup-only") || AXIsProcessTrusted() else {
                fputs("The test runner needs existing Accessibility access to inspect the test window.\n", stderr)
                exit(3)
            }
        case "--install-fixture", "--install-standalone-fixture":
            guard arguments.count == 3 || arguments.count == 4 else { exit(2) }
            let source = arguments.dropFirst(3).first.map {
                UserInstallation.SourceConfiguration(python: $0, preferSavedPython: false, cliOnPath: nil, accountDirectory: nil)
            }
            let install = UserInstallation(home: fixtureHome(), manageService: false, source: source)
            let selection: CodexCLISelection = arguments[0] == "--install-standalone-fixture"
                ? .standalone : .custom(arguments[2])
            _ = try install.install(payload: URL(fileURLWithPath: arguments[1]), selection: selection)
        case "--trusted-desktop-cli":
            guard let cli = CodexCLIConfiguration.installedDesktopCLI(home: fixtureHome()) else {
                throw InstallFailure("找不到签名有效的桌面内置 CLI。", "No trusted desktop CLI was found.")
            }
            print(cli.path)
        case "--disable-fixture-login-start":
            let home = fixtureHome()
            let app = home.appendingPathComponent("Applications/Codex Quota Overlay.app")
            try QuotaLoginStartup.set(false, home: home, app: app)
        case "--finder-launch":
            guard let cli = arguments.dropFirst().first else { exit(2) }
            try launchFromFinder(cli: cli, arguments: Array(arguments.dropFirst(2)))
        case "--select-first-run-menu-bar":
            guard arguments.count == 2, let pid = pid_t(arguments[1]) else { exit(2) }
            try selectFirstRunMenuBar(pid: pid)
        case "--installer-window":
            guard arguments.count == 4, let pid = pid_t(arguments[1]) else { exit(2) }
            try checkInstaller(pid: pid, executable: arguments[2], expecting: arguments[3])
        case "--quota-lifecycle":
            guard (3...4).contains(arguments.count), let pid = pid_t(arguments[1]) else { exit(2) }
            try checkQuotaLifecycle(pid: pid, stage: arguments[2], argument: arguments.dropFirst(3).first)
        case "--composer-reset":
            guard arguments.count == 3, let pid = pid_t(arguments[1]), let reset = Double(arguments[2]), reset.isFinite else { exit(2) }
            try checkComposerReset(pid: pid, reset: reset)
        case "--composer-renewed":
            guard arguments.count == 3, let pid = pid_t(arguments[1]), let following = AfterReset(rawValue: arguments[2]) else { exit(2) }
            try checkComposerReset(pid: pid, reset: nil, following: following)
        case "--source-repair":
            guard (3...4).contains(arguments.count), let pid = pid_t(arguments[1]) else { exit(2) }
            try checkSourceRepair(pid: pid, stage: arguments[2], selection: arguments.dropFirst(3).first)
        case "--display-pause":
            guard arguments.count == 3, let pid = pid_t(arguments[1]) else { exit(2) }
            try checkDisplayPause(pid: pid, action: arguments[2])
        case "--history-window":
            guard arguments.count == 3, let pid = pid_t(arguments[1]) else { exit(2) }
            try checkHistoryWindow(pid: pid, action: arguments[2])
        case "--period-menu":
            guard (2...3).contains(arguments.count), let pid = pid_t(arguments[1]) else { exit(2) }
            if arguments.count == 3, arguments[2] != "restored" { exit(2) }
            try checkPeriodMenu(pid: pid, restored: arguments.count == 3)
        case "--alert-permission":
            guard arguments.count == 3, let pid = pid_t(arguments[1]), ["off", "unavailable"].contains(arguments[2]) else { exit(2) }
            try checkAlertPermission(pid: pid, enabled: arguments[2] == "unavailable")
        case "--diagnostics-preview":
            guard arguments.count == 4, let pid = pid_t(arguments[1]), let language = QuotaLanguage(rawValue: arguments[3]) else { exit(2) }
            try checkDiagnosticsPreview(pid: pid, version: arguments[2], language: language)
        case "--codex-in-foreground":
            _ = fixtureHome()
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex" else {
                throw InstallFailure("Codex 当前不在前台。", "Codex is not in the foreground; the composer fixture has not been started.")
            }
        case "--observe-codex-activity":
            _ = fixtureHome()
            let notifications = NSWorkspace.shared.notificationCenter
            let subscription = notifications.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { _ in emitCodexActivity() }
            let heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in emitCodexActivity() }
            heartbeat.tolerance = 0.1
            defer {
                heartbeat.invalidate()
                notifications.removeObserver(subscription)
            }
            emitCodexActivity()
            RunLoop.main.run()
        case "--check-composer-window":
            guard arguments.count == 2, let pid = pid_t(arguments[1]) else { exit(2) }
            try checkComposerWindow(pid: pid)
        case "--observe-composer-layout":
            guard arguments.count == 2, let pid = pid_t(arguments[1]) else { exit(2) }
            try observeComposerLayout(pid: pid, home: fixtureHome())
        case "--observe-installed-composer-layout":
            guard arguments.count == 2, let pid = pid_t(arguments[1]) else { exit(2) }
            try observeComposerLayout(pid: pid, home: FileManager.default.homeDirectoryForCurrentUser)
        case "--composer-relocation":
            guard arguments.count == 2, let pid = pid_t(arguments[1]) else { exit(2) }
            try checkComposerRelocation(pid: pid)
        case "--expect-no-status-window":
            guard let value = arguments.dropFirst().first, let pid = pid_t(value) else { exit(2) }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.8
            repeat {
                guard hasVisibleSetupWindow(pid: pid) == false else {
                    throw InstallFailure("无法确认后台启动没有打开状态窗。",
                                         "Could not confirm that the background launch stayed without a status window.")
                }
                Thread.sleep(forTimeInterval: 0.05)
            } while ProcessInfo.processInfo.systemUptime < deadline
            print("The background launch did not display a status window.")
        case "--expect-no-indicator-window":
            guard arguments.count == 2, let pid = pid_t(arguments[1]),
                  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]],
                  !windows.contains(where: {
                      $0[kCGWindowOwnerPID as String] as? pid_t == pid &&
                          ($0[kCGWindowAlpha as String] as? Double ?? 0) > 0 &&
                          (windowBounds($0).map { $0.width > 4 && $0.height > 4 } ?? false)
                  }) else {
                throw InstallFailure("无法确认暂停的测试组件没有显示窗口。",
                                     "Could not confirm that the paused test indicator has no on-screen window.")
            }
            print("WindowServer confirmed no visible window for the paused test indicator.")
        default:
            guard let argument = arguments.first, let pid = pid_t(argument) else { exit(2) }
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            while ProcessInfo.processInfo.systemUptime < deadline {
                if hasVisibleStatus(pid: pid) {
                    print("The on-screen status window shows both fixture quotas and optional Accessibility.")
                    return
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
            exit(1)
        }
    }

    private static func checkSourceRepair(pid: pid_t, stage: String, selection: String?) throws {
        let home = fixtureHome()
        let fixture = home.appendingPathComponent("Applications/Codex Quota Overlay.app").path
        try waitForSourceState("isolated application registered") {
            NSRunningApplication(processIdentifier: pid)?.bundleURL?.resolvingSymlinksInPath().path == fixture
        }
        func button(_ label: String) -> AXUIElement? {
            windowElements(pid: pid, titles: ["Indicator status"])
                .first { $0.label == label && $0.role == kAXButtonRole }?.element
        }
        switch stage {
        case "cancel", "reject", "accept":
            guard let selection else { exit(2) }
            let file = URL(fileURLWithPath: selection).resolvingSymlinksInPath()
            guard file.deletingLastPathComponent() == home.deletingLastPathComponent(),
                  file.lastPathComponent.hasPrefix("test-quota-cli-"),
                  FileManager.default.isExecutableFile(atPath: file.path) else { exit(2) }
            try waitForSourceState("Choose quota source button") {
                hasVisibleSetupWindow(pid: pid) == true && button("Choose quota source…") != nil
            }
            try pressSourceButton(button("Choose quota source…"))
            try waitForSourceState("open file dialog") {
                button("Verify and save") != nil && button("Cancel") != nil
            }
            func fileElement() -> AXUIElement? {
                windowElements(pid: pid, titles: ["Indicator status"]).first { $0.label == file.lastPathComponent }?.element
            }
            try waitForSourceState("replacement listed beside the old CLI") { fileElement() != nil }
            if stage == "cancel" {
                try pressSourceButton(button("Cancel"))
                try waitForSourceState("file dialog closed") {
                    button("Verify and save") == nil && button("Choose quota source…") != nil
                }
                print("The missing source opened its previous folder and Cancel returned to the recovery action.")
                return
            }
            try selectFixtureFile(fileElement())
            try waitForSourceState("Verify and save enabled") {
                button("Verify and save").map { attribute($0, kAXEnabledAttribute) as? Bool == true } == true
            }
            try pressSourceButton(button("Verify and save"))
            if stage == "reject" {
                try waitForSourceState("rejected source leaves the repair action available") {
                    let labels = Set(windowElements(pid: pid, titles: ["Indicator status"]).map(\.label))
                    return labels.contains { $0.hasPrefix("The new source could not read quota.") } &&
                        labels.contains("Choose quota source…")
                }
            }
        case "repaired":
            try waitForSourceState("repaired quota in status window") {
                guard hasVisibleSetupWindow(pid: pid) == true else { return false }
                let labels = Set(windowElements(pid: pid, titles: ["Indicator status"]).map(\.label))
                return ["Available", "0%", "64%"].allSatisfy(labels.contains) && !labels.contains("Choose quota source…")
            }
        default:
            exit(2)
        }
    }

    private static func pressSourceButton(_ button: AXUIElement?) throws {
        if let button {
            let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
            // Native file panels may outlast the AX response timeout. The caller
            // verifies the next UI state before issuing any additional action.
            if result == .success || result == .cannotComplete { return }
        }
        throw InstallFailure("无法操作隔离测试的文件选择窗口。", "Could not operate the isolated file picker.")
    }

    private static func selectFixtureFile(_ file: AXUIElement?) throws {
        var element = file
        for _ in 0..<5 {
            guard let candidate = element else { break }
            var writable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(candidate, kAXSelectedAttribute as CFString, &writable) == .success,
               writable.boolValue,
               AXUIElementSetAttributeValue(candidate, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                return
            }
            guard let parent = attribute(candidate, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = (parent as! AXUIElement)
        }
        throw InstallFailure("无法在隔离文件选择器中选中文件。", "Could not select the fixture file in the native picker.")
    }

    private static func checkDisplayPause(pid: pid_t, action: String) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier?.hasPrefix("com.wingsthy.quota-pause-test.") == true,
              app.bundleURL?.resolvingSymlinksInPath().path == fixture else { exit(2) }

        let status = "Indicator status"
        let settings = "Codex Quota Settings"
        let resume = "Resume composer indicator"

        func press(_ label: String, in dialog: String) throws {
            var button: AXUIElement?
            try waitForSourceState(label) {
                button = windowElements(pid: pid, titles: [dialog]).first {
                    $0.label == label && [kAXButtonRole, kAXRadioButtonRole].contains($0.role) &&
                        attribute($0.element, kAXEnabledAttribute) as? Bool == true
                }?.element
                return button != nil
            }
            try pressSourceButton(button)
        }

        let paused: Bool
        switch action {
        case "hour", "restart":
            try press("Settings…", in: status)
            try press("Advanced", in: settings)
            try press(action == "hour" ? "Pause the composer for one hour" : "Pause until restart", in: settings)
            paused = true
        case "resume":
            try press(resume, in: status)
            paused = false
        case "active", "expires", "paused":
            paused = action == "paused"
        default: exit(2)
        }
        try waitForSourceState(paused ? "paused status and both quotas" : "resumed status and both quotas",
                               timeout: action == "expires" ? 11 : 4) {
            let labels = Set(windowElements(pid: pid, titles: [status]).map(\.label))
            return ["82%", "64%"].allSatisfy(labels.contains) && labels.contains(resume) == paused &&
                (paused ? labels.contains("Paused") : labels.contains("Needs permission"))
        }
    }

    private static func checkHistoryWindow(pid: pid_t, action: String) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier?.hasPrefix("com.wingsthy.quota-history-test.") == true,
              app.bundleURL?.resolvingSymlinksInPath().path == fixture else { exit(2) }

        let status = "Indicator status", settings = "Codex Quota Settings"
        let historyToggle = "Record quota history on this Mac"
        func press(_ label: String, in titles: [String], roles: [String] = [kAXButtonRole]) throws {
            var button: AXUIElement?
            try waitForSourceState(label) {
                button = windowElements(pid: pid, titles: titles).first { $0.label == label && roles.contains($0.role) }?.element
                return button != nil
            }
            try pressSourceButton(button)
        }
        switch action {
        case "enable":
            try waitForSourceState("history not shown initially") {
                let labels = Set(windowElements(pid: pid, titles: [status]).map(\.label))
                return labels.contains("82%") && !labels.contains("Quota history")
            }
            try press("Settings…", in: [status])
            try press("Quota", in: [settings], roles: [kAXButtonRole, kAXRadioButtonRole])
            try press(historyToggle, in: [settings], roles: [kAXCheckBoxRole])
            try waitForSourceState("waiting for identity") {
                windowElements(pid: pid, titles: [settings]).contains { $0.label == "Waiting for the selected CLI to confirm the user and workspace." }
            }
        case "first-trend", "switched-trend", "unverified-trend":
            func displayed() -> Bool {
                let labels = Set(windowElements(pid: pid, titles: [status]).map(\.label))
                switch action {
                case "first-trend": return labels.contains("This period: 18% used")
                case "switched-trend": return labels.contains("This period: 43% used") && !labels.contains("This period: 18% used")
                default:
                    return labels.contains("50%") && labels.contains("Waiting for verified observations in this period.") &&
                        !labels.contains { $0.hasPrefix("This period: ") }
                }
            }
            if !displayed() {
                try waitForSourceState("history disclosure") {
                    windowElements(pid: pid, titles: [status]).contains { $0.label == "Quota history" }
                }
                var opened: [AXUIElement] = []
                for node in windowElements(pid: pid, titles: [status]) where node.label == "Quota history" &&
                    [kAXDisclosureTriangleRole, kAXButtonRole].contains(node.role) {
                    if opened.contains(where: { CFEqual($0, node.element) }) { continue }
                    opened.append(node.element)
                    if attribute(node.element, kAXExpandedAttribute) as? Bool != true {
                        try pressSourceButton(node.element)
                    }
                }
                try waitForSourceState("current account history", condition: displayed)
            }
        case "cancel-clear", "confirm-clear":
            try press("Clear quota history…", in: [settings])
            try press(action == "confirm-clear" ? "Clear history" : "Cancel", in: [settings, ""])
            if action == "confirm-clear" {
                try waitForSourceState("history cleared") {
                    windowElements(pid: pid, titles: [settings]).contains { $0.label == "Local history cleared." }
                }
            }
        case "disable":
            try press(historyToggle, in: [settings], roles: [kAXCheckBoxRole])
            try waitForSourceState("history hidden after disabling") {
                !windowElements(pid: pid, titles: [status]).contains { $0.label == "Quota history" }
            }
        default: exit(2)
        }
    }

    private static func checkPeriodMenu(pid: pid_t, restored: Bool) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard let process = NSRunningApplication(processIdentifier: pid),
              process.bundleIdentifier?.hasPrefix("com.wingsthy.quota-period-test.") == true,
              process.bundleURL?.resolvingSymlinksInPath().path == fixture else { exit(2) }
        let app = AXUIElementCreateApplication(pid)
        let status = "Indicator status", settings = "Codex Quota Settings"

        func child(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }

        func control(_ label: String, in title: String, roles: [String]) -> AXUIElement? {
            windowElements(pid: pid, titles: [title]).first { $0.label == label && roles.contains($0.role) }?.element
        }

        func press(_ label: String, in title: String, roles: [String]) throws {
            try waitForSourceState(label) { control(label, in: title, roles: roles) != nil }
            try pressSourceButton(control(label, in: title, roles: roles))
        }

        func menuTitle() -> String? {
            guard let menuBar = child(attribute(app, kAXExtrasMenuBarAttribute)),
                  let items = attribute(menuBar, kAXChildrenAttribute) as? [AXUIElement], items.count == 1,
                  let item = items.first, let title = attribute(item, kAXTitleAttribute) as? String else { return nil }
            return title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        func overviewHasBoth() -> Bool {
            let labels = Set(windowElements(pid: pid, titles: [status]).map(\.label))
            return ["5-hour quota", "Weekly quota", "82%", "64%"].allSatisfy(labels.contains)
        }

        let dualTitle = "82% / 64%"
        if restored {
            try waitForSourceState("menu bar restored with both periods") { menuTitle() == dualTitle && overviewHasBoth() }
            return
        }
        try waitForSourceState("initial menu bar quota") { menuTitle() == "82%" }
        try press("Settings…", in: status, roles: [kAXButtonRole])
        try press("Quota", in: settings, roles: [kAXButtonRole, kAXRadioButtonRole])
        let pickerRoles = [kAXPopUpButtonRole, kAXMenuButtonRole, kAXButtonRole]
        var selectedOption = "Default period"
        for (option, expected) in [("Prefer weekly quota", "64%"), ("Prefer 5-hour quota", "82%"),
                                   ("Lowest remaining percentage", "64%"), ("Default period", "82%"),
                                   ("Both periods", dualTitle)] {
            var picker: AXUIElement?
            try waitForSourceState("native quota picker") {
                picker = control("Visible quota", in: settings, roles: pickerRoles) ??
                    control(selectedOption, in: settings, roles: pickerRoles)
                return picker != nil
            }
            try pressSourceButton(picker)
            try press(option, in: settings, roles: [kAXMenuItemRole])
            do { try waitForSourceState(option) { menuTitle() == expected } }
            catch {
                throw InstallFailure("菜单栏标题与选中的额度策略不一致。",
                                     "Menu bar title for \(option): expected \(expected), observed \(menuTitle() ?? "unavailable").")
            }
            guard overviewHasBoth() else {
                throw InstallFailure("切换菜单栏显示策略后，概览未保留两项额度。",
                                     "Changing the menu bar selection did not preserve both overview periods.")
            }
            selectedOption = option
        }
        print("All five menu bar policies showed the expected visible title and preserved both overview periods.")
    }

    private static func checkAlertPermission(pid: pid_t, enabled: Bool) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier?.hasPrefix("com.wingsthy.quota-alert-permission-test.") == true,
              app.bundleURL?.resolvingSymlinksInPath().path == fixture else { exit(2) }
        let status = "Indicator status", settings = "Codex Quota Settings"
        func press(_ label: String, in title: String) throws {
            var button: AXUIElement?
            try waitForSourceState(label) {
                button = windowElements(pid: pid, titles: [title]).first {
                    $0.label == label && [kAXButtonRole, kAXRadioButtonRole].contains($0.role)
                }?.element
                return button != nil
            }
            try pressSourceButton(button)
        }
        try waitForSourceState("both quotas with the current notification settings") { hasVisibleStatus(pid: pid) }
        try press("Settings…", in: status)
        try press("Quota", in: settings)
        try waitForSourceState(enabled ? "notification permission guidance" : "alerts off by default") {
            let controls = windowElements(pid: pid, titles: [settings])
            guard let toggle = controls.first(where: { $0.label == "Quota alerts" && $0.role == kAXCheckBoxRole }),
                  let value = attribute(toggle.element, kAXValueAttribute) as? NSNumber, value.boolValue == enabled else { return false }
            let labels = Set(controls.map(\.label))
            let guidance = "Allow Codex Quota Overlay in System Settings → Notifications."
            if enabled {
                return [guidance, "30%", "10%", "5%", "0%", "Notify when a new period starts"].allSatisfy(labels.contains)
            }
            return !labels.contains(guidance) && !labels.contains("Notify when a new period starts")
        }
        print(enabled ? "Alerts without system permission showed guidance and all choices while quota remained available."
                      : "The fresh profile showed alerts disabled and both quotas available.")
    }

    private static func waitForSourceState(_ stage: String, timeout: TimeInterval = 4, condition: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.07)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw InstallFailure("额度来源测试未到达预期状态。", "Could not confirm quota source stage: \(stage).")
    }

    private static func checkDiagnosticsPreview(pid: pid_t, version: String, language: QuotaLanguage) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard NSRunningApplication(processIdentifier: pid)?.bundleURL?.resolvingSymlinksInPath().path == fixture else { exit(2) }
        let t = language.text
        let status = t("圆环显示状态", "Indicator status"), settings = t("额度偏好设置", "Codex Quota Settings")
        let preview = t("导出脱敏诊断", "Export sanitized diagnostics")
        let openSave = t("保存 TXT…", "Save TXT…")
        func control(_ label: String, in title: String) -> AXUIElement? {
            windowElements(pid: pid, titles: [title]).first {
                $0.label == label && [kAXButtonRole, kAXRadioButtonRole].contains($0.role)
            }?.element
        }
        func wait(_ stage: String, timeout: TimeInterval = 4, until ready: () throws -> Bool) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            repeat {
                if try ready() { return }
                Thread.sleep(forTimeInterval: 0.1)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw InstallFailure("隔离界面测试未到达预期状态。", "Diagnostics test did not reach: \(stage).")
        }
        func press(_ label: String, in title: String) throws {
            try wait(label) { control(label, in: title) != nil }
            guard let button = control(label, in: title) else { exit(2) }
            let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
            guard result == .success || result == .cannotComplete else {
                throw InstallFailure("无法操作隔离诊断界面。", "Could not press \(label) in the isolated diagnostics test (\(result.rawValue)).")
            }
        }
        func saveEnabled() -> Bool? {
            control(openSave, in: preview).flatMap { attribute($0, kAXEnabledAttribute) as? Bool }
        }
        try press(t("偏好设置…", "Settings…"), in: status)
        for (page, label) in [(t("额度", "Quota"), t("常驻额度", "Visible quota")),
                              (t("外观", "Appearance"), t("字号、颜色与预览…", "Font, colors, and preview…")),
                              (t("关于", "About"), t("检查更新", "Check for updates")),
                              (t("通用", "General"), t("显示方式", "Show quota in")),
                              (t("高级", "Advanced"), t("导出脱敏诊断…", "Export sanitized diagnostics…"))] {
            try press(page, in: settings)
            try wait("\(page) page content") {
                windowElements(pid: pid, titles: [settings]).contains { $0.label == label }
            }
        }
        try press(t("导出脱敏诊断…", "Export sanitized diagnostics…"), in: settings)
        try wait("save disabled before generating") { saveEnabled() == false }

        let marker = UUID().uuidString
        let timing = "9\(Int.random(in: 100_000...999_999)).321"
        let log = Logger(subsystem: "com.wingsthy.codex.quotaoverlay", category: "quota-preview-fixture")
        let event = #"{"type":"quota-overlay-event","event":"lookup-slow","cpu_ms":"\#(timing)","path":"\#(marker)","account":"\#(marker)"}"#
        log.notice("\(event, privacy: .public)")
        log.notice("Raw debug: \(marker, privacy: .public)")
        try press(t("生成预览", "Generate preview"), in: preview)
        try wait("version and sanitized event shown with saving enabled", timeout: 35) {
            let labels = windowElements(pid: pid, titles: [preview]).map(\.label)
            guard !labels.contains(where: { $0.contains(marker) }) else {
                throw InstallFailure("诊断预览包含测试隐私字段。", "The diagnostics preview included the private fixture marker.")
            }
            if labels.contains(t("无法生成诊断预览，请稍后重试。", "Could not generate a preview. Try again later.")) {
                throw InstallFailure("生成隔离诊断预览失败。", "The isolated window reported a preview generation failure.")
            }
            return saveEnabled() == true && labels.contains {
                $0.contains("Codex Quota Overlay \(version)") && $0.contains("\(timing) ms")
                    && $0.contains(t("脱敏诊断", "Sanitized diagnostics"))
            }
        }

        try press(openSave, in: preview)
        try wait("native save dialog") { control("Cancel", in: preview) != nil || control("取消", in: preview) != nil }
        let cancel = control("Cancel", in: preview) != nil ? "Cancel" : "取消"
        try press(cancel, in: preview)
        try wait("save dialog dismissed and report retained") {
            control(cancel, in: preview) == nil && saveEnabled() == true
        }
        print("\(language.rawValue): verified all settings pages, sanitized preview, and retained report after cancelling the save dialog.")
    }

    private static func checkComposerWindow(pid: pid_t) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard NSRunningApplication(processIdentifier: pid)?.bundleURL?.resolvingSymlinksInPath().path == fixture,
              let codex = NSWorkspace.shared.frontmostApplication, codex.bundleIdentifier == "com.openai.codex",
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { exit(2) }
        for (index, window) in windows.enumerated() {
            guard window[kCGWindowOwnerPID as String] as? Int32 == pid,
                  (window[kCGWindowAlpha as String] as? Double ?? 0) > 0, let indicator = windowBounds(window),
                  (20...500).contains(indicator.width), (10...80).contains(indicator.height) else { continue }
            let hostVisible = windows.dropFirst(index + 1).contains {
                $0[kCGWindowOwnerPID as String] as? Int32 == codex.processIdentifier &&
                    $0[kCGWindowLayer as String] as? Int == 0 && windowBounds($0)?.contains(indicator) == true
            }
            if hostVisible {
                print("WindowServer lists the signed fixture's indicator above and inside the foreground Codex window.")
                func ownerClass(_ item: [String: Any]) -> String {
                    guard let owner = item[kCGWindowOwnerPID as String] as? pid_t else { return "unknown" }
                    if owner == pid { return "candidate" }
                    if owner == codex.processIdentifier { return "codex" }
                    if NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == "com.wingsthy.codex.quotaoverlay" {
                        return "another-indicator"
                    }
                    return "another-window"
                }
                let blockers = windows.prefix(index).filter { overlaps($0, indicator) }
                let classes = blockers.prefix(8).map { blocker in
                    let layer = blocker[kCGWindowLayer as String] as? Int ?? 0
                    let covers = windowBounds(blocker)?.contains(indicator) == true
                    return "\(ownerClass(blocker)):layer=\(layer),covers=\(covers)"
                }
                print("Windows above the indicator intersecting it: \(blockers.count) [\(classes.joined(separator: "; "))].")
                let number = window[kCGWindowNumber as String] as? Int
                let hits = topmostWindowHits(in: indicator)
                if let top = NSScreen.screens.first?.frame.maxY {
                    let appKitFrame = CGRect(x: indicator.minX, y: top - indicator.maxY, width: indicator.width, height: indicator.height)
                    let displayContains = NSScreen.screens.contains { $0.frame.contains(appKitFrame) }
                    let usableContains = NSScreen.screens.contains { $0.visibleFrame.contains(appKitFrame) }
                    print("Display bounds contain the indicator: \(displayContains). Usable desktop bounds contain it: \(usableContains).")
                    let owners = hits.map { hit -> String in
                        if hit == number { return "candidate" }
                        guard hit > 0 else { return "no-hit" }
                        guard let item = windows.first(where: { $0[kCGWindowNumber as String] as? Int == hit }) else { return "unlisted" }
                        return ownerClass(item)
                    }
                    print("Topmost hits at the signed indicator's three sample points: \(owners.joined(separator: ", ")).")
                }
                if isDisplayShield(blockers, covering: indicator) { throw DisplayBlocked.shielded }
                if !blockers.isEmpty { throw DisplayBlocked.overlap }
                guard let number, hits.count == 3, hits.allSatisfy({ $0 == number }) else { throw DisplayBlocked.hitUnconfirmed }
                return
            }
        }
        throw InstallFailure("系统窗口列表未确认候选版圆环可见。", "WindowServer did not confirm the candidate indicator inside the foreground Codex window.")
    }

    private static func emitCodexActivity() {
        let active = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex"
        let now = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
        FileHandle.standardOutput.write(Data("[\(now),\(active)]\n".utf8))
    }

    private static func observeComposerLayout(pid: pid_t, home: URL) throws {
        let installed = home.appendingPathComponent("Applications/Codex Quota Overlay.app").resolvingSymlinksInPath()
        guard let candidate = NSRunningApplication(processIdentifier: pid),
              candidate.bundleIdentifier == UserInstallation.label,
              candidate.bundleURL?.resolvingSymlinksInPath().path == installed.path,
              let host = NSWorkspace.shared.frontmostApplication, host.bundleIdentifier == "com.openai.codex" else { exit(2) }
        let start = ProcessInfo.processInfo.systemUptime
        let timeOrigin = Date().timeIntervalSince1970
        var originalRight: CGFloat?
        var lastExposedSlot: (hostNumber: Int, hostFrame: CGRect, indicator: CGRect)?
        var firstSample = true
        while !candidate.isTerminated {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            guard elapsed < 100 else { return }
            let active = NSWorkspace.shared.frontmostApplication?.processIdentifier == host.processIdentifier
            var sample: [String: Any] = ["time": elapsed, "active": active]
            if firstSample {
                sample["timeOrigin"] = timeOrigin
                firstSample = false
            }
            if !active { lastExposedSlot = nil }
            if active, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]], let hostIndex = windows.firstIndex(where: {
                    $0[kCGWindowOwnerPID as String] as? pid_t == host.processIdentifier && $0[kCGWindowLayer as String] as? Int == 0
                }), let frame = windowBounds(windows[hostIndex]) {
                sample["width"] = Int(frame.width.rounded())
                sample["height"] = Int(frame.height.rounded())
                let hostNumber = windows[hostIndex][kCGWindowNumber as String] as? Int
                sample["hostWindow"] = hostNumber
                let indicatorIndex = windows.prefix(hostIndex).firstIndex {
                    $0[kCGWindowOwnerPID as String] as? pid_t == pid && ($0[kCGWindowAlpha as String] as? Double ?? 0) > 0
                        && windowBounds($0).map { (20...500).contains($0.width) && (10...80).contains($0.height) && frame.contains($0) } == true
                }
                let indicator = indicatorIndex.flatMap { windowBounds(windows[$0]) }
                if let indicatorIndex, let indicator {
                    let number = windows[indicatorIndex][kCGWindowNumber as String] as? Int
                    if let blocker = exposureBlocker(above: windows.prefix(indicatorIndex), region: indicator, expected: number) {
                        sample["exposureUnconfirmed"] = true
                        sample["exposureBlocker"] = blocker.rawValue
                        lastExposedSlot = nil
                    } else {
                        if originalRight == nil { originalRight = indicator.maxX }
                        sample["deltaX"] = Int((indicator.maxX - (originalRight ?? indicator.maxX)).rounded())
                        lastExposedSlot = hostNumber.map { ($0, frame, indicator) }
                    }
                } else if let slot = lastExposedSlot, slot.hostNumber == hostNumber, slot.hostFrame == frame {
                    // This confirms exposure of the former strip region, not the location of the live anchor.
                    if let blocker = exposureBlocker(above: windows.prefix(hostIndex), region: slot.indicator, expected: hostNumber) {
                        sample["exposureUnconfirmed"] = true
                        sample["exposureBlocker"] = blocker.rawValue
                        lastExposedSlot = nil
                    }
                } else {
                    sample["exposureUnconfirmed"] = true
                    sample["exposureBlocker"] = isDisplayShield(windows.prefix(hostIndex), covering: frame)
                        ? DisplayBlocked.shielded.rawValue : "unknown-slot"
                    lastExposedSlot = nil
                }
            } else {
                lastExposedSlot = nil
            }
            sample["sampleUptime"] = ProcessInfo.processInfo.systemUptime
            var data = try JSONSerialization.data(withJSONObject: sample, options: [.sortedKeys])
            data.append(10)
            FileHandle.standardOutput.write(data)
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private static func checkComposerRelocation(pid: pid_t) throws {
        try checkComposerWindow(pid: pid)
        func statusElements() -> [(element: AXUIElement, role: String, label: String)] {
            windowElements(pid: pid, titles: ["Indicator status"])
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        var button: AXUIElement?
        repeat {
            button = statusElements().first { $0.role == kAXButtonRole && $0.label == "Locate composer" }?.element
            if button != nil { break }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        guard let button, AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
            throw InstallFailure("无法在显示状态中点击重新定位。", "Could not start relocation from the isolated status window.")
        }

        // Press the captured control in a burst without waiting on any operation
        // or discovering a new button after a previous operation completed.
        var delivered = 1
        for _ in 0..<7 {
            if AXUIElementPerformAction(button, kAXPressAction as CFString) == .success { delivered += 1 }
        }
        let completion = ProcessInfo.processInfo.systemUptime + 3
        repeat {
            let labels = Set(statusElements().map(\.label))
            if labels.contains("Found the main composer."), labels.contains("Locate composer") {
                try checkComposerWindow(pid: pid)
                print("Relocation reported success after 8 quick press attempts (\(delivered) delivered by Accessibility).")
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < completion
        throw InstallFailure("未确认重新定位结果。", "The isolated status window did not confirm successful relocation.")
    }

    private enum AfterReset: String { case refresh, transientError, automaticRecovery }

    private static func checkComposerReset(pid: pid_t, reset: TimeInterval?, following: AfterReset = .refresh) throws {
        // The window check verifies this is the isolated signed overlay over real Codex.
        try checkComposerWindow(pid: pid)
        let windows = [""]
        func isIndicator(_ role: String, _ label: String) -> Bool {
            role == kAXButtonRole && label.contains("Codex 5h") && label.contains("Codex 7d")
        }
        func composerLabel() -> String? {
            windowElements(pid: pid, titles: windows).first { isIndicator($0.role, $0.label) }?.label
        }
        func overviewLabels() -> Set<String> {
            Set(windowElements(pid: pid, titles: windows).map(\.label))
        }
        func openOverview() throws {
            guard let indicator = windowElements(pid: pid, titles: windows).first(where: { isIndicator($0.role, $0.label) }),
                  AXUIElementPerformAction(indicator.element, kAXPressAction as CFString) == .success else {
                throw InstallFailure("无法打开候选版圆环的额度概览。", "Could not open the isolated composer's quota overview.")
            }
        }
        func resetIsShown() -> Bool {
            guard let ring = composerLabel(), ring.contains("Codex 5h Awaiting update"),
                  ring.contains("Codex 7d 64%"), !ring.contains("18%") else { return false }
            let overview = overviewLabels()
            return ["Quota remaining", "5-hour quota", "Weekly quota", "64%", "Awaiting update"].allSatisfy(overview.contains)
                && !overview.contains("18%")
        }

        guard let reset else {
            if following != .automaticRecovery {
                let refresh = windowElements(pid: pid, titles: windows).first { $0.role == kAXButtonRole && $0.label == "Refresh quota" }
                guard resetIsShown(), let refresh,
                      AXUIElementPerformAction(refresh.element, kAXPressAction as CFString) == .success else {
                    throw InstallFailure("重置后无法从额度概览刷新。", "Could not refresh from the anchored overview after the reset.")
                }
            } else if !overviewLabels().contains("Quota remaining") {
                try openOverview()
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            repeat {
                let overview = overviewLabels()
                if following == .transientError {
                    if resetIsShown(), composerLabel()?.contains("Last quota reading. Retrying.") == true,
                       overview.contains("Using last reading"), overview.contains(where: { $0.hasPrefix("Last successful read ") }),
                       overview.contains(where: { $0.hasPrefix("Next retry around ") }) {
                        print("After a transient 503, the overview and composer kept the valid weekly quota, skipped the expired one, and showed cache and retry status.")
                        return
                    }
                } else if let ring = composerLabel(), ring.contains("Codex 5h 0%"), ring.contains("Codex 7d 64%"),
                   ["Quota remaining", "5-hour quota", "Weekly quota", "0%", "64%"].allSatisfy(overview.contains),
                   !overview.contains("18%"), !overview.contains("Awaiting update"), !overview.contains("Using last reading") {
                    try checkComposerWindow(pid: pid)
                    print("The new reading showed the new period's real 0% and the unexpired weekly 64% in both views.")
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw InstallFailure("重置后的读取状态未达到预期。", "The composer and its overview did not reach the expected \(following.rawValue) state.")
        }

        let wait = reset - Date().timeIntervalSince1970 - 1.5
        if wait > 0 { Thread.sleep(forTimeInterval: min(wait, 15)) }
        try openOverview()
        let required = ["Quota remaining", "5-hour quota", "Weekly quota", "18%", "64%"]
        repeat {
            let before = overviewLabels()
            if let ring = composerLabel(), ring.contains("Codex 5h 18%"), ring.contains("Codex 7d 64%"),
               required.allSatisfy(before.contains), Date().timeIntervalSince1970 < reset {
                break
            }
            if Date().timeIntervalSince1970 >= reset {
                let missing = required.filter { !before.contains($0) }.joined(separator: ", ")
                throw InstallFailure("重置前未见两处显示的有效额度。", "The composer and overview did not show both periods before reset. Missing overview fields: \(missing).")
            }
            Thread.sleep(forTimeInterval: 0.03)
        } while true
        repeat {
            if Date().timeIntervalSince1970 >= reset && resetIsShown() {
                let elapsed = Date().timeIntervalSince1970 - reset
                guard elapsed <= 1 else { break }
                Thread.sleep(forTimeInterval: 1 - elapsed)
                guard resetIsShown() else { break }
                try checkComposerWindow(pid: pid)
                print("The composer label and its anchored overview hid only the expired 5-hour percentage after \(Int(elapsed * 1000)) ms, and both retained 64% at reset + 1s.")
                return
            }
            Thread.sleep(forTimeInterval: 0.03)
        } while Date().timeIntervalSince1970 < reset + 1
        throw InstallFailure("周期过期后界面没有及时一致更新。", "The composer label and its overview did not both expire only the 5-hour quota within one second.")
    }

    private static func checkQuotaLifecycle(pid: pid_t, stage: String, argument: String?) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard NSRunningApplication(processIdentifier: pid)?.bundleURL?.resolvingSymlinksInPath().path == fixture else { exit(2) }
        let reset = argument.flatMap(Double.init)
        let updatedPrefix = "Updated "
        func statusLabels(requireVisible: Bool = true) -> Set<String> {
            guard !requireVisible || hasVisibleSetupWindow(pid: pid) == true else { return [] }
            return Set(windowElements(pid: pid, titles: ["Indicator status"]).map(\.label))
        }
        func expired(_ labels: Set<String>) -> Bool {
            ["5-hour quota", "Weekly quota", "64%", "Awaiting update"].allSatisfy(labels.contains) && !labels.contains("18%")
        }
        switch stage {
        case "reset":
            guard let reset, reset.isFinite else { exit(2) }
            let wait = reset - Date().timeIntervalSince1970 - 1
            if wait > 0 { Thread.sleep(forTimeInterval: min(wait, 15)) }
            let visible = hasVisibleSetupWindow(pid: pid)
            let before = visible == true ? statusLabels(requireVisible: false) : []
            let observedBefore = Date().timeIntervalSince1970
            let remainingMS = Int((reset - observedBefore) * 1_000)
            guard observedBefore < reset else {
                throw InstallFailure("重置前采样超时（剩余 \(remainingMS) 毫秒）。",
                                     "The pre-reset sample missed the deadline (\(remainingMS) ms remaining).")
            }
            guard visible == true else {
                let state = visible == nil ? "unavailable" : "no"
                throw InstallFailure("重置前未确认状态窗口可见（窗口列表状态：\(state)）。",
                                     "Before reset, the status window could not be confirmed on screen (visibility: \(state)).")
            }
            let expected = ["5-hour quota", "Weekly quota", "18%", "64%"]
            guard expected.allSatisfy(before.contains), !before.contains("Awaiting update"),
                  let footer = before.first(where: { $0.hasPrefix(updatedPrefix) }) else {
                let missing = expected.filter { !before.contains($0) }.joined(separator: ", ")
                let detail = "missing=[\(missing)], awaiting_update=\(before.contains("Awaiting update")), updated_footer=\(before.contains { $0.hasPrefix(updatedPrefix) })"
                throw InstallFailure("状态窗口可见，但重置前读数不符合预期（\(detail)）。",
                                     "The visible status window disagreed with the pre-reset readings (\(detail)).")
            }
            repeat {
                let labels = statusLabels()
                let now = Date().timeIntervalSince1970
                if now >= reset, now <= reset + 1, expired(labels) {
                    let visibleDelay = Int((now - reset) * 1000)
                    let afterBoundary = reset + 1 - Date().timeIntervalSince1970
                    if afterBoundary > 0 { Thread.sleep(forTimeInterval: afterBoundary) }
                    guard expired(statusLabels()) else {
                        throw InstallFailure("重置后一秒的窗口重新出现旧额度或丢失有效周额度。",
                                             "One second after reset, the old reading resurfaced or the valid weekly quota disappeared.")
                    }
                    print("The 5-hour reading expired on screen in \(visibleDelay) ms and stayed expired one second later. Weekly quota stayed at 64%.")
                    print("Initial footer time: \(footer.dropFirst(updatedPrefix.count))")
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            } while Date().timeIntervalSince1970 < reset + 1
        case "refresh", "refresh-burst":
            try pressQuotaRefresh(pid: pid, attempts: stage == "refresh-burst" ? 20 : 1)
            return
        case "account-cleared":
            guard let switchedAt = reset, switchedAt.isFinite else { exit(2) }
            try waitForSourceState("old quota removed after login link switch", timeout: 1.2) {
                let labels = statusLabels()
                return labels.contains("Waiting for account sync") && !labels.contains("82%") && !labels.contains("64%")
            }
            let elapsed = Date().timeIntervalSince1970 - switchedAt
            guard elapsed >= 0 && elapsed < 1.5 else {
                throw InstallFailure("切换登录目录后，旧额度未及时清除。", "The old readings were not cleared within 1.5 seconds of the login switch.")
            }
            print("The status window cleared both readings and displayed the account-sync state in \(Int(elapsed * 1_000)) ms.")
            return
        case "account-replaced":
            try waitForSourceState("the new profile's independent quotas") {
                let labels = statusLabels()
                return ["23%", "42%", "Available"].allSatisfy(labels.contains) && !labels.contains("Waiting for account sync")
            }
            print("The status window displayed only the new profile's 23% and 42% readings.")
            return
        case "budget-daily":
            try waitForSourceState("30% spread across 72 hours") {
                let labels = statusLabels()
                return ["82%", "30%", "Daily budget: 10% of the weekly quota"].allSatisfy(labels.contains)
            }
            return
        case "budget-boundary":
            guard let reset, reset.isFinite else { exit(2) }
            try waitForSourceState("daily budget before the 24-hour boundary") {
                Date().timeIntervalSince1970 < reset &&
                    statusLabels().contains("Daily budget: 29.9% of the weekly quota")
            }
            let delay = reset - Date().timeIntervalSince1970
            if delay > 0 { Thread.sleep(forTimeInterval: min(7, delay)) }
            try waitForSourceState("rest-of-cycle budget after the 24-hour boundary", timeout: 2.2) {
                let labels = statusLabels()
                return labels.contains("30% available for the rest of this cycle") &&
                    !labels.contains { $0.hasPrefix("Daily budget:") }
            }
            let elapsed = Int((Date().timeIntervalSince1970 - reset) * 1_000)
            print("The displayed budget switched \(elapsed) ms after crossing the 24-hour boundary.")
            return
        case "budget-cached":
            try waitForSourceState("cached quota and hidden budget") {
                let labels = statusLabels()
                return ["82%", "30%", "Using last reading"].allSatisfy(labels.contains) &&
                    !labels.contains { $0.hasPrefix("Daily budget:") || $0.hasSuffix("available for the rest of this cycle") }
            }
            return
        case "cached", "renewed":
            guard let argument, !argument.isEmpty else { exit(2) }
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            repeat {
                let labels = statusLabels()
                if stage == "cached", expired(labels), labels.contains("Using last reading"),
                   labels.contains("Last successful read \(argument)") {
                    print("The status window kept the weekly quota and the exact original last-success time after a temporary error.")
                    return
                }
                if stage == "renewed", ["5-hour quota", "Weekly quota", "0%", "64%", "Available"].allSatisfy(labels.contains),
                   !labels.contains("Awaiting update"), !labels.contains("Using last reading"),
                   labels.contains(where: { $0.hasPrefix(updatedPrefix) && $0 != updatedPrefix + argument }) {
                    print("The next valid snapshot restored the 5-hour period and showed its real 0% reading.")
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            } while ProcessInfo.processInfo.systemUptime < deadline
        case "unknown-period":
            try waitForSourceState("unknown 5-hour percentage") {
                let labels = statusLabels()
                return ["5-hour quota", "Weekly quota", "64%", "Remaining quota unknown", "Available"].allSatisfy(labels.contains)
                    && !labels.contains("0%") && !labels.contains("Using last reading")
            }
            print("A later snapshot with a missing 5-hour percentage showed unknown while retaining the valid weekly quota.")
            return
        case "cooldown", "limited", "deferred", "recovered", "refreshed":
            let expected: [String]
            switch stage {
            case "cooldown": expected = ["Try again shortly", "82%", "64%"]
            case "limited": expected = ["The quota service is rate limiting requests. It will retry later.",
                                        "Using last reading", "82%", "64%"]
            case "deferred": expected = ["Waiting to retry", "Using last reading", "82%", "64%"]
            case "recovered": expected = ["Available", "81%", "64%"]
            default: expected = ["Refreshed", "Available", "80%", "64%"]
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            repeat {
                if expected.allSatisfy(statusLabels().contains) { return }
                Thread.sleep(forTimeInterval: 0.05)
            } while ProcessInfo.processInfo.systemUptime < deadline
        default: exit(2)
        }
        throw InstallFailure("未观察到预期的额度界面状态。", "Could not confirm quota lifecycle stage: \(stage).")
    }

    private static func pressQuotaRefresh(pid: pid_t, attempts: Int) throws {
        var sent = 0
        var disabled = 0
        for _ in 0..<attempts {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.2
            repeat {
                // SwiftUI replaces the accessible button when its refresh icon changes.
                let elements = windowElements(pid: pid, titles: ["Indicator status"])
                if let button = elements.first(where: { $0.label == "Refresh quota" && $0.role == kAXButtonRole }) {
                    if attribute(button.element, kAXEnabledAttribute) as? Bool == false {
                        disabled += 1
                        break
                    }
                    let result = AXUIElementPerformAction(button.element, kAXPressAction as CFString)
                    if result == .success {
                        sent += 1
                        break
                    }
                    if result != .invalidUIElement { break }
                }
                Thread.sleep(forTimeInterval: 0.02)
            } while ProcessInfo.processInfo.systemUptime < deadline
            if attempts > 1 { Thread.sleep(forTimeInterval: 0.03) }
        }
        guard sent > 0, sent + disabled == attempts else {
            throw InstallFailure("未完成计划的刷新操作。", "Refresh attempts: \(attempts), delivered: \(sent), disabled: \(disabled).")
        }
        if attempts > 1 { print("Refresh button: \(attempts) attempts, \(sent) delivered, \(disabled) blocked while disabled.") }
    }

    private static func selectFirstRunMenuBar(pid: pid_t) throws {
        let fixture = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").path
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier?.hasPrefix("com.wingsthy.quota-first-run-test.") == true,
              app.bundleURL?.resolvingSymlinksInPath().path == fixture else { exit(2) }
        let modes = ["Composer only", "Menu bar only", "Composer and menu bar"]
        let permissionPane = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ?
            "Device Control and Data Access" : "Accessibility"
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            let elements = windowElements(pid: pid, titles: ["Indicator status"])
            let labels = Set(elements.map(\.label))
            let choices = elements.filter { $0.role == kAXButtonRole || $0.role == kAXRadioButtonRole }
            let choiceLabels = Set(choices.map(\.label))
            if hasVisibleSetupWindow(pid: pid) == true,
               modes.allSatisfy(choiceLabels.contains),
               ["Needs permission", "Enable Accessibility…", "Open System Settings…", "82%", "64%"].allSatisfy(labels.contains),
               labels.contains(where: { $0.contains("Privacy & Security → \(permissionPane)") }),
               let menuBar = choices.first(where: { $0.label == "Menu bar only" }) {
                guard AXUIElementPerformAction(menuBar.element, kAXPressAction as CFString) == .success else {
                    throw InstallFailure("无法选择仅菜单栏。", "Could not select the first-run menu bar option.")
                }
                print("First-run showed all three modes, both quotas, and both authorization actions for \(permissionPane). Selected menu bar only.")
                return
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        throw InstallFailure("首次启动未显示完整的显示方式和授权提示。",
                             "The first-run window did not show the mode choices, quota, and Accessibility action.")
    }

    private static func checkInstaller(pid: pid_t, executable: String, expecting: String) throws {
        _ = fixtureHome()
        let expectedURL = URL(fileURLWithPath: executable).resolvingSymlinksInPath()
        let languages = [QuotaLanguage.chinese, .english]
        let titles = ["安装 Codex 额度圆环", "Install Codex Quota Overlay"]
        let preflight = expecting.hasPrefix("preflight-")
        let buttons = preflight ? ["检查登录", "Check sign-in"] : ["检查并安装", "Check and install"]
        let messages: [String]
        switch expecting {
        case "ready", "press", "preflight-press": messages = []
        case "busy": messages = languages.map { QuotaInstallLock.Failure.busy.message(in: $0) }
        case "signed-out", "preflight-signed-out": messages = languages.map { CodexPreflight.Failure.signedOut.message(in: $0) }
        case "preflight-invalid-path": messages = languages.map { CodexPreflight.Failure.invalidPath.message(in: $0) }
        case "preflight-api-key": messages = languages.map { CodexPreflight.Failure.apiKey.message(in: $0) }
        case "preflight-timeout": messages = languages.map { CodexPreflight.Failure.timeout.message(in: $0) }
        case "preflight-signed-in": messages = ["ChatGPT 已登录", "Signed in with ChatGPT"]
        default: exit(2)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + (expecting == "preflight-timeout" ? 8 : 3)
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let app = NSRunningApplication(processIdentifier: pid),
               app.executableURL?.resolvingSymlinksInPath().path == expectedURL.path,
               hasVisibleSetupWindow(pid: pid) == true {
                let elements = windowElements(pid: pid, titles: titles)
                let action = elements.first(where: { element in
                    element.role == kAXButtonRole && buttons.contains(element.label) &&
                        attribute(element.element, kAXEnabledAttribute) as? Bool == true
                })
                if messages.isEmpty, let action {
                    if expecting == "ready" || AXUIElementPerformAction(action.element, kAXPressAction as CFString) == .success { return }
                    break
                }
                if (!preflight || action != nil),
                   elements.contains(where: { element in messages.contains(where: { element.label.contains($0) }) }) { return }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw InstallFailure("未观察到预期的安装器状态。", "Could not confirm installer window state: \(expecting).")
    }

    private static func launchFromFinder(cli: String, arguments: [String]) throws {
        let home = fixtureHome()
        let fixture = home.deletingLastPathComponent().appendingPathComponent("fixture-codex")
        guard URL(fileURLWithPath: cli).resolvingSymlinksInPath().path == fixture.path,
              FileManager.default.isExecutableFile(atPath: fixture.path) else { exit(2) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = arguments
        var environment = ProcessInfo.processInfo.environment.filter { ["HOME", "CFFIXED_USER_HOME", "TMPDIR", "PATH"].contains($0.key) }
        environment["CODEX_QUOTA_CODEX"] = fixture.path
        environment["CODEX_QUOTA_SOURCE"] = "custom"
        environment["CODEX_HOME"] = ""
        configuration.environment = environment
        let app = fixtureHome().appendingPathComponent("Applications/Codex Quota Overlay.app").resolvingSymlinksInPath()
        var opened: NSRunningApplication?
        var launchError: Error?
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { application, error in
            DispatchQueue.main.async {
                opened = application
                launchError = error
            }
        }
        let startupDeadline = Date().addingTimeInterval(8)
        while opened == nil, launchError == nil, Date() < startupDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        if let launchError { throw launchError }
        guard let opened, opened.bundleURL?.resolvingSymlinksInPath().path == app.path else {
            throw InstallFailure("无法启动指定的隔离应用。", "Launch Services did not open the designated fixture.")
        }
        defer {
            opened.terminate()
            let deadline = Date().addingTimeInterval(3)
            while !opened.isTerminated, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            if !opened.isTerminated { opened.forceTerminate() }
        }
        let deadline = Date().addingTimeInterval(8)
        while !opened.isTerminated, Date() < deadline {
            if hasVisibleStatus(pid: opened.processIdentifier) {
                print("Launch Services cold start showed the status window and both fixture quotas.")
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        throw InstallFailure("从访达方式打开后未出现额度状态窗口。",
                             "The cold launch did not show the status window with the fixture quotas.")
    }

    private static func fixtureHome() -> URL {
        let environment = ProcessInfo.processInfo.environment
        guard let fixed = environment["CFFIXED_USER_HOME"], let expected = environment["HOME"], fixed == expected else { exit(2) }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let resolved = home.resolvingSymlinksInPath()
        guard resolved.path == URL(fileURLWithPath: expected).resolvingSymlinksInPath().path,
              resolved.lastPathComponent == "home",
              resolved.deletingLastPathComponent().lastPathComponent.hasPrefix("quota-installed-startup-") else { exit(2) }
        return home
    }
}
