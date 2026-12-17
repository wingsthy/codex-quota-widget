import AppKit

@main
struct QuotaSettingsWindowTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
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
        let preferences = QuotaPreferencesWindow(preferences: QuotaPreferences(defaults: defaults),
            mode: .composer, updates: QuotaUpdates(defaults: defaults), save: { _ in },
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
