import AppKit
import Foundation

@main
struct QuotaImageInstallTests {
    @MainActor static func main() async throws {
        let stalled = NSError(domain: NSOSStatusErrorDomain, code: -1712)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 1, userInfo: [NSUnderlyingErrorKey: stalled])
        typealias Launcher = QuotaImageLauncher
        let slow = await Launcher.requestOpen(timeout: 0.05) { complete in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                complete(nil, nil)
            }
        }
        guard case .issue(.launchPending) = slow else { fatalError("No bound for a missing launch callback") }
        let success = await Launcher.requestOpen { complete in
            complete(NSRunningApplication.current, nil)
            complete(nil, stalled)
        }
        guard case .application = success else { fatalError("First completion must win") }
        for failure in [stalled, wrapped] {
            let reply = await Launcher.requestOpen { $0(nil, failure) }
            guard case .issue(.launchPending) = reply else { fatalError("AppleEvent timeout offered a duplicate launch") }
        }
        let cancelled = await Launcher.requestOpen { $0(nil, CocoaError(.userCancelled)) }
        guard case .issue(.cancelled) = cancelled else { fatalError("Cancellation must remain distinct") }
        try await Task.sleep(nanoseconds: 240_000_000) // allow the late reply to arrive
        precondition(!Launcher.LaunchResult.launchPending.canRetry)
        precondition(!Launcher.LaunchResult.receiptTimeout.canRetry)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        let pid = child.processIdentifier
        child.waitUntilExit()
        precondition(QuotaImageLauncher.processState(pid) == .gone)
        precondition(QuotaImageLauncher.processState(getpid()) == .alive)
        precondition(QuotaImageLauncher.processState(0) == .unknown)
        precondition(QuotaImageLauncher.processState(-1) == .unknown)
        typealias Launch = QuotaImageLauncher.LaunchResult
        precondition(Launch.validate(pid: 42, launcher: 42, matchesTarget: true) == .sameProcess)
        precondition(Launch.validate(pid: 42, launcher: 42, matchesTarget: false) == .sameProcess)
        precondition(Launch.validate(pid: 43, launcher: 42, matchesTarget: false) == .unexpectedCopy)
        precondition(Launch.validate(pid: 43, launcher: 42, matchesTarget: true) == nil)
        precondition(!Launch.alreadyRunning.canRetry)
        for language in [QuotaLanguage.chinese, .english] {
            let phases = [Launcher.ConfirmationState.notSeen, .starting, .waitingForReceipt, .multiple]
            precondition(Set(phases.map { $0.message(language) }).count == phases.count)
        }
        precondition(!Launch.sameProcess.canRetry && !Launch.multiple.canRetry && !Launch.unexpectedCopy.canRetry)
        for language in [QuotaLanguage.chinese, .english] {
            let issues: [Launch] = [.openFailed, .sameProcess, .launchPending, .receiptTimeout, .cancelled, .exited]
            precondition(Set(issues.map { $0.explanation(language) }).count == issues.count)
        }
        let diagnostics = QuotaImageLauncher.diagnostics(issue: .sameProcess, expectsReceipt: false, instances: 0)
        precondition(diagnostics.contains("sameProcess") && !diagnostics.contains("/") &&
                     !diagnostics.contains(NSUserName()) && !diagnostics.contains("--quota"))
        let fm = FileManager.default
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = fm.temporaryDirectory.appendingPathComponent("Quota Image Test \(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let shared = root.appendingPathComponent("Shared Applications")
        let home = root.appendingPathComponent("New User")
        let target = home.appendingPathComponent("Applications/Codex Quota Overlay.app", isDirectory: true)
        let install = QuotaImageInstall(home: home, sharedApplications: shared)
        func expectRefusal(_ candidate: QuotaImageInstall) {
            do {
                _ = try candidate.prepare(source: source)
                preconditionFailure("An unsafe destination was accepted")
            } catch {}
        }

        let route = try install.prepare(source: source)
        precondition(route == .finder && !fm.fileExists(atPath: target.deletingLastPathComponent().path))
        precondition(!fm.fileExists(atPath: install.support.appendingPathComponent("image-first-launch.json").path))
        print("Opening a fresh image defaults to Finder without copying or requesting a handoff.")
        let first = try install.prepare(source: source, personalInstall: true)
        precondition(first == .installed(target))
        // Finder can launch the installed copy through a read-only AppTranslocation
        // mount. Replay the OS path mapping while using real signed bundles.
        let relocated = root.appendingPathComponent("AppTranslocation/\(UUID())/d")
            .appendingPathComponent(target.lastPathComponent, isDirectory: true)
        try fm.createDirectory(at: relocated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: target, to: relocated)
        func resolve(_ origin: URL?) -> URL {
            QuotaAppLocation.resolve(relocated, home: home, mountSource: { _ in origin })
        }
        precondition(QuotaAppLocation.resolve(relocated, home: home) == relocated,
                     "A folder named AppTranslocation is not a relocated mount")
        let launched = resolve(target)
        guard launched == target && !QuotaImageInstall.isImage(launched) else {
            print("FAIL: Installed copy routed back to image installer"); exit(1)
        }
        precondition(resolve(source) == relocated && resolve(nil) == relocated)
        precondition(resolve(home.appendingPathComponent("Downloads/Codex Quota Overlay.app")) == relocated)
        precondition(QuotaImageInstall.isImage(resolve(source)))
        precondition(QuotaAppLocation.resolve(target, home: home, mountSource: { _ in fatalError() }) == target)
        print("A relocated installed copy starts the indicator; a relocated image stays in setup.")
        let issued = Date()
        let invitation = try install.beginFirstLaunch(version: "1.6.112", now: issued)
        func pending(_ app: URL, _ version: String = "1.6.112", after: Double = 1) -> UUID? {
            install.firstLaunchToken(at: app, version: version, now: issued.addingTimeInterval(after))
        }
        precondition(pending(target) == invitation && pending(source) == nil)
        precondition(pending(launched) == invitation && pending(resolve(source)) == nil)
        precondition(pending(target, "1.6.111") == nil && pending(target, after: 601) == nil)
        let movedTarget = home.appendingPathComponent("moved.app")
        try fm.moveItem(at: target, to: movedTarget)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        precondition(resolve(target) == relocated, "A replacement without matching code is not the installed copy")
        precondition(pending(target) == nil, "A different app at the same path must not inherit a handoff")
        try fm.removeItem(at: target)
        try fm.moveItem(at: movedTarget, to: target)
        install.clearFirstLaunch(UUID())
        precondition(pending(target) == invitation)
        install.clearFirstLaunch(invitation)
        precondition(pending(target) == nil)
        let before = try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber
        let again = try install.prepare(source: source)
        let after = try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber
        precondition(again == .open(target) && before != nil && before == after)
        let token = UUID()
        let receipt = QuotaLaunchStatus(token: token, version: "1.6.108", pid: 123,
                                        reading: .unavailable, placement: .menuBarOnly)
        precondition(QuotaImageInstall.confirms(receipt, token: token, version: "1.6.108", pid: 123))
        precondition(!QuotaImageInstall.confirms(receipt, token: UUID(), version: "1.6.108", pid: 123))
        precondition(!QuotaImageInstall.confirms(receipt, token: token, version: "1.6.107", pid: 123))
        precondition(!QuotaImageInstall.confirms(receipt, token: token, version: "1.6.108", pid: 124))
        precondition(!fm.fileExists(atPath: home.appendingPathComponent("Library/LaunchAgents").path))
        let contents = try fm.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)
        precondition(contents == [target.lastPathComponent])
        print("First install and reopening the same version use one verified copy.")

        if CommandLine.arguments.count == 3 {
            let previous = URL(fileURLWithPath: CommandLine.arguments[2])
            let keptNewer = try install.prepare(source: previous)
            precondition(keptNewer == .open(target))
            let oldHome = root.appendingPathComponent("Older installation")
            let old = QuotaImageInstall(home: oldHome, sharedApplications: shared)
            let oldTarget = oldHome.appendingPathComponent("Applications/Codex Quota Overlay.app", isDirectory: true)
            _ = try old.prepare(source: previous, personalInstall: true)
            let settings = old.support.appendingPathComponent("appearance.json")
            let custom = Data(#"{"fontSize":14}"#.utf8)
            try custom.write(to: settings)
            let normalUpdate = try old.prepare(source: source)
            precondition(normalUpdate == .update(oldTarget))
            let agent = oldHome.appendingPathComponent("Library/LaunchAgents/com.wingsthy.codex.quotaoverlay.plist")
            let saved = try PropertyListSerialization.data(fromPropertyList: [
                "Label": "com.wingsthy.codex.quotaoverlay",
                "ProgramArguments": [oldTarget.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path],
                "RunAtLoad": false
            ], format: .xml, options: 0)
            try fm.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
            try saved.write(to: agent)
            precondition(QuotaAppLocation.resolve(relocated, home: oldHome, mountSource: { _ in oldTarget }) == relocated,
                         "An older app at the same path cannot own this running copy")
            let update = try old.prepare(source: source)
            let afterUpdate = try Data(contentsOf: agent)
            precondition(update == .update(oldTarget) && saved == afterUpdate)
            let original = try fm.attributesOfItem(atPath: oldTarget.path)[.systemFileNumber] as? NSNumber
            do {
                let pending = try old.stageUpgrade(source: source, at: oldTarget)
                let moved = oldHome.appendingPathComponent("original.app")
                try fm.moveItem(at: oldTarget, to: moved)
                try fm.createDirectory(at: oldTarget, withIntermediateDirectories: false)
                let marker = oldTarget.appendingPathComponent("not-our-copy")
                try saved.write(to: marker)
                do {
                    try pending.replace()
                    preconditionFailure("Changed application directory was replaced")
                } catch QuotaImageInstall.Failure.invalidLocation {}
                precondition(!pending.canReopenOriginal(at: oldTarget))
                let untouched = try Data(contentsOf: marker)
                precondition(untouched == saved)
                try fm.removeItem(at: oldTarget)
                try fm.moveItem(at: moved, to: oldTarget)
                withExtendedLifetime(pending) {}
            }
            do {
                let pending = try old.stageUpgrade(source: source, at: oldTarget)
                do {
                    _ = try old.prepare(source: source)
                    preconditionFailure("Upgrade lost its installation lock")
                } catch QuotaInstallLock.Failure.busy {}
                try pending.replace()
                precondition(!pending.canReopenOriginal(at: oldTarget))
                try pending.restore()
                precondition(pending.canReopenOriginal(at: oldTarget))
            }
            let restoredSettings = try Data(contentsOf: settings)
            precondition(restoredSettings == custom)
            let restored = try fm.attributesOfItem(atPath: oldTarget.path)[.systemFileNumber] as? NSNumber
            precondition(original != nil && restored == original)
            let stillOld = try old.prepare(source: source)
            precondition(stillOld == .update(oldTarget))
            do {
                let pending = try old.stageUpgrade(source: source, at: oldTarget)
                try pending.replace()
                try pending.commit()
            }
            let upgraded = try old.prepare(source: source)
            let files = try fm.contentsOfDirectory(atPath: oldTarget.deletingLastPathComponent().path)
            let finalSettings = try Data(contentsOf: settings)
            precondition(finalSettings == custom)
            let originalSettings = try Data(contentsOf: agent)
            precondition(upgraded == .open(oldTarget) && files == [oldTarget.lastPathComponent] && originalSettings == saved)
            do {
                _ = try old.stageUpgrade(source: previous, at: oldTarget)
                preconditionFailure("Downgrade was accepted")
            } catch QuotaImageInstall.Failure.invalidLocation {}
            print("Upgrade, lock, rollback, cleanup, downgrade refusal and original agent verified.")
        }

        try fm.createDirectory(at: shared, withIntermediateDirectories: false)
        let existing = shared.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        try fm.copyItem(at: target, to: existing)
        precondition(install.conflictsWithPersonalCopy(existing))
        precondition(!install.conflictsWithPersonalCopy(target))
        let preferred = try install.prepare(source: source)
        precondition(preferred == .open(target))
        try fm.removeItem(at: target)
        precondition(!install.conflictsWithPersonalCopy(existing))
        let raced = try install.prepare(source: source, personalInstall: true)
        precondition(raced == .open(existing) && !fm.fileExists(atPath: target.path))
        let reused = try install.prepare(source: source)
        precondition(reused == .open(existing) && !fm.fileExists(atPath: target.path))
        do {
            _ = try install.stageUpgrade(source: source, at: existing)
            preconditionFailure("Shared app was accepted for automatic replacement")
        } catch QuotaImageInstall.Failure.invalidLocation {}
        try fm.createSymbolicLink(at: target, withDestinationURL: existing)
        expectRefusal(install)
        try fm.removeItem(at: target)
        // Re-sign a disposable copy only. A valid but different signer must
        // never be silently adopted, and should be distinguishable from damage.
        try fm.copyItem(at: source, to: target)
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--sign", "-", target.path]
        try signer.run()
        signer.waitUntilExit()
        precondition(signer.terminationStatus == 0)
        do {
            _ = try install.prepare(source: source)
            preconditionFailure("An installed copy signed by a different identity was accepted")
        } catch QuotaImageInstall.Failure.differentSigner {}
        try fm.removeItem(at: target)
        let script = existing.appendingPathComponent("Contents/Resources/quota_reader.py")
        try Data("damaged".utf8).write(to: script)
        expectRefusal(install)
        let oldScript = try Data(contentsOf: script)
        precondition(oldScript == Data("damaged".utf8))
        try fm.removeItem(at: existing)
        print("A shared installation is reused. Symlinks and invalid signatures are rejected.")

        let support = home.appendingPathComponent("Library/Application Support/Codex Quota Overlay")
        do {
            let lock = try QuotaInstallLock(in: support)
            defer { withExtendedLifetime(lock) {} }
            _ = try install.prepare(source: source)
            preconditionFailure("The installation lock was ignored")
        } catch QuotaInstallLock.Failure.busy {}
        try Data().write(to: QuotaInstallLock.pendingFile(in: support))
        do {
            _ = try install.prepare(source: source)
            preconditionFailure("An unfinished installation was ignored")
        } catch QuotaInstallLock.Failure.interrupted {}
        precondition(!fm.fileExists(atPath: target.path))
        print("Concurrent and interrupted installations leave the target untouched.")
    }
}
