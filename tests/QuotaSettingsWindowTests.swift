import AppKit

@main
struct QuotaSettingsWindowTests {
    // Restrict AX to this disposable test process.
    private static func hasHistorySetting() -> Bool {
        func read(_ item: AXUIElement, _ key: String) -> AnyObject? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, key as CFString, &value) == .success else { return nil }
            return value
        }
        let app = AXUIElementCreateApplication(getpid())
        var nodes = read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        for _ in 0..<160 {
            guard let node = nodes.popLast() else { break }
            for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                if read(node, key) as? String == "Record quota history on this Mac" { return true }
            }
            nodes.append(contentsOf: read(node, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return false
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let suite = "quota-settings-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for enabled in [true, false] {
            defaults.removeObject(forKey: "quotaUpdateFrequency")
            defaults.set(enabled, forKey: "quotaAutoCheckUpdates")
            var prefs = QuotaPreferences(defaults: defaults)
            let expected: QuotaUpdateFrequency = enabled ? .daily : .never
            precondition(prefs.updateFrequency == expected)
            prefs.compactDates.toggle()
            prefs.save(to: defaults)
            precondition(QuotaPreferences(defaults: defaults).updateFrequency == expected)
        }
        defaults.set("unknown", forKey: "quotaUpdateFrequency")
        precondition(QuotaPreferences(defaults: defaults).updateFrequency == .never)
        for frequency in QuotaUpdateFrequency.allCases {
            var prefs = QuotaPreferences(defaults: defaults)
            prefs.updateFrequency = frequency
            prefs.save(to: defaults)
            precondition(QuotaPreferences(defaults: defaults).updateFrequency == frequency)
            precondition(defaults.bool(forKey: "quotaAutoCheckUpdates") == (frequency != .never))
        }
        var input = QuotaPreferences(defaults: defaults)
        input.language = .english
        var saves = 0
        let preferences = QuotaPreferencesWindow(preferences: input,
            mode: .composer, updates: QuotaUpdates(defaults: defaults), save: { _ in saves += 1 },
            changeMode: { _ in }, changeStartup: { _ in }, appearance: {}, status: {},
            pause: { _ in }, diagnostics: {}, clearHistory: {})
        let diagnostics = QuotaDiagnosticsWindow(language: .english, capture: PlacementRecoveryCapture())

        let cases: [(String, NSWindowController, NSSize)] = [
            ("Preferences", preferences, NSSize(width: 500, height: 315)),
            ("Diagnostics", diagnostics, NSSize(width: 620, height: 465)),
        ]
        var failures = 0
        for (name, controller, expected) in cases {
            let window = controller.window!
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let size = window.contentView?.bounds.size ?? .zero
            if !window.isVisible || size != expected {
                print("\(name) did not open with usable content: visible=\(window.isVisible) size=\(size), expected=\(expected)")
                failures += 1
            }
            if controller === preferences {
                preferences.showQuotaSettings()
                let deadline = Date().addingTimeInterval(2)
                while !hasHistorySetting() && Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
                if !hasHistorySetting() || saves != 0 || QuotaPreferences(defaults: defaults).historyEnabled {
                    print("The history shortcut must open Quota settings without changing any preference.")
                    failures += 1
                }
                preferences.showUpdateDetails()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                if window.contentView?.bounds.size != expected { failures += 1 }
            }
            window.close()
        }
        if failures > 0 { exit(1) }
        print("Preferences and Diagnostics opened with their expected content sizes.")
    }
}
