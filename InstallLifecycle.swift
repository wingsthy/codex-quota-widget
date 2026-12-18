import Foundation
import Darwin
import Security

final class QuotaInstallLock {
    static func pendingFile(in support: URL) -> URL { support.appendingPathComponent("pending-install.json") }

    static func hasPendingInstallation(in support: URL) -> Bool {
        var info = stat()
        if lstat(pendingFile(in: support).path, &info) == 0 { return true }
        return errno != ENOENT
    }

    static func requireCompletedInstallation(in support: URL) throws {
        guard !hasPendingInstallation(in: support) else { throw Failure.interrupted }
    }

    enum Failure: QuotaLocalizedError {
        case busy, inaccessible, interrupted
        func message(in language: QuotaLanguage) -> String {
            switch self {
            case .busy: return language.text("已有安装或额度来源更新正在进行。", "An installation or quota source update is already in progress.")
            case .inaccessible: return language.text("无法锁定安装目录。请检查额度圆环的应用支持目录权限。",
                                                     "Could not lock the installation directory. Check permissions for Codex Quota Overlay in Application Support.")
            case .interrupted: return language.text("上次安装尚未恢复。请先重开安装器。", "Reopen the installer to recover the interrupted installation.")
            }
        }
    }

    private let descriptor: Int32

    init(in support: URL) throws {
        do { try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true) }
        catch { throw Failure.inaccessible }
        // Use a stable file. A directory called install.lock may have been
        // left by the old installer and does not participate in this lock.
        let path = support.appendingPathComponent("install.flock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Failure.inaccessible }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            close(fd)
            throw Failure.inaccessible
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let failed = errno
            close(fd)
            throw failed == EWOULDBLOCK ? Failure.busy : Failure.inaccessible
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

// Gatekeeper can run a copy already in Applications through a read-only
// nullfs mount. Use the original location for identity only. Resources and
// executable code still come from the process's own, system-approved bundle.
enum QuotaAppLocation {
    static let current = resolve(Bundle.main.bundleURL)

    static func resolve(_ bundle: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        mountSource: (URL) -> URL? = mountedApplication) -> URL {
        guard bundle.pathComponents.contains("AppTranslocation"),
              let origin = mountSource(bundle) else { return bundle }
        let name = "Codex Quota Overlay.app"
        let personal = home.appendingPathComponent("Applications").appendingPathComponent(name, isDirectory: true)
        let shared = URL(fileURLWithPath: "/Applications").appendingPathComponent(name, isDirectory: true)
        guard bundle.lastPathComponent == name,
              let installed = [personal, shared].first(where: {
                  $0.resolvingSymlinksInPath().path == origin.standardizedFileURL.path
              }) else { return bundle }
        var info = stat()
        guard lstat(installed.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              installed != personal || info.st_uid == getuid(),
              let hash = signedHash(bundle), hash == signedHash(installed) else { return bundle }
        return installed
    }

    private static func signedHash(_ url: URL) -> Data? {
        var code: SecStaticCode?
        var details: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, [], &details) == errSecSuccess,
              let hash = (details as NSDictionary?)?[kSecCodeInfoUnique] as? Data, !hash.isEmpty else { return nil }
        return hash
    }

    private static func mountedApplication(_ bundle: URL) -> URL? {
        var fs = statfs()
        guard statfs(bundle.path, &fs) == 0, fs.f_flags & UInt32(MNT_RDONLY) != 0 else { return nil }
        func string<T>(_ field: inout T) -> String? {
            withUnsafeBytes(of: &field) { bytes in
                guard let end = bytes.firstIndex(of: 0) else { return nil }
                return String(bytes: bytes[..<end], encoding: .utf8)
            }
        }
        guard string(&fs.f_fstypename) == "nullfs",
              let mount = string(&fs.f_mntonname), let path = string(&fs.f_mntfromname),
              path.hasPrefix("/"), mount.contains("/AppTranslocation/"),
              bundle.resolvingSymlinksInPath().path == mount + "/d/" + bundle.lastPathComponent else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

// The older installer keeps the account selection and login settings in its
// LaunchAgent. A Finder upgrade must stay at the path that agent starts.
enum QuotaDistribution: Equatable {
    case legacy, direct, legacyAtOtherPath

    static let current = resolve(
        dragInstall: Bundle.main.object(forInfoDictionaryKey: "QuotaDragInstall") as? Bool == true,
        app: QuotaAppLocation.current, home: FileManager.default.homeDirectoryForCurrentUser)

    static func resolve(dragInstall: Bool, app: URL, home: URL) -> Self {
        guard dragInstall else { return .legacy }
        let existing = home.appendingPathComponent("Applications/Codex Quota Overlay.app")
        let agent = home.appendingPathComponent("Library/LaunchAgents/com.wingsthy.codex.quotaoverlay.plist")
        guard FileManager.default.fileExists(atPath: agent.path) else { return .direct }
        return app.resolvingSymlinksInPath().path == existing.resolvingSymlinksInPath().path ? .legacy : .legacyAtOtherPath
    }
}

enum QuotaLoginStartup {
    static func enabled(in plist: [String: Any]?) -> Bool {
        plist?["RunAtLoad"] as? Bool ?? true
    }

    static func configure(_ enabled: Bool, in plist: inout [String: Any]) {
        plist["RunAtLoad"] = enabled
        plist["KeepAlive"] = enabled ? ["SuccessfulExit": false] : nil
    }

    private static func config(home: URL, app: URL) throws -> (URL, [String: Any]) {
        let label = "com.wingsthy.codex.quotaoverlay"
        let url = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 64 * 1024,
              let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
              plist["Label"] as? String == label,
              (plist["ProgramArguments"] as? [String])?.first ==
                app.appendingPathComponent("Contents/MacOS/CodexQuotaOverlay").path else {
            throw CocoaError(.fileReadNoPermission)
        }
        return (url, plist)
    }

    static func read(home: URL, app: URL) throws -> Bool {
        enabled(in: try config(home: home, app: app).1)
    }

    static func set(_ enabled: Bool, home: URL, app: URL) throws {
        let support = home.appendingPathComponent("Library/Application Support/Codex Quota Overlay")
        let lock = try QuotaInstallLock(in: support)
        defer { withExtendedLifetime(lock) {} }
        try QuotaInstallLock.requireCompletedInstallation(in: support)
        let (url, original) = try config(home: home, app: app)
        var updated = original
        configure(enabled, in: &updated)
        let staged = url.deletingLastPathComponent().appendingPathComponent(".quota-login-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        try PropertyListSerialization.data(fromPropertyList: updated, format: .xml, options: 0)
            .write(to: staged, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        guard rename(staged.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

enum QuotaProcessSignature {
    static func currentHash() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        return validatedHash(of: code)
    }

    static func validatedHash(of code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
              let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}

enum QuotaFirstOpen {
    private static let option = "--installation-first-open"

    static func argument(for token: UUID) -> String { "\(option)=\(token.uuidString)" }

    static func requests(in arguments: [String]) -> [String] {
        arguments.filter { $0 == option || $0.hasPrefix(option + "=") }
    }

    private struct Request: Decodable {
        struct App: Decodable {
            let version: String
            let hash: String
        }
        let schemaVersion: Int
        let token: UUID
        let newApp: App
        let awaitingFirstOpen: Bool?
    }

    static func receipt(in support: URL, token: UUID) -> URL {
        support.appendingPathComponent("first-open-\(token.uuidString).receipt")
    }

    /// The manually opened app exits before creating an overlay instance or a quota reader.
    static func acknowledgeIfRequested(in support: URL, at app: URL, installedApp: URL,
                                       version: String?, arguments: [String],
                                       processHash: () -> String? = QuotaProcessSignature.currentHash) -> Bool {
        let openRequests = requests(in: arguments)
        let probe = !openRequests.isEmpty
        let installedPath = app.standardizedFileURL.path == installedApp.standardizedFileURL.path
        let translocated = app.lastPathComponent == installedApp.lastPathComponent && app.pathComponents.contains("AppTranslocation")
        guard probe || (QuotaLaunchStatus.token(in: arguments) == nil && (installedPath || translocated)) else { return false }
        if probe && !installedPath && !translocated { return true }
        let path = QuotaInstallLock.pendingFile(in: support).path
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return probe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_nlink == 1, (1...4096).contains(info.st_size),
              let data = try? handle.read(upToCount: 4097), data.count == info.st_size,
              let request = try? JSONDecoder().decode(Request.self, from: data), request.schemaVersion == 1,
              request.awaitingFirstOpen == true, request.newApp.version == version,
              !probe || openRequests == [argument(for: request.token)] else { return probe }
        // Only a system reopen at the install path may omit the installer token.
        if !probe && !installedPath { return true }
        guard processHash() == request.newApp.hash else { return true }
        try? Data([1]).write(to: receipt(in: support, token: request.token), options: .atomic)
        return true
    }
}

struct QuotaLaunchStatus: Codable, Equatable {
    enum Reading: String, Codable { case checking, available, unavailable }
    enum Placement: String, Codable {
        case needsPermission, waitingForCodex, locating, obstructed, aligned, menuBarOnly, paused

        init(showsComposer: Bool, paused: Bool, trusted: Bool, codexActive: Bool,
             confirmedVisible: Bool, obstructed: Bool) {
            if !showsComposer { self = .menuBarOnly }
            else if paused { self = .paused }
            else if !trusted { self = .needsPermission }
            else if confirmedVisible { self = .aligned }
            else if !codexActive { self = .waitingForCodex }
            else { self = obstructed ? .obstructed : .locating }
        }
    }

    let token: UUID
    let version: String
    let pid: Int32
    let reading: Reading
    let placement: Placement

    static let prefix = "--installation-launch="

    static func token(in arguments: [String]) -> UUID? {
        arguments.first(where: { $0.hasPrefix(prefix) }).flatMap {
            UUID(uuidString: String($0.dropFirst(prefix.count)))
        }
    }

    static func file(in support: URL) -> URL {
        support.appendingPathComponent("launch-status.json")
    }

    static func read(in support: URL) -> Self? {
        let url = file(in: support)
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map({ $0 <= 4096 }) == true,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func write(in support: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: support), options: .atomic)
    }

    func message(in language: QuotaLanguage) -> String {
        if placement == .menuBarOnly {
            switch reading {
            case .available: return language.text("组件已启动，可在菜单栏查看额度。", "The indicator is running. Check quota in the menu bar.")
            case .checking: return language.text("菜单栏组件已启动，正在读取额度。", "The menu bar indicator is running and reading quota.")
            case .unavailable: return language.text("菜单栏组件已启动，暂时读不到额度。请检查登录或网络。",
                                                    "The menu bar indicator is running. Check sign-in or network access to read quota.")
            }
        }
        if placement == .paused { return language.text("组件已启动，输入框圆环已暂停。", "The indicator is running. The composer display is paused.") }
        if placement == .needsPermission { return language.text("组件已启动，请开启辅助功能。", "The indicator is running. Allow Accessibility access to place it in Codex.") }
        if placement == .waitingForCodex { return language.text("组件已启动，请打开 Codex 主会话。", "The indicator is running. Open a main Codex chat.") }
        if placement == .obstructed {
            return language.text("组件已启动，暂时无法在主输入框旁显示。可先收起右侧会话或拉宽 Codex 窗口。",
                                 "The indicator is running. Close the side chat or widen the Codex window to make space next to the composer.")
        }
        if reading == .unavailable { return language.text("组件正在运行，暂时读不到额度。请检查登录或网络。", "The indicator is running. Check sign-in or network access to read quota.") }
        if placement == .locating { return language.text("组件已启动，正在查找主会话输入框。", "The indicator is looking for the main composer.") }
        if reading == .checking { return language.text("圆环已定位，正在读取额度。", "The indicator is positioned and reading quota.") }
        return language.text("额度圆环已正常显示。", "The quota indicator is visible.")
    }

    func detail(in language: QuotaLanguage) -> String {
        let permission: String
        switch placement {
        case .menuBarOnly: permission = language.text("无需授权", "unneeded")
        case .paused: permission = language.text("定位已暂停", "placement paused")
        case .needsPermission: permission = language.text("待授权", "permission required")
        default: permission = language.text("已授权", "granted")
        }
        let location: String
        switch placement {
        case .needsPermission: location = language.text("等待授权", "waiting for permission")
        case .waitingForCodex: location = language.text("等待 Codex", "waiting for Codex")
        case .locating: location = language.text("查找中", "locating")
        case .obstructed: location = language.text("暂时无法显示", "obstructed")
        case .aligned: location = language.text("已定位", "positioned")
        case .menuBarOnly: location = language.text("仅菜单栏", "menu bar only")
        case .paused: location = language.text("已暂停", "paused")
        }
        let quota: String
        switch reading {
        case .checking: quota = language.text("读取中", "reading")
        case .available: quota = language.text("已读取", "available")
        case .unavailable: quota = language.text("暂不可用", "unavailable")
        }
        return language.text("组件 \(version) 已启动 · 辅助功能 \(permission)\n主会话 \(location) · 额度 \(quota)",
                             "Indicator \(version) running · Accessibility \(permission)\nComposer \(location) · Quota \(quota)")
    }
}

// Serialize receipt writes off the main queue. During a retry, keep only
// the newest status so a recovered write cannot replace newer launch details.
final class QuotaLaunchStatusPublisher {
    private let queue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.launch-status", qos: .utility)
    private let write: (QuotaLaunchStatus) throws -> Void
    private let onWriteFailure: () -> Void
    private var pending: (report: QuotaLaunchStatus, deadline: TimeInterval)?
    private var lastWritten: QuotaLaunchStatus?
    private var retryScheduled = false
    private var retryDelay: TimeInterval = 0.25

    init(write: @escaping (QuotaLaunchStatus) throws -> Void, onWriteFailure: @escaping () -> Void = {}) {
        self.write = write
        self.onWriteFailure = onWriteFailure
    }

    func publish(_ report: QuotaLaunchStatus, until deadline: TimeInterval) {
        queue.async {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return }
            self.pending = (report, deadline)
            if !self.retryScheduled { self.flush() }
        }
    }

    private func flush() {
        guard let entry = pending else { return }
        pending = nil
        guard entry.report != lastWritten, ProcessInfo.processInfo.systemUptime < entry.deadline else { return }
        do {
            try write(entry.report)
            lastWritten = entry.report
            retryDelay = 0.25
        } catch {
            if retryDelay == 0.25 { onWriteFailure() }
            let delay = retryDelay
            retryDelay = min(delay * 2, 1)
            guard ProcessInfo.processInfo.systemUptime + delay < entry.deadline else { return }
            pending = entry
            retryScheduled = true
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.retryScheduled = false
                self.flush()
            }
        }
    }
}
