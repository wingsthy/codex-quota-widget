import AppKit

@main
struct ImageOpenFixture {
    @MainActor static func main() throws {
        QuotaImageLauncher.record(.entered)
        let info = Bundle.main.infoDictionary!
        let root = URL(fileURLWithPath: info["TestHome"] as! String, isDirectory: true)
        let version = info["CFBundleShortVersionString"] as! String
        let installer = QuotaImageInstall(home: root, sharedApplications: root.appendingPathComponent("Shared"))
        let app = NSApplication.shared
        nonisolated func flag(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
        nonisolated func record(_ name: String, _ value: String) {
            try! Data(value.utf8).write(to: root.appendingPathComponent(name), options: .atomic)
        }
        let source = flag("relocated")
            ? QuotaAppLocation.resolve(Bundle.main.bundleURL, home: root, mountSource: { _ in installer.target })
            : QuotaAppLocation.resolve(Bundle.main.bundleURL, home: root)
        record("pid-\(getpid())", QuotaImageInstall.isImage(source) ? "image" : "installed")
        var consent: QuotaUpdateConsent?
        defer { withExtendedLifetime(consent) {} }
        if QuotaImageInstall.isImage(source) {
            if flag("relocated") { record("reentered", version); return }
            if flag("stalled") {
                Task { @MainActor in
                    let result = await QuotaImageLauncher.open(installer.target)
                    record("result", result.rawValue)
                    app.terminate(nil)
                }
                app.run()
                return
            }
            if flag("confirmation") {
                Task { @MainActor in
                    do {
                        _ = try installer.prepare(source: source, personalInstall: true)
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
                            if isSelf || flag("pending") {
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
                            support: installer.support, token: token, issue: flag("same-process") ? .sameProcess : (flag("pending") ? .launchPending : .openFailed), timeout: 8)
                        record("result", retry ? "retry" : "closed")
                    } catch { record("result", "error \(error)") }
                    app.terminate(nil)
                }
                app.run()
                return
            }
            if flag("running") {
                let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
                    guard let window = NSApp.modalWindow else { return }
                    timer.invalidate()
                    record("notice", window.identifier?.rawValue ?? "unexpected")
                    NSApp.abortModal()
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
            }
            if flag("guide") || flag("fresh") {
                // Interact only with this test process's own alert, without Accessibility.
                let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
                    guard let panel = NSApp.modalWindow, let content = panel.contentView else { return }
                    func buttons(_ view: NSView) -> [NSButton] {
                        if let button = view as? NSButton { return [button] }
                        return view.subviews.flatMap { buttons($0) }
                    }
                    let actions = buttons(content)
                    guard let back = actions.first(where: { $0.identifier?.rawValue == "finderInstall" }),
                          let personal = actions.first(where: { $0.identifier?.rawValue == "personalInstall" }),
                          panel.defaultButtonCell === back.cell else {
                        record("choice", "unexpected default")
                        NSApp.abortModal()
                        return
                    }
                    timer.invalidate()
                    let useFinder = flag("guide")
                    record("choice", useFinder ? "guide" : "fresh")
                    (useFinder ? back : personal).performClick(nil)
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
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
            let shared = installer.sharedApplications.appendingPathComponent(installer.target.lastPathComponent)
            guard source.path == installer.target.path || source.path == shared.path else { return }
            if flag("one_click"), version == "1.0.0" {
                consent = QuotaUpdateConsent(version: "2.0.0")
                record("owner", String(getpid()))
                record("approval", consent!.id.uuidString)
            }
            record("started-" + version, String(getpid()))
            if flag("running") {
                DispatchQueue.main.async { record("ready", String(getpid())) }
                Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
                    if flag("release") {
                        timer.invalidate()
                        NSApp.terminate(nil)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { app.terminate(nil) }
                app.run()
                return
            }
            if flag("stalled") {
                // Registered with Launch Services, but the event loop is not ready.
                // Exit on a bounded deadline even if the test driver fails.
                let until = Date().addingTimeInterval(10)
                while !flag("release") && Date() < until { Thread.sleep(forTimeInterval: 0.05) }
                return
            }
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
