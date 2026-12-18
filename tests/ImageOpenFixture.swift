import AppKit

@main
struct ImageOpenFixture {
    @MainActor static func main() throws {
        let info = Bundle.main.infoDictionary!
        let root = URL(fileURLWithPath: info["TestHome"] as! String, isDirectory: true)
        let version = info["CFBundleShortVersionString"] as! String
        let installer = QuotaImageInstall(home: root, sharedApplications: root.appendingPathComponent("Shared"))
        let app = NSApplication.shared
        func flag(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
        func record(_ name: String, _ value: String) {
            try! Data(value.utf8).write(to: root.appendingPathComponent(name), options: .atomic)
        }
        let source = flag("relocated")
            ? QuotaAppLocation.resolve(Bundle.main.bundleURL, home: root, mountSource: { _ in installer.target })
            : QuotaAppLocation.resolve(Bundle.main.bundleURL, home: root)
        var consent: QuotaUpdateConsent?
        defer { withExtendedLifetime(consent) {} }
        if QuotaImageInstall.isImage(source) {
            if flag("relocated") { record("reentered", version); return }
            if flag("confirmation") {
                Task { @MainActor in
                    do {
                        _ = try installer.prepare(source: source)
                        let token = try installer.beginFirstLaunch(version: version)
                        DispatchQueue.main.async {
                            guard let panel = app.windows.first(where: { $0 is NSPanel && $0.isVisible }),
                                  panel.frame.width > 380, panel.frame.height > 100 else { return }
                            func hasDiagnostics(_ view: NSView) -> Bool {
                                view.identifier?.rawValue == "copyLaunchDiagnostics" ||
                                    view.subviews.contains(where: hasDiagnostics)
                            }
                            if !hasDiagnostics(panel.contentView!) { record("waiting", "missing diagnostics"); return }
                            let isSelf = flag("same-process")
                            if isSelf {
                                func hasRetry(_ view: NSView) -> Bool {
                                    if let button = view as? NSButton, button.action.map(NSStringFromSelector) == "tryAgain" { return true }
                                    return view.subviews.contains(where: hasRetry)
                                }
                                if hasRetry(panel.contentView!) { record("waiting", "offered recursive retry"); return }
                                func closePanel(_ view: NSView) {
                                    if let button = view as? NSButton, button.keyEquivalent == "\u{1b}" {
                                        button.performClick(nil)
                                    } else { view.subviews.forEach(closePanel) }
                                }
                                closePanel(panel.contentView!)
                            }
                            record("waiting", version)
                        }
                        let retry = await QuotaImageLauncher.retryOpen(at: installer.target,
                            support: installer.support, token: token, issue: flag("same-process") ? .sameProcess : .openFailed, timeout: 8)
                        record("result", retry ? "retry" : "closed")
                    } catch { record("result", "error \(error)") }
                    app.terminate(nil)
                }
                app.run()
                return
            }
            if !flag("update") {
                QuotaImageLauncher.run(source: source, installer: installer)
                return
            }
            if flag("one_click") {
                let owner = pid_t(try String(contentsOf: root.appendingPathComponent("owner"), encoding: .utf8))!
                let args = CommandLine.arguments
                guard !QuotaUpdateConsent.consume(arguments: args, version: "2.0.1", installedPID: owner),
                      !QuotaUpdateConsent.consume(arguments: args, version: version, installedPID: getpid()),
                      !QuotaUpdateConsent.consume(arguments: [QuotaUpdateConsent.prefix + UUID().uuidString],
                                                  version: version, installedPID: owner) else {
                    record("result", "invalid consent accepted")
                    return
                }
                QuotaImageLauncher.run(source: source, installer: installer)
                return
            }
            // Use the same transaction as the confirmation button without interacting with other apps.
            Task { @MainActor in
                do {
                    let update = try installer.stageUpgrade(source: source, at: installer.target)
                    if flag("replace_failure") {
                        try FileManager.default.removeItem(at: update.copy.deletingLastPathComponent())
                    }
                    let result = await QuotaImageLauncher.finishUpgrade(update, at: installer.target, support: installer.support)
                    record("result", String(describing: result))
                } catch { record("result", "error \(error)") }
                app.terminate(nil)
            }
        } else {
            guard source.path == installer.target.path else { return }
            if flag("one_click"), version == "1.0.0" {
                consent = QuotaUpdateConsent(version: "2.0.0")
                record("owner", String(getpid()))
                record("approval", consent!.id.uuidString)
            }
            record("started-" + version, String(getpid()))
            if version == "2.0.0", flag("fail") { return }
            if version == "2.0.0", flag("no_receipt") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 22) { app.terminate(nil) }
                app.run()
                return
            }
            if let token = QuotaLaunchStatus.token(in: CommandLine.arguments) ?? installer.firstLaunchToken(at: source, version: version) {
                let report = QuotaLaunchStatus(token: token, version: version, pid: getpid(),
                                               reading: .unavailable, placement: .menuBarOnly)
                try report.write(in: installer.support)
                record("receipt", version)
                if version == "2.0.0", flag("early_exit") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { app.terminate(nil) }
                }
                if version == "2.0.0", flag("changed_receipt") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        let other = QuotaLaunchStatus(token: UUID(), version: version, pid: getpid(),
                                                      reading: .unavailable, placement: .menuBarOnly)
                        try! other.write(in: installer.support)
                        record("changed", "yes")
                    }
                }
            }
            let delay: Double = version == "1.0.0" && !CommandLine.arguments.contains(QuotaImageLauncher.handoff) ? 24 : 1.5
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { app.terminate(nil) }
        }
        app.run()
    }
}
