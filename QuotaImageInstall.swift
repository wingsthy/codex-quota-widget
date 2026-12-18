import AppKit
import Darwin
import Foundation
import Security

/// The disk image can install for the current user. An upgrade needs an
/// explicit choice and a second check of the destination after that choice.
struct QuotaImageInstall {
    enum Destination: Equatable {
        case installed(URL)
        case open(URL)
        case update(URL)
    }

    enum Failure: QuotaLocalizedError {
        case invalidSignature, differentSigner, invalidLocation, missingManagedApp

        func message(in language: QuotaLanguage) -> String {
            switch self {
            case .invalidSignature:
                return language.text("无法验证应用完整性或签名。请核对下载来源与 SHA-256。",
                                     "The app or its signature could not be verified. Check the download source and SHA-256.")
            case .differentSigner:
                return language.text("安装包与现有应用的签名身份不同。原应用已保留，请使用与原版签名相同的安装包。",
                                     "The signing identities differ. Your app was kept. Use a release from the same signing channel.")
            case .invalidLocation:
                return language.text("请检查应用程序目录是否可写，以及目标位置是否有同名文件或替身。",
                                     "Check that Applications is writable and the destination is not a file or alias.")
            case .missingManagedApp:
                return language.text("检测到旧版登录启动项。请将圆环拖入 ~/Applications，再从那里打开。",
                                     "A previous login item was found. Drag the app into ~/Applications and open it there.")
            }
        }
    }

    let home: URL
    let sharedApplications: URL
    private let name = "Codex Quota Overlay.app"
    var support: URL { home.appendingPathComponent("Library/Application Support/Codex Quota Overlay") }
    private var folder: URL { home.appendingPathComponent("Applications") }
    var target: URL { folder.appendingPathComponent(name, isDirectory: true) }
    private var agent: URL { home.appendingPathComponent("Library/LaunchAgents/com.wingsthy.codex.quotaoverlay.plist") }

    static func confirms(_ report: QuotaLaunchStatus?, token: UUID, version: String, pid: pid_t) -> Bool {
        // Network, login and Accessibility state are independent of launch success.
        report?.token == token && report?.version == version && report?.pid == pid
    }

    static func isImage(_ url: URL) -> Bool {
        if url.pathComponents.contains("AppTranslocation") { return true }
        guard url.path.hasPrefix("/Volumes/") else { return false }
        return (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    func prepare(source: URL) throws -> Destination {
        let fm = FileManager.default
        let lock = try QuotaInstallLock(in: support)
        defer { withExtendedLifetime(lock) {} }
        try QuotaInstallLock.requireCompletedInstallation(in: support)
        let signed = try verified(source)
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(signed.code, [], &requirement) == errSecSuccess, let requirement else {
            throw Failure.invalidSignature
        }

        let managed = fm.fileExists(atPath: agent.path)
        if managed { _ = try QuotaLoginStartup.read(home: home, app: target) }
        let locations = managed ? [target] : [target, sharedApplications.appendingPathComponent(name, isDirectory: true)]
        for location in locations {
            var info = stat()
            if lstat(location.path, &info) != 0 {
                guard errno == ENOENT else { throw Failure.invalidLocation }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalidLocation }
            let existing = try verified(location, matching: requirement)
            return existing.version < signed.version ? .update(location) : .open(location)
        }
        guard !managed else { throw Failure.missingManagedApp }

        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try DirectoryID(folder)
        let staging = folder.appendingPathComponent(".quota-copy-\(UUID())")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(name)
        try fm.copyItem(at: source, to: copy)
        let staged = try verified(copy, matching: requirement)
        guard staged.version == signed.version else { throw Failure.invalidSignature }
        // Finder can add a destination during the copy, outside our install lock.
        guard renamex_np(copy.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return .installed(target)
    }

    // A Finder operation can race the installer lock. Compare the directories
    // again before every swap and before removing a temporary copy.
    fileprivate struct DirectoryID: Equatable, Codable {
        let device: dev_t
        let inode: ino_t

        init(_ url: URL) throws {
            var value = stat()
            guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR,
                  value.st_uid == getuid() else { throw Failure.invalidLocation }
            device = value.st_dev
            inode = value.st_ino
        }
    }

    // System Settings can launch the installed app without the arguments from
    // openApplication. Only the newly copied directory can claim this request.
    private struct FirstLaunch: Codable {
        let token: UUID
        let version: String
        let directory: DirectoryID
        let issued: Date
    }
    private var requestURL: URL { support.appendingPathComponent("image-first-launch.json") }

    func beginFirstLaunch(version: String, now: Date = Date()) throws -> UUID {
        let request = FirstLaunch(token: UUID(), version: version, directory: try DirectoryID(target), issued: now)
        try JSONEncoder().encode(request).write(to: requestURL, options: .atomic)
        return request.token
    }

    private func firstLaunch() -> FirstLaunch? {
        var info = stat()
        guard lstat(requestURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_size <= 4096, let data = try? Data(contentsOf: requestURL) else { return nil }
        return try? JSONDecoder().decode(FirstLaunch.self, from: data)
    }

    func firstLaunchToken(at app: URL, version: String, now: Date = Date()) -> UUID? {
        guard app.standardizedFileURL.path == target.standardizedFileURL.path,
              let request = firstLaunch(), request.version == version,
              (0..<600).contains(now.timeIntervalSince(request.issued)),
              (try? DirectoryID(app)) == request.directory else { return nil }
        return request.token
    }

    func clearFirstLaunch(_ token: UUID) {
        if firstLaunch()?.token == token { try? FileManager.default.removeItem(at: requestURL) }
    }

    func stageUpgrade(source: URL, at url: URL) throws -> Upgrade {
        guard url == target else { throw Failure.invalidLocation }
        let lock = try QuotaInstallLock(in: support)
        try QuotaInstallLock.requireCompletedInstallation(in: support)
        let parent = try DirectoryID(folder)
        let old = try DirectoryID(url)
        let fm = FileManager.default
        if fm.fileExists(atPath: agent.path) { _ = try QuotaLoginStartup.read(home: home, app: url) }
        let signed = try verified(source)
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(signed.code, [], &requirement) == errSecSuccess, let requirement else {
            throw Failure.invalidSignature
        }
        let existing = try verified(url, matching: requirement)
        guard existing.version < signed.version else { throw Failure.invalidLocation }
        let directory = folder.appendingPathComponent(".quota-update-\(UUID())")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let copy = directory.appendingPathComponent(name)
        do {
            try fm.copyItem(at: source, to: copy)
            let staged = try verified(copy, matching: requirement)
            guard staged.version == signed.version else { throw Failure.invalidSignature }
            return try Upgrade(lock: lock, target: url, copy: copy, parent: parent, original: old,
                               verifyOld: { try verified(url, matching: requirement).version == existing.version })
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    final class Upgrade {
        private let lock: QuotaInstallLock
        private let target: URL
        let copy: URL
        private let parent, original, replacement, temporary: DirectoryID
        private let verifyOld: () throws -> Bool
        private var replaced = false
        private var finished = false

        fileprivate init(lock: QuotaInstallLock, target: URL, copy: URL, parent: DirectoryID, original: DirectoryID,
                         verifyOld: @escaping () throws -> Bool) throws {
            self.verifyOld = verifyOld
            self.lock = lock
            self.target = target
            self.copy = copy
            self.parent = parent
            self.original = original
            replacement = try DirectoryID(copy)
            temporary = try DirectoryID(copy.deletingLastPathComponent())
        }

        func canReopenOriginal(at url: URL) -> Bool {
            !replaced && url == target && (try? DirectoryID(target.deletingLastPathComponent())) == parent &&
                (try? DirectoryID(target)) == original && (try? verifyOld()) == true
        }

        private func checkPaths() throws {
            guard !finished, try DirectoryID(target.deletingLastPathComponent()) == parent,
                  try DirectoryID(copy.deletingLastPathComponent()) == temporary,
                  try DirectoryID(target) == (replaced ? replacement : original),
                  try DirectoryID(copy) == (replaced ? original : replacement)
            else { throw Failure.invalidLocation }
        }

        private func exchange() throws {
            try checkPaths()
            guard renamex_np(copy.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            replaced.toggle()
        }

        func replace() throws {
            guard !replaced else { throw Failure.invalidLocation }
            try exchange()
        }

        func restore() throws {
            guard replaced else { throw Failure.invalidLocation }
            try exchange()
            // A cleanup failure must not prevent the restored app from opening.
            // deinit discards the unused replacement after the reopen attempt.
        }

        func commit() throws {
            guard replaced else { throw Failure.invalidLocation }
            try discard()
        }

        private func discard() throws {
            try checkPaths()
            try FileManager.default.removeItem(at: copy)
            finished = true
            _ = rmdir(copy.deletingLastPathComponent().path)
        }

        // Only an unused new copy can be discarded automatically. On an
        // ambiguous launch or a failed restore, retain the previous app.
        deinit { if !finished && !replaced { try? discard() } }
    }

    private func verified(_ url: URL, matching requirement: SecRequirement? = nil) throws
        -> (code: SecStaticCode, version: QuotaRelease.Version) {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw Failure.invalidSignature
        }
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        if status == errSecCSReqFailed, requirement != nil,
           SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess { throw Failure.differentSigner }
        guard status == errSecSuccess,
              // Bundle(url:) may still describe the previous app at this path after a swap.
              let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == (Bundle.main.bundleIdentifier ?? "com.wingsthy.codex.quotaoverlay"),
              let text = info["CFBundleShortVersionString"] as? String,
              let version = QuotaRelease.Version(text) else { throw Failure.invalidSignature }
        return (code, version)
    }
}

/// The image process exits after Launch Services opens the installed copy.
/// Only the installed copy starts the quota reader and the status item.
@MainActor
enum QuotaImageLauncher {
    nonisolated static let handoff = "--quota-image-handoff"
    private static let language = QuotaLanguage.system

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    @MainActor
    private final class Progress {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 344, height: 76),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        let spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 27, width: 22, height: 22))
        let label = NSTextField(labelWithString: "")
        var pending: DispatchWorkItem?

        init() {
            panel.title = language.text("Codex 额度圆环", "Codex Quota Overlay")
            spinner.style = .spinning
            label.frame = NSRect(x: 54, y: 28, width: 275, height: 20)
            panel.contentView?.addSubview(spinner)
            panel.contentView?.addSubview(label)
            panel.center()
        }

        func show(_ text: String) {
            label.stringValue = text
            guard pending == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                self?.spinner.startAnimation(nil)
                self?.panel.orderFrontRegardless()
            }
            pending = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
        }

        func hide() {
            pending?.cancel()
            pending = nil
            spinner.stopAnimation(nil)
            panel.orderOut(nil)
        }
    }

    static func run(source: URL, installer: QuotaImageInstall) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard !CommandLine.arguments.contains(handoff) else {
            showOpenFailure()
            return
        }
        let progress = Progress()
        Task { @MainActor in
            defer { progress.hide(); app.terminate(nil) }
            progress.show(language.text("正在检查并安装额度圆环…", "Checking and installing the indicator…"))
            do {
                let destination = try await Task.detached(priority: .userInitiated) {
                    try installer.prepare(source: source)
                }.value
                switch destination {
                case .open(let url), .installed(let url):
                    progress.show(language.text("正在打开额度圆环…", "Opening the indicator…"))
                    let fresh = destination == .installed(url)
                    let token = fresh ? try installer.beginFirstLaunch(version: version) : nil
                    defer { if let token { installer.clearFirstLaunch(token) } }
                    while true {
                        let result = await open(url, support: fresh ? installer.support : nil, token: token ?? UUID())
                        if result == .started { return }
                        progress.hide()
                        guard await retryOpen(at: url, support: installer.support, token: token, issue: result) else { return }
                        progress.show(language.text("正在重新打开…", "Opening again…"))
                    }
                case .update(let url):
                    progress.hide()
                    guard url == installer.target else { showUpgrade(at: url); return }
                    let prior = running(at: url)
                    let confirmed = prior.count == 1 && QuotaUpdateConsent.consume(
                        arguments: CommandLine.arguments, version: version, installedPID: prior[0].processIdentifier)
                    guard confirmed || confirmUpgrade() else { return }
                    progress.show(language.text("正在准备更新，旧版仍可使用…", "Preparing the update…"))
                    let upgrade = try await Task.detached(priority: .userInitiated) {
                        try installer.stageUpgrade(source: source, at: url)
                    }.value
                    progress.show(language.text("正在更新并重新打开…", "Updating and reopening…"))
                    if confirmed { QuotaUpdates.consumePreparedUpdate(version: version) }
                    let result = await finishUpgrade(upgrade, at: url, support: installer.support)
                    progress.hide()
                    switch result {
                    case .ready: break
                    case .busy:
                        showAlert(language.text("旧版仍在运行", "The previous version is still running"),
                                  detail: language.text("请退出旧版后重新打开安装包。原应用未替换。",
                                                        "Quit the indicator and reopen the disk image. The original app is unchanged."), reveal: url)
                    case .restored(let opened):
                        showAlert(language.text("更新未完成，已恢复旧版", "Update failed. The previous version was restored."),
                                  detail: opened ? language.text("旧版已重新打开。", "The previous app has reopened.") :
                                      language.text("请从访达打开旧版。", "Open the previous version in Finder."), reveal: url)
                    case .retained:
                        showAlert(language.text("旧版副本已保留", "The previous copy was kept"),
                                  detail: language.text("无法安全完成更新或清理。请核对运行版本，保留访达中的旧版副本。",
                                                        "The update or cleanup could not finish safely. Check the running version and keep the previous copy."), reveal: upgrade.copy)
                    case .unchanged:
                        showAlert(language.text("未能替换原应用", "Couldn’t replace the app"),
                                  detail: language.text("安装目录不可用或已变化。请检查原位置后重试。",
                                                        "The installation folder changed or is unavailable. Check it before trying again."), reveal: url)
                    }
                }
            } catch {
                progress.hide()
                showAlert(language.text("未能安装额度圆环", "Couldn’t install the indicator"),
                          detail: language.message(for: error))
            }
        }
        app.run()
    }

    private static func running(at url: URL) -> [NSRunningApplication] {
        guard let identifier = Bundle.main.bundleIdentifier else { return [] }
        let target = url.resolvingSymlinksInPath().path
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { app in
            guard app.processIdentifier != getpid(), !app.isTerminated, let bundle = app.bundleURL,
                  processState(app.processIdentifier) != .gone else { return false }
            return QuotaAppLocation.resolve(bundle).resolvingSymlinksInPath().path == target
        }
    }

    enum ProcessState { case alive, gone, unknown }

    // Launch Services can lag behind a process exit. Signal 0 never sends a
    // signal. Permission failures and invalid PIDs prove neither exit nor life.
    static func processState(_ pid: pid_t) -> ProcessState {
        guard pid > 0 else { return .unknown }
        if Darwin.kill(pid, 0) == 0 { return .alive }
        return errno == ESRCH ? .gone : .unknown
    }

    private static func stop(_ app: NSRunningApplication, pid: pid_t) async -> Bool {
        let state = processState(pid)
        guard state == .alive else { return state == .gone }
        if !app.isTerminated, app.processIdentifier == pid, NSRunningApplication(processIdentifier: pid) == app {
            _ = app.terminate()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while processState(pid) == .alive && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return processState(pid) == .gone
    }

    enum LaunchResult: String {
        case started, openFailed, cancelled, sameProcess, unexpectedCopy, multiple, exited, receiptTimeout, unsafeToReplace

        static func validate(pid: pid_t, launcher: pid_t, matchesTarget: Bool) -> Self? {
            if pid == launcher { return .sameProcess }
            if pid <= 0 || !matchesTarget { return .unexpectedCopy }
            return nil
        }

        var canRetry: Bool {
            switch self {
            case .openFailed, .cancelled, .exited, .receiptTimeout: return true
            default: return false
            }
        }

        func explanation(_ language: QuotaLanguage) -> String {
            switch self {
            case .sameProcess:
                return language.text("系统再次激活了安装窗口。请关闭此窗口，推出安装镜像，再从访达打开已安装的圆环。",
                                     "macOS reopened this installer. Close it, eject the disk image, then open the installed indicator in Finder.")
            case .unexpectedCopy, .unsafeToReplace, .multiple:
                return language.text("无法确认正在运行的副本。请退出其他圆环，关闭此窗口，再从访达打开已安装的应用。",
                                     "Couldn’t identify a unique installed copy. Quit any other indicators, close this window, then open the installed app in Finder.")
            case .exited:
                return language.text("圆环启动后提前退出。请重新打开。若再次退出，请复制诊断信息。",
                                     "The indicator quit during startup. Try again. If it quits again, copy the diagnostics.")
            case .receiptTimeout:
                return language.text("还没有收到本次启动回执。请先查看菜单栏是否已有圆环。若圆环已显示，可关闭此窗口。",
                                     "Startup hasn’t been confirmed. Check the menu bar. If the indicator is visible, you can close this window.")
            case .cancelled:
                return language.text("打开操作已取消。准备好后可以重新打开。", "Opening was cancelled. Try again when ready.")
            case .openFailed:
                return language.text("macOS 未能打开已安装的圆环。", "macOS couldn’t open the installed indicator.")
            case .started: return ""
            }
        }
    }

    private static func open(_ url: URL, support: URL? = nil, token: UUID = UUID(),
                             verifyUpdate: Bool = false) async -> LaunchResult {
        if support == nil && !verifyUpdate {
            let matches = running(at: url)
            if matches.count > 1 { return .multiple }
            if let existing = matches.first, existing.isFinishedLaunching { return .started }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.allowsRunningApplicationSubstitution = false
        config.addsToRecentItems = false
        config.arguments = [handoff]
        if support != nil { config.arguments.append(QuotaLaunchStatus.prefix + token.uuidString) }
        let app: NSRunningApplication
        do { app = try await NSWorkspace.shared.openApplication(at: url, configuration: config) }
        catch {
            return (error as? CocoaError)?.code == .userCancelled ? .cancelled : .openFailed
        }
        let pid = app.processIdentifier
        let matchesTarget = app.bundleIdentifier == Bundle.main.bundleIdentifier &&
            app.bundleURL.map({ QuotaAppLocation.resolve($0).resolvingSymlinksInPath().path }) == url.resolvingSymlinksInPath().path
        if let issue = LaunchResult.validate(pid: pid, launcher: getpid(), matchesTarget: matchesTarget) {
            return issue
        }
        func stillRunning() -> Bool {
            let matches = running(at: url)
            return matches.count == 1 && matches[0] == app && matches[0].processIdentifier == pid
                && !app.isTerminated && processState(pid) == .alive
        }
        guard let support else {
            if verifyUpdate { try? await Task.sleep(nanoseconds: 500_000_000) }
            return stillRunning() ? .started : .exited
        }
        func hasReceipt() -> Bool {
            QuotaImageInstall.confirms(QuotaLaunchStatus.read(in: support), token: token, version: version, pid: pid)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while !app.isTerminated && processState(pid) == .alive && ProcessInfo.processInfo.systemUptime < deadline {
            if hasReceipt() {
                if !verifyUpdate { return .started }
                // The first receipt alone cannot certify that startup survived.
                try? await Task.sleep(nanoseconds: 500_000_000)
                if hasReceipt(), stillRunning() { return .started }
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let exited = app.isTerminated || processState(pid) == .gone
        if verifyUpdate, !(await stop(app, pid: pid)) { return .unsafeToReplace }
        return exited ? .exited : .receiptTimeout
    }

    enum UpdateResult: Equatable { case ready, busy, restored(Bool), retained, unchanged }

    static func finishUpgrade(_ upgrade: QuotaImageInstall.Upgrade, at url: URL, support: URL) async -> UpdateResult {
        let old = running(at: url)
        guard old.count <= 1 else { return .busy }
        if let instance = old.first {
            guard await stop(instance, pid: instance.processIdentifier) else { return .busy }
        }
        guard running(at: url).isEmpty else { return .busy }
        do { try upgrade.replace() }
        catch {
            guard !old.isEmpty else { return .unchanged }
            return await reopenOriginal(upgrade, at: url)
        }
        switch await open(url, support: support, verifyUpdate: true) {
        case .unsafeToReplace, .unexpectedCopy, .sameProcess, .multiple: return .retained
        case .openFailed, .cancelled, .exited, .receiptTimeout: break
        case .started:
            do {
                try await Task.detached(priority: .utility) { try upgrade.commit() }.value
                return .ready
            } catch { return .retained }
        }
        // Never swap the bundle out from under a running process with a late receipt.
        guard running(at: url).isEmpty else { return .retained }
        do { try await Task.detached(priority: .userInitiated) { try upgrade.restore() }.value }
        catch { return .retained }
        return await reopenOriginal(upgrade, at: url)
    }

    private static func reopenOriginal(_ upgrade: QuotaImageInstall.Upgrade, at url: URL) async -> UpdateResult {
        let verified = await Task.detached(priority: .userInitiated) { upgrade.canReopenOriginal(at: url) }.value
        guard verified else { return .unchanged }
        if !running(at: url).isEmpty { return .restored(true) }
        return .restored(await open(url, verifyUpdate: true) == .started)
    }

    private static func confirmUpgrade() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = language.text("更新至 \(version)？", "Update to \(version)?")
        alert.informativeText = language.text("更新后会自动重新打开圆环，保留现有设置和额度来源。",
                                              "The indicator will reopen with your current settings and quota source.")
        alert.addButton(withTitle: language.text("更新并打开", "Update and Open"))
        alert.addButton(withTitle: language.text("取消", "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    // Observe only the installed copy. Never relaunch it repeatedly while the
    // user is reviewing the system prompt, or accept an earlier launch receipt.
    static func awaitConfirmation(at url: URL, support: URL, token: UUID?, timeout: TimeInterval = 120,
                                  stopped: () -> Bool = { false }) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !Task.isCancelled && !stopped() && ProcessInfo.processInfo.systemUptime < deadline {
            let matches = running(at: url)
            if matches.count == 1, let app = matches.first, app.isFinishedLaunching {
                guard let token else { return true }
                if QuotaImageInstall.confirms(QuotaLaunchStatus.read(in: support), token: token,
                                              version: version, pid: app.processIdentifier) { return true }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    @MainActor private final class LaunchChoice: NSObject {
        let url: URL
        let issue: LaunchResult
        let expectsReceipt: Bool
        init(url: URL, issue: LaunchResult, expectsReceipt: Bool) {
            self.url = url
            self.issue = issue
            self.expectsReceipt = expectsReceipt
        }
        @objc func copyDiagnostics(_ sender: NSButton) {
            let text = QuotaImageLauncher.diagnostics(issue: issue, expectsReceipt: expectsReceipt,
                                                      instances: running(at: url).count)
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(text, forType: .string) {
                sender.title = language.text("已复制", "Copied")
            }
        }
        var retry: Bool?
        @objc func tryAgain() { retry = true }
        @objc func cancel() { retry = false }
        @objc func reveal() {
            if !issue.canRetry { retry = false }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        @objc func privacy() {
            guard let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security"),
                  NSWorkspace.shared.open(pane) else { reveal(); return }
        }
    }

    static func diagnostics(issue: LaunchResult, expectsReceipt: Bool, instances: Int) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let source = Bundle.main.bundleURL.pathComponents.contains("AppTranslocation") ? "relocated" : "image"
        return "Codex Quota Overlay \(version) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)\n" +
            "launch=\(issue.rawValue) source=\(source) receiptRequired=\(expectsReceipt) installedInstances=\(instances)"
    }

    // Keep help nonmodal: macOS can start the installed copy while this window is open.
    static func retryOpen(at url: URL, support: URL, token: UUID?, issue: LaunchResult,
                          timeout: TimeInterval = 120) async -> Bool {
        let decision = LaunchChoice(url: url, issue: issue, expectsReceipt: token != nil)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = issue.canRetry ? language.text("已安装，等待应用打开", "Installed · Waiting for the indicator")
                                     : language.text("请从访达打开已安装的圆环", "Open the installed app in Finder")
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        let localBeta = issue == .openFailed && !QuotaRelease.isDeveloperIDBuild
        var detail = issue.explanation(language)
        if localBeta {
            detail += "\n\n" + language.text(
                "仅当系统提示无法验证且来源和 SHA-256 可信时，才在「隐私与安全性」中选择「仍要打开」。若提示已损坏或有恶意软件，请停止。",
                "Only for an unverified app warning, verify the source and SHA-256 before choosing Open Anyway in Privacy & Security. Stop for damage or malware warnings.")
        }
        let message = NSTextField(wrappingLabelWithString: detail)
        let cancel = NSButton(title: language.text("取消", "Cancel"), target: decision, action: #selector(LaunchChoice.cancel))
        cancel.keyEquivalent = "\u{1b}"
        let retry = NSButton(title: language.text("重新打开", "Try Again"), target: decision, action: #selector(LaunchChoice.tryAgain))
        let copy = NSButton(title: language.text("复制诊断信息", "Copy Diagnostics"), target: decision,
                            action: #selector(LaunchChoice.copyDiagnostics(_:)))
        copy.identifier = NSUserInterfaceItemIdentifier("copyLaunchDiagnostics")
        let tools = NSStackView(views: [copy, NSButton(title: language.text("在访达中显示", "Show in Finder"),
            target: decision, action: #selector(LaunchChoice.reveal))])
        let actions = NSStackView(views: [cancel])
        if issue.canRetry { actions.addArrangedSubview(retry) }
        else { cancel.title = language.text("关闭", "Close") }
        if localBeta {
            actions.addArrangedSubview(NSButton(title: language.text("隐私与安全性", "Privacy & Security"),
                                               target: decision, action: #selector(LaunchChoice.privacy)))
        }
        let width = max(390, tools.fittingSize.width, actions.fittingSize.width)
        message.preferredMaxLayoutWidth = width
        let content = NSStackView(views: [message, tools, actions])
        content.orientation = .vertical
        content.alignment = .trailing
        content.spacing = 18
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 16, right: 20)
        message.widthAnchor.constraint(equalToConstant: width).isActive = true
        panel.setContentSize(content.fittingSize)
        panel.contentView = content
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }
        let confirmed = await awaitConfirmation(at: url, support: support, token: token, timeout: timeout,
                                                stopped: { decision.retry != nil })
        return issue.canRetry && !confirmed && decision.retry == true
    }

    static func showUpgrade(at url: URL) {
        let folder = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        showAlert(language.text("请在原位置更新额度圆环", "Update your existing indicator"),
                  detail: language.text("请退出旧版，将新版拖到 \(folder) 替换原应用，再从那里打开。这样可以沿用原有设置。",
                                        "Quit the previous version. Replace the app in \(folder) and open it there to keep your settings."),
                  reveal: url)
    }

    private static func showOpenFailure(at url: URL? = nil) {
        showAlert(language.text("请从访达打开额度圆环", "Open the indicator in Finder"),
                  detail: language.text("请在「应用程序」中打开已复制的圆环。如果系统提示无法验证开发者，请先核对来源和校验值，再查看「隐私与安全性」中的提示。",
                                        "Open the copied app in Applications. If macOS cannot verify the developer, check the source and checksum before reviewing Privacy & Security."),
                  reveal: url)
    }

    private static func showAlert(_ title: String, detail: String, reveal: URL? = nil) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if reveal != nil {
            alert.addButton(withTitle: language.text("在访达中显示", "Show in Finder"))
            alert.addButton(withTitle: language.text("取消", "Cancel"))
        }
        if alert.runModal() == .alertFirstButtonReturn, let reveal {
            NSWorkspace.shared.activateFileViewerSelecting([reveal])
        }
    }
}
