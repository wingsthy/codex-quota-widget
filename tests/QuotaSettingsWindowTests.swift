import AppKit

@main
struct QuotaSettingsWindowTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let defaults = UserDefaults(suiteName: "quota-settings-test-\(UUID().uuidString)")!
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
            window.close()
        }
        if failures > 0 { exit(1) }
        print("Preferences and Diagnostics opened with their expected content sizes.")
    }
}
